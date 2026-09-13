import Foundation
import Darwin
import AwgDomain
import AwgProtocol

/// Одно соединение с клиентом.
///
/// Неблокирующее в обе стороны. Это не оптимизация: раньше рассылка событий шла
/// блокирующей записью, у подписчиков таймаут отправки был снят вовсе, а вызывалась
/// рассылка под замком, владеющим состоянием туннеля. Один клиент, переставший
/// читать, останавливал демон целиком — вместе с возможностью его выключить.
///
/// Здесь исходящее копится в буфере с потолком, и клиент, который не успевает,
/// отключается. Потерять соединение — не то же самое, что потерять управление VPN.
final class Connection: @unchecked Sendable {

    /// Сколько исходящего можно накопить, прежде чем признать клиента безнадёжным.
    /// Снимок состояния — сотни байт, так что мегабайта хватает на любую заминку.
    private static let maxOutboundBytes = 1024 * 1024

    let id = UUID()
    private let fd: Int32
    private let log: Logging
    private let queue: DispatchQueue
    private let readSource: DispatchSourceRead
    private let writeSource: DispatchSourceWrite

    private var inbound = Data()
    private var outbound = Data()
    private var writeSuspended = true
    private var readResumed = false
    private var closed = false
    /// Закрывает дескриптор, когда отменятся ОБА источника.
    ///
    /// Отдельный объект, а не поле соединения: обработчик отмены срабатывает уже
    /// после того, как сервер выбросил соединение из своего списка, и `[weak self]`
    /// к этому моменту пуст — дескриптор оставался бы открытым навсегда.
    private let descriptorOwner: DescriptorOwner

    /// Команды одного соединения исполняются строго по очереди.
    ///
    /// Раньше на каждое сообщение заводилась независимая задача, и порядок их
    /// попадания в актор ничем не задавался: «выключить», а следом «включить»
    /// могли примениться наоборот. Желаемое состояние липкое и переживает всё,
    /// поэтому перевёрнутое намерение остаётся навсегда, а не до следующего
    /// события.
    private var commandChain: Task<Void, Never>?

    /// Вызывается на очереди соединения для каждого разобранного сообщения.
    var onMessage: (@Sendable (Connection, Data) -> Void)?
    /// Соединение закрыто — сервер убирает его из списка.
    var onClose: (@Sendable (Connection) -> Void)?

    init(fd: Int32, log: Logging) {
        self.fd = fd
        self.log = log
        self.descriptorOwner = DescriptorOwner(fd: fd, sources: 2)
        self.queue = DispatchQueue(label: "dev.awgroute.engine.conn.\(fd)")
        self.readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.writeSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)

        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Запись в сокет с отвалившимся клиентом поднимает SIGPIPE, а сигнал по
        // умолчанию завершает процесс. Глобальный SIG_IGN стоит в сервере, но
        // жизнь демона не должна зависеть от того, кто именно создал соединение.
        var noSIGPIPE: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size))

        readSource.setEventHandler { [weak self] in self?.readAvailable() }
        writeSource.setEventHandler { [weak self] in self?.flush() }

        let owner = descriptorOwner
        let onCancel: @Sendable () -> Void = { owner.sourceCancelled() }
        readSource.setCancelHandler(handler: onCancel)
        writeSource.setCancelHandler(handler: onCancel)
    }

    /// Начать приём. Идемпотентно и только на очереди соединения.
    ///
    /// Повторный `resume` без парного `suspend` роняет процесс. Окно было
    /// реальным: сервер отправляет начальный снимок ещё до `resume`, и если
    /// запись падает с EPIPE (клиент оборвал соединение сразу после подключения),
    /// `closeNow` сам возобновляет и отменяет источник, а следом приходил этот
    /// вызов. Клиент, штурмующий сокет короткими соединениями, ронял root-демон.
    ///
    /// Заодно `readResumed` и `closed` читались и писались с двух очередей —
    /// теперь всё состояние живёт только здесь.
    func resume() {
        queue.async { [self] in
            guard !closed, !readResumed else { return }
            readResumed = true
            readSource.resume()
            // Источник записи держим приостановленным, пока нечего писать: иначе
            // он срабатывает непрерывно, сокет почти всегда готов к записи.
        }
    }

    /// Поставить сообщение в очередь на отправку. Никогда не блокирует.
    func send(_ payload: Data) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            guard self.outbound.count + payload.count <= Self.maxOutboundBytes else {
                self.log.warn("client \(self.id) is not reading — dropping the connection")
                self.closeNow()
                return
            }
            self.outbound.append(payload)
            self.flush()
        }
    }

    func close() {
        queue.async { [weak self] in self?.closeNow() }
    }

    /// Поставить работу в очередь этого соединения. Вызывается с его очереди.
    func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = commandChain
        commandChain = Task {
            await previous?.value
            await work()
        }
    }

    // MARK: - Приватное (всё на очереди соединения)

    private func readAvailable() {
        guard !closed else { return }
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                inbound.append(chunk, count: n)
                if inbound.count > EngineProtocol.maxMessageBytes {
                    log.warn("client \(id) exceeded the message limit — dropping the connection")
                    return closeNow()
                }
                deliverCompleteMessages()
                continue
            }
            if n == 0 { return closeNow() }              // клиент закрыл соединение
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            log.warn("read failed on \(id): \(String(cString: strerror(errno)))")
            return closeNow()
        }
    }

    private func deliverCompleteMessages() {
        while let newline = inbound.firstIndex(of: EngineProtocol.messageDelimiter) {
            let message = Data(inbound[inbound.startIndex..<newline])
            inbound.removeSubrange(inbound.startIndex...newline)
            guard !message.isEmpty else { continue }
            onMessage?(self, message)
        }
    }

    private func flush() {
        guard !closed else { return }
        while !outbound.isEmpty {
            let written = outbound.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return write(fd, base, buffer.count)
            }
            if written > 0 {
                outbound.removeFirst(written)
                continue
            }
            if written < 0 && errno == EINTR { continue }
            if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                resumeWriteSource()
                return
            }
            // EPIPE и прочее: клиента больше нет.
            return closeNow()
        }
        suspendWriteSource()
    }

    private func resumeWriteSource() {
        guard writeSuspended else { return }
        writeSuspended = false
        writeSource.resume()
    }

    private func suspendWriteSource() {
        guard !writeSuspended else { return }
        writeSuspended = true
        writeSource.suspend()
    }

    private func closeNow() {
        guard !closed else { return }
        closed = true
        outbound.removeAll()
        // Приостановленный источник не вызовет обработчик отмены, и дескриптор
        // останется открытым — а освобождение такого объекта ещё и роняет процесс.
        // Поэтому сначала возобновляем оба, потом отменяем.
        resumeWriteSource()
        if !readResumed {
            readResumed = true
            readSource.resume()
        }
        readSource.cancel()
        writeSource.cancel()
        onClose?(self)
    }
}

/// Владелец дескриптора на время разборки соединения.
///
/// Закрывать его можно только после отмены обоих источников: пока жив хоть один,
/// он может им пользоваться, а закрытый и переиспользованный системой номер увёл бы
/// события к чужому сокету.
private final class DescriptorOwner: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var remaining: Int

    init(fd: Int32, sources: Int) {
        self.fd = fd
        self.remaining = sources
    }

    func sourceCancelled() {
        let shouldClose = lock.withLock {
            remaining -= 1
            return remaining == 0
        }
        if shouldClose { close(fd) }
    }
}
