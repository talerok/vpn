import Foundation
import Darwin
import AwgDomain
import AwgProtocol

// `launch_activate_socket` — из libxpc: отдаёт дескрипторы сокетов, которые launchd
// создал по записи в plist. Готовой обёртки в Swift нет.
@_silgen_name("launch_activate_socket")
private func launch_activate_socket(
    _ name: UnsafePointer<CChar>,
    _ fds: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>,
    _ count: UnsafeMutablePointer<Int>
) -> Int32

// SOL_LOCAL / LOCAL_PEERCRED не экспонируются Swift'овым Darwin. Значения из <sys/un.h>.
// XUCRED_VERSION из <sys/ucred.h>: если ядро вернёт структуру другой раскладки,
// читать cr_uid по нашему смещению нельзя.
private let kXUCRED_VERSION: UInt32 = 0

private let kSOL_LOCAL: Int32 = 0
private let kLOCAL_PEERCRED: Int32 = 0x001
private let kLOCAL_PEERPID: Int32 = 0x002

/// Приём соединений и рассылка снимков состояния.
///
/// Обрабатывает команды и отдаёт события по одному и тому же соединению: отдельного
/// режима подписки нет. Из-за этого мёртвый клиент обнаруживается чтением (EOF), а
/// не неудачной записью при следующем событии — раньше его дескриптор жил в списке
/// подписчиков до ближайшей смены состояния, которой могло и не случиться.
final class SocketServer: SnapshotSink, @unchecked Sendable {

    /// Что делать с разобранной командой. Возвращает результат для ответа.
    typealias Handler = @Sendable (EngineProtocol.Command) async -> EngineProtocol.CommandResult

    /// Сколько соединений принимать одновременно.
    ///
    /// Клиент у демона один — приложение, плюс отладочная утилита. Предел нужен
    /// не для нагрузки: процесс пользователя может открывать соединения без
    /// счёта, и каждое стоит двух источников, очереди и буферов. Демон единолично
    /// владеет туннелем и системным DNS, поэтому его исчерпание — это потеря
    /// управления VPN, а не просто отказ в обслуживании.
    static let maxConnections = 8

    private let ownerUID: uid_t
    private let log: Logging
    private let acceptQueue = DispatchQueue(label: "dev.awgroute.engine.accept")
    private let lock = NSLock()
    private var connections: [UUID: Connection] = [:]
    private var handler: Handler?
    private var listenSource: DispatchSourceRead?
    /// Последнее разосланное состояние.
    ///
    /// Отдаётся каждому новому соединению сразу: подписка без начального значения
    /// оставляет клиента с пустым экраном до ближайшего изменения, которого может
    /// не случиться часами.
    private var lastSnapshot: Data?
    private var recentLog: [String] = []

    init(ownerUID: uid_t, log: Logging) {
        self.ownerUID = ownerUID
        self.log = log
    }

    /// Начать приём на готовом слушающем сокете.
    ///
    /// Дескриптор передаётся, а не добывается внутри: у launchd его берёт точка
    /// входа, а тесты подставляют свой — иначе транспорт проверяется только
    /// установкой демона в систему.
    func start(listenFD: Int32, handler: @escaping Handler) {
        self.handler = handler
        // Иначе backend унаследует слушающий сокет, и после смерти движка соединения
        // будут успешно уходить в очередь, которую никто не примет.
        _ = fcntl(listenFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(listenFD, F_SETFL, fcntl(listenFD, F_GETFL, 0) | O_NONBLOCK)
        // Запись в закрытый клиентом сокет иначе убила бы демон.
        signal(SIGPIPE, SIG_IGN)

        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(listenFD) }
        listenSource = source
        source.resume()
        log.info("listening on the launchd socket (fd=\(listenFD))")
    }

    // MARK: - SnapshotSink

    /// Сколько последних строк журнала показать новому подписчику.
    ///
    /// Не «всю историю»: она уходит одним сообщением сразу после подключения, а
    /// приложение поднимается ровно в тот момент, когда пользователь ждёт окно.
    static let logReplayLines = 400

    func publish(log lines: [String]) {
        guard !lines.isEmpty, let line = encode(.log(lines)) else { return }
        lock.lock()
        recentLog.append(contentsOf: lines)
        if recentLog.count > Self.logReplayLines {
            recentLog.removeFirst(recentLog.count - Self.logReplayLines)
        }
        let targets = Array(connections.values)
        lock.unlock()
        for connection in targets { connection.send(line) }
    }

    func publish(_ snapshot: EngineSnapshot) {
        guard let line = encode(.event(snapshot)) else { return }
        lock.lock()
        lastSnapshot = line
        let targets = Array(connections.values)
        lock.unlock()
        // Ставим в очередь каждому и возвращаемся немедленно: рассылка не имеет права
        // задерживать того, кто изменил состояние.
        for connection in targets { connection.send(line) }
    }

    // MARK: - Приём

    private func acceptPending(_ listenFD: Int32) {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                // EMFILE и подобное: источник уровневый, GCD перевзведёт его сразу,
                // и без паузы получится сто процентов процессора и залитый лог.
                log.error("accept failed: \(String(cString: strerror(errno)))")
                usleep(100_000)
                return
            }
            guard verifyPeer(client) else {
                Darwin.close(client)
                continue
            }
            let current = lock.withLock { connections.count }
            guard current < Self.maxConnections else {
                log.warn("refusing a connection: \(current) already open")
                Darwin.close(client)
                continue
            }
            attach(client)
        }
    }

    private func attach(_ fd: Int32) {
        let connection = Connection(fd: fd, log: log)
        connection.onMessage = { [weak self] connection, data in
            self?.handle(data, on: connection)
        }
        connection.onClose = { [weak self] connection in
            guard let self else { return }
            self.lock.lock()
            self.connections.removeValue(forKey: connection.id)
            self.lock.unlock()
        }
        // Постановка в очередь идёт ПОД замком, вместе с добавлением в список.
        // Иначе рассылка успевает вклиниться между чтением снимка и его отправкой,
        // и клиент получает свежее событие, а следом — устаревший начальный
        // снимок, на котором и застревает.
        lock.lock()
        connections[connection.id] = connection
        if let initial = lastSnapshot { connection.send(initial) }
        // История журнала — сразу за состоянием: без неё панель логов пуста до
        // первой новой строки, а её может не быть часами.
        if !recentLog.isEmpty, let replay = encode(.log(recentLog)) { connection.send(replay) }
        lock.unlock()
        connection.resume()
    }

    /// Единственная проверка вызывающего, которая нам доступна.
    ///
    /// Подпись проверить нельзя: приложение подписано ad-hoc, его designated
    /// requirement — cdhash конкретной сборки, меняющийся при каждой пересборке.
    /// Поэтому граница держится не здесь, а на том, ЧТО клиент может попросить:
    /// движок принимает профиль и правила, прошедшие `RulesSanitizer`, а конфиг для
    /// root-процесса собирает сам.
    private func verifyPeer(_ fd: Int32) -> Bool {
        var credentials = xucred()
        var length = socklen_t(MemoryLayout<xucred>.size)
        let result = withUnsafeMutablePointer(to: &credentials) {
            getsockopt(fd, kSOL_LOCAL, kLOCAL_PEERCRED, $0, &length)
        }
        guard result == 0 else {
            log.error("getsockopt(LOCAL_PEERCRED) failed: errno=\(errno)")
            return false
        }
        // Длину сверяем отдельно от версии. Проверка версии говорит о раскладке
        // структуры, но не о том, что ядро заполнило её целиком: укороченный ответ
        // оставил бы хвост нулевым, и отказ держался бы лишь на том, что нулевой
        // `cr_uid` — это root, а не владелец. Держаться должен на проверке.
        guard length == socklen_t(MemoryLayout<xucred>.size) else {
            log.error("LOCAL_PEERCRED returned \(length) bytes, expected \(MemoryLayout<xucred>.size) — rejecting")
            return false
        }
        guard credentials.cr_version == kXUCRED_VERSION else {
            // Раскладка структуры не та, что мы ожидаем: cr_uid прочитался бы не
            // оттуда, и проверка владельца стала бы проверкой случайного числа.
            log.error("unexpected xucred version \(credentials.cr_version) — rejecting")
            return false
        }
        guard credentials.cr_uid == ownerUID else {
            log.warn("rejecting a client owned by uid \(credentials.cr_uid)")
            return false
        }
        logPeer(fd)
        return true
    }

    /// След в логе: кто именно управлял туннелем. Не защита — аудит.
    private func logPeer(_ fd: Int32) {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, kSOL_LOCAL, kLOCAL_PEERPID, &pid, &length) == 0 else { return }
        var buffer = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        log.info("client connected pid=\(pid) path=\(n > 0 ? pathString(fromCString: buffer) : "<unknown>")")
    }

    // MARK: - Разбор сообщений

    private func handle(_ data: Data, on connection: Connection) {
        let decoder = EngineProtocol.Codec.decoder()

        // Версию читаем ОТДЕЛЬНО и заранее. Сообщение прошлой версии по нынешней
        // схеме не разберётся, и клиент получил бы «непонятный запрос» вместо
        // «нужна другая версия» — то есть подсказку, ведущую не туда.
        guard let probe = try? decoder.decode(VersionProbe.self, from: data) else {
            reply(.failed(.malformedRequest(detail: "message is not valid JSON")),
                  id: UUID(), on: connection)
            return
        }
        guard probe.protocolVersion == EngineProtocol.version else {
            log.warn("rejecting a client speaking protocol v\(probe.protocolVersion)")
            reply(.failed(.protocolMismatch(engine: EngineProtocol.version,
                                            client: probe.protocolVersion)),
                  id: probe.id ?? UUID(), on: connection)
            return
        }
        guard let message = try? decoder.decode(EngineProtocol.ClientMessage.self, from: data) else {
            reply(.failed(.malformedRequest(detail: "unrecognised command")),
                  id: probe.id ?? UUID(), on: connection)
            return
        }
        guard let handler else { return }

        // В очередь СОЕДИНЕНИЯ, а не в независимую задачу: две быстрые команды
        // подряд иначе могут примениться в обратном порядке.
        connection.enqueue { [weak self] in
            let result = await handler(message.command)
            self?.reply(result, id: message.id, on: connection)
        }
    }

    private func reply(_ result: EngineProtocol.CommandResult, id: UUID, on connection: Connection) {
        guard let line = encode(.reply(id: id, result: result)) else { return }
        connection.send(line)
    }

    private func encode(_ message: EngineProtocol.ServerMessage) -> Data? {
        guard var data = try? EngineProtocol.Codec.encoder().encode(message) else {
            log.error("cannot encode a server message")
            return nil
        }
        data.append(EngineProtocol.messageDelimiter)
        return data
    }

    private struct VersionProbe: Decodable {
        let protocolVersion: Int
        let id: UUID?
    }

    // MARK: - Сокет от launchd

    enum StartupFailure: Error, CustomStringConvertible {
        case socketNotActivated(code: Int32, count: Int)

        var description: String {
            switch self {
            case .socketNotActivated(let code, let count):
                return "launch_activate_socket failed: code=\(code) count=\(count)"
            }
        }
    }

    /// Слушающий сокет, выделенный launchd по записи в plist.
    static func activatedSocket() throws -> Int32 {
        var fds: UnsafeMutablePointer<Int32>?
        var count = 0
        let result = "Listener".withCString { launch_activate_socket($0, &fds, &count) }
        guard result == 0, count > 0, let array = fds else {
            throw StartupFailure.socketNotActivated(code: result, count: count)
        }
        let fd = array[0]
        free(array)
        return fd
    }
}
