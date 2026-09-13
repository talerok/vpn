import XCTest
import Darwin
import AwgDomain
import AwgProtocol
@testable import AwgEngineCore

/// Проверки транспорта движка на настоящем сокете.
///
/// Кадрирование, отказ по версии, проверка владельца и начальное состояние для нового
/// подписчика — то, что подделкой порта не проверяется: ошибки здесь живут в байтах.
final class SocketServerTests: XCTestCase {

    private var server: SocketServer!
    private var path: String!
    private var listenFD: Int32 = -1

    override func setUp() {
        super.setUp()
        path = "/tmp/awgroute-srv-\(UUID().uuidString.prefix(8)).sock"
        listenFD = Self.listeningSocket(at: path)
        // Владелец — мы сами: иначе сервер справедливо откажет собственному тесту.
        server = SocketServer(ownerUID: getuid(), log: SilentLogger())
    }

    override func tearDown() {
        if listenFD >= 0 { close(listenFD) }
        unlink(path)
        super.tearDown()
    }

    private func startServer(
        handler: @escaping @Sendable (EngineProtocol.Command) async -> EngineProtocol.CommandResult
    ) {
        server.start(listenFD: listenFD, handler: handler)
    }

    // MARK: - Запрос и ответ

    func testCommandGetsAnAnswer() throws {
        startServer { _ in .accepted(Sample.snapshot(phase: .down)) }

        let client = try Client(path: path)
        try client.send(.init(command: .query))
        let message = try client.receive()

        guard case .reply(_, .accepted(let snapshot)) = message else {
            return XCTFail("ожидался ответ, получено \(message)")
        }
        XCTAssertEqual(snapshot.phase, .down)
    }

    func testNewConnectionGetsTheCurrentStateWithoutAsking() throws {
        // Подписка без начального значения оставляет клиента с пустым экраном до
        // ближайшего изменения, которого может не случиться часами.
        startServer { _ in .accepted(Sample.snapshot()) }
        server.publish(Sample.snapshot(phase: .up(pid: 42, since: Date())))

        let client = try Client(path: path)
        guard case .event(let snapshot) = try client.receive() else {
            return XCTFail("новому соединению состояние должно приходить само")
        }
        XCTAssertTrue(snapshot.phase.isUp)
    }

    func testEventsReachEveryConnection() throws {
        startServer { _ in .accepted(Sample.snapshot()) }

        let first = try Client(path: path)
        let second = try Client(path: path)
        // Даём принять оба соединения, прежде чем рассылать.
        Thread.sleep(forTimeInterval: 0.2)
        server.publish(Sample.snapshot(phase: .up(pid: 7, since: Date())))

        for client in [first, second] {
            guard case .event(let snapshot) = try client.receive() else {
                return XCTFail("событие не доехало")
            }
            XCTAssertTrue(snapshot.phase.isUp)
        }
    }

    // MARK: - Версии

    func testClientOfAnotherVersionGetsAClearRefusal() throws {
        // Сообщение прошлой версии по нынешней схеме не разберётся. Версия читается
        // отдельно, иначе клиент получил бы «непонятный запрос» вместо «нужна другая
        // версия» — подсказку, ведущую не туда.
        startServer { _ in .accepted(Sample.snapshot()) }

        let client = try Client(path: path)
        try client.sendRaw(#"{"protocolVersion":3,"command":"start","config":"{}"}"#)

        guard case .reply(_, .failed(let fault)) = try client.receive() else {
            return XCTFail("ожидался отказ")
        }
        XCTAssertEqual(fault, .protocolMismatch(engine: EngineProtocol.version, client: 3))
    }

    func testGarbageGetsAnAnswerInsteadOfSilence() throws {
        startServer { _ in .accepted(Sample.snapshot()) }

        let client = try Client(path: path)
        try client.sendRaw("not json at all")

        guard case .reply(_, .failed(let fault)) = try client.receive() else {
            return XCTFail("ожидался отказ")
        }
        guard case .malformedRequest = fault else {
            return XCTFail("ожидался malformedRequest, получено \(fault)")
        }
    }

    func testANewConnectionGetsTheRecentLogWithoutAsking() throws {
        // Панель логов открывают, когда что-то пошло не так, — то есть после
        // события, а не до него. Без повтора недавних строк она пуста до следующей,
        // а её может не быть часами.
        startServer { _ in .accepted(Sample.snapshot()) }
        server.publish(Sample.snapshot())
        server.publish(log: ["INFO started", "FATAL bind: address already in use"])

        let client = try Client(path: path)
        _ = try client.receive()   // начальный снимок
        guard case .log(let lines) = try client.receive() else {
            return XCTFail("новому соединению журнал должен приходить сам")
        }
        XCTAssertEqual(lines, ["INFO started", "FATAL bind: address already in use"])
    }

    func testTheReplayBufferDoesNotGrowWithoutBound() throws {
        // Демон живёт неделями, backend на активном трафике печатает непрерывно.
        startServer { _ in .accepted(Sample.snapshot()) }
        server.publish(log: (0..<(SocketServer.logReplayLines * 3)).map { "line \($0)" })

        let client = try Client(path: path)
        guard case .log(let lines) = try client.receive() else {
            return XCTFail("ожидался журнал")
        }
        XCTAssertEqual(lines.count, SocketServer.logReplayLines)
        XCTAssertEqual(lines.last, "line \(SocketServer.logReplayLines * 3 - 1)",
                       "выбрасывать надо старое, а не новое")
    }

    // MARK: - Граница

    func testConnectionFromAnotherUserIsRejected() throws {
        // Единственная проверка вызывающего, которая нам доступна без Developer ID.
        // Скрипт выкусывания показал, что до этого теста её удаление не роняло
        // ничего: демон принимал бы команды от любого локального пользователя.
        server = SocketServer(ownerUID: getuid() + 1, log: SilentLogger())
        startServer { _ in .accepted(Sample.snapshot()) }

        // Отказ виден либо как EPIPE на записи, либо как EOF на чтении — в
        // зависимости от того, успел ли сервер закрыть сокет раньше. Значение имеет
        // одно: ответа нет.
        let client = try Client(path: path)
        XCTAssertThrowsError(try client.exchange(.init(command: .query)),
                             "движок не должен отвечать чужому пользователю")
    }

    func testOversizedMessageDropsTheConnection() throws {
        // Без предела процесс пользователя набивает демону память сообщением без
        // разделителя. Демон единолично владеет туннелем и системным DNS, поэтому
        // его исчерпание — это потеря управления VPN.
        startServer { _ in .accepted(Sample.snapshot()) }

        let client = try Client(path: path)
        let oversized = String(repeating: "x", count: EngineProtocol.maxMessageBytes + 1024)
        // Разделителя нет: сообщение не закончится никогда, копиться ему нельзя.
        XCTAssertThrowsError(try {
            try client.sendRawUnterminated(oversized)
            _ = try client.receive()
        }()) { error in
            // Именно закрытие, а не молчание: без предела сервер молча копил бы
            // байты, и проверка проходила бы по собственному таймауту чтения.
            XCTAssertEqual(error as? Client.Failure, .closedByPeer,
                           "ожидалось закрытие соединения, получено \(error)")
        }
    }

    func testConnectionsBeyondTheLimitAreRefused() throws {
        // Процесс пользователя может открывать соединения без счёта, и каждое
        // стоит демону двух источников, очереди и буферов. Демон единолично владеет
        // туннелем и системным DNS: его исчерпание — потеря управления VPN.
        startServer { _ in .accepted(Sample.snapshot()) }

        var accepted: [Client] = []
        for _ in 0..<SocketServer.maxConnections {
            accepted.append(try Client(path: path))
        }
        // Даём серверу принять все: accept идёт на своей очереди.
        Thread.sleep(forTimeInterval: 0.3)

        let extra = try Client(path: path)
        XCTAssertThrowsError(try extra.exchange(.init(command: .query)),
                             "соединение сверх предела должно быть закрыто")
        XCTAssertEqual(accepted.count, SocketServer.maxConnections)
    }

    func testAConnectionThatDiesBeforeResumeDoesNotBringTheDaemonDown() throws {
        // Повторный `resume` источника — не ошибка, а SIGTRAP.
        //
        // Сервер отправляет начальный снимок сразу после приёма и только потом
        // возобновляет чтение. Если клиент к этому моменту отвалился, запись
        // падает с EPIPE, `closeNow` сам возобновляет и отменяет источник — и
        // следом приходил `resume` на уже возобновлённый. Любой процесс владельца
        // ронял root-демон штормом коротких соединений.
        //
        // Через настоящий accept-цикл это воспроизводится вероятностно: короткая
        // запись в сокет с закрытым пиром обычно успевает уйти в буфер. Поэтому
        // соединение собирается напрямую на `socketpair` с закрытым концом —
        // тогда EPIPE гарантирован, а очередь соединения последовательна, и
        // порядок «send, затем resume» воспроизводится дословно.
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)

        // Соединение создаём до ухода клиента: `SO_NOSIGPIPE`, выставленный на
        // сокет, у которого пира уже нет, не действует — снято запуском
        // 2026-09-12. В жизни порядок именно такой: сперва подключились.
        let connection = Connection(fd: pair[0], log: SilentLogger())
        close(pair[1])
        let closed = expectation(description: "соединение закрылось само")
        connection.onClose = { _ in closed.fulfill() }

        connection.send(Data("{\"protocolVersion\":4}\n".utf8))
        connection.resume()

        wait(for: [closed], timeout: 2)
    }

    func testCommandsFromOneConnectionApplyInOrder() throws {
        // Раньше на каждое сообщение заводилась независимая задача, и порядок их
        // попадания в актор ничем не задавался: «выключить», а следом «включить»
        // могли примениться наоборот. Желаемое состояние липкое и переживает всё,
        // поэтому перевёрнутое намерение остаётся навсегда.
        let seen = Order()
        startServer { command in
            // Первая команда нарочно медленнее второй: без очереди вторая обгонит.
            if case .setDesired(.down) = command { try? await Task.sleep(for: .milliseconds(200)) }
            seen.add(command)
            return .accepted(Sample.snapshot())
        }

        let client = try Client(path: path)
        try client.send(.init(command: .setDesired(.down)))
        try client.send(.init(command: .query))
        Thread.sleep(forTimeInterval: 1.0)

        XCTAssertEqual(seen.commands.count, 2)
        guard case .setDesired = seen.commands.first else {
            return XCTFail("порядок команд одного соединения перевернулся: \(seen.commands)")
        }
    }

    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [EngineProtocol.Command] = []
        var commands: [EngineProtocol.Command] { lock.withLock { storage } }
        func add(_ command: EngineProtocol.Command) { lock.withLock { storage.append(command) } }
    }

    // MARK: - Помощники

    private static func listeningSocket(at path: String) -> Int32 {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutablePointer(to: &address.sun_path) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { destination in
                for (i, byte) in bytes.enumerated() { destination[i] = CChar(bitPattern: byte) }
                destination[bytes.count] = 0
            }
        }
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // Очередь ожидания с запасом: проверка предела открывает соединения
        // пачкой, и короткая очередь давала бы ECONNREFUSED раньше, чем сервер
        // успеет их принять, — отказ теста вместо отказа кода.
        Darwin.listen(fd, 64)
        return fd
    }

    /// Клиент на сырых сокетах: проверяем именно провод, а не удобную обёртку.
    private final class Client {
        private let fd: Int32
        private var buffer = Data()

        init(path: String) throws {
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            withUnsafeMutablePointer(to: &address.sun_path) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { destination in
                    for (i, byte) in bytes.enumerated() { destination[i] = CChar(bitPattern: byte) }
                    destination[bytes.count] = 0
                }
            }
            // Секунды хватает: сервер отвечает за миллисекунды, а ожидание
            // здесь умножается на число инвариантов при выкусывании.
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else { throw Failure.cannotConnect(errno: errno) }
        }

        deinit { close(fd) }

        /// Отправить и дождаться ответа. Отказ на любом из двух шагов — отказ.
        func exchange(_ message: EngineProtocol.ClientMessage) throws -> EngineProtocol.ServerMessage {
            try send(message)
            return try receive()
        }

        func send(_ message: EngineProtocol.ClientMessage) throws {
            var data = try EngineProtocol.Codec.encoder().encode(message)
            data.append(EngineProtocol.messageDelimiter)
            try write(data)
        }

        func sendRaw(_ text: String) throws {
            try write(Data((text + "\n").utf8))
        }

        /// Без завершающего разделителя: так проверяется предел на размер.
        func sendRawUnterminated(_ text: String) throws {
            try write(Data(text.utf8))
        }

        func receive() throws -> EngineProtocol.ServerMessage {
            while true {
                if let newline = buffer.firstIndex(of: EngineProtocol.messageDelimiter) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    return try EngineProtocol.Codec.decoder()
                        .decode(EngineProtocol.ServerMessage.self, from: line)
                }
                var chunk = [UInt8](repeating: 0, count: 8 * 1024)
                let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                // Ноль — сервер закрыл соединение. Отрицательное с EAGAIN — он жив
                // и молчит. Разница существенна: без неё проверка «соединение
                // закрыто» проходит и когда сервер просто копит байты.
                if n == 0 { throw Failure.closedByPeer }
                guard n > 0 else { throw Failure.noAnswer }
                buffer.append(chunk, count: n)
            }
        }

        private func write(_ data: Data) throws {
            var sent = 0
            try data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                while sent < buffer.count {
                    let n = Darwin.write(fd, base.advanced(by: sent), buffer.count - sent)
                    guard n > 0 else { throw Failure.cannotWrite(errno: errno) }
                    sent += n
                }
            }
        }

        enum Failure: Error, Equatable {
            case cannotConnect(errno: Int32)
            case cannotWrite(errno: Int32)
            /// Сервер закрыл соединение.
            case closedByPeer
            /// Сервер жив, но за отведённое время ничего не прислал.
            case noAnswer
        }
    }
}

private extension Sample {
    static func snapshot(phase: TunnelPhase = .down) -> EngineSnapshot {
        EngineSnapshot(epoch: UUID(), generation: 1, desired: .down, phase: phase,
                       engine: EngineInfo(pid: getpid(), startedAt: Date(),
                                          protocolVersion: EngineProtocol.version,
                                          backendVersion: nil))
    }
}
