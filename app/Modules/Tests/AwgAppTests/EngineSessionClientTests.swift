import XCTest
import Darwin
import AwgDomain
import AwgProtocol
@testable import AwgInfrastructure

/// Проверки клиента поверх настоящего Unix-сокета.
///
/// Кадрирование, переподключение и предел ожидания — это ровно та часть, где
/// подделка порта ничего не докажет: ошибки здесь живут в байтах и в дескрипторах.
/// Поднимаем подставной движок на временном сокете и говорим с ним по-настоящему.
final class EngineSessionClientTests: XCTestCase {

    private var engine: StubEngine!
    private var client: EngineSessionClient!

    override func setUp() {
        super.setUp()
        engine = StubEngine()
        try? engine.start()
        client = EngineSessionClient(socketPath: engine.path,
                                     reconnectDelay: .milliseconds(100),
                                     requestTimeout: .milliseconds(400))
    }

    override func tearDown() {
        engine.stop()
        super.tearDown()
    }

    // MARK: - Запрос и ответ

    func testSetDesiredRoundTripsOverTheSocket() async throws {
        engine.reply = { message in
            guard case .setDesired(.up(let spec)) = message.command else { return nil }
            return .reply(id: message.id,
                          result: .accepted(Stub.snapshot(desired: .up(profileID: spec.profileID,
                                                                       profileName: spec.profileName))))
        }

        let snapshot = try await client.setDesired(.up(Stub.spec()))
        XCTAssertEqual(snapshot.desired, .up(profileID: Stub.profileID, profileName: "office"))
    }

    func testEngineRejectionArrivesTyped() async throws {
        engine.reply = { message in
            .reply(id: message.id, result: .failed(.protocolMismatch(engine: 9, client: 4)))
        }

        do {
            _ = try await client.snapshot()
            XCTFail("ожидался отказ")
        } catch {
            XCTAssertEqual(error, .rejected(.protocolMismatch(engine: 9, client: 4)))
        }
    }

    // MARK: - События

    func testEventsArriveWithoutBeingAskedFor() async throws {
        engine.reply = { .reply(id: $0.id, result: .accepted(Stub.snapshot())) }

        let received = expectation(description: "событие доехало")
        let snapshots = client.snapshots()
        let task = Task {
            for await snapshot in snapshots where snapshot?.phase.isUp == true {
                received.fulfill()
                return
            }
        }
        // Даём подписке поднять соединение, потом шлём событие с той стороны.
        try await Task.sleep(for: .milliseconds(300))
        engine.push(.event(Stub.snapshot(phase: .up(pid: 7, since: Date()))))

        await fulfillment(of: [received], timeout: 5)
        task.cancel()
    }

    // MARK: - Обрыв и восстановление

    func testClientReconnectsAfterTheEngineDropsTheConnection() async throws {
        engine.reply = { .reply(id: $0.id, result: .accepted(Stub.snapshot())) }

        let snapshots = client.snapshots()
        let task = Task { for await _ in snapshots {} }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(engine.acceptedConnections, 1)

        // Так выглядит перезапуск демона: обновление, kickstart, падение.
        engine.dropCurrentConnection()
        try await Task.sleep(for: .milliseconds(600))

        XCTAssertGreaterThanOrEqual(engine.acceptedConnections, 2,
                                    "клиент обязан вернуться сам, без участия пользователя")
        task.cancel()
    }

    // MARK: - Зависший движок

    func testSilentEngineFailsTheRequestInsteadOfHangingForever() async throws {
        // Команды движка дешёвые: применение идёт асинхронно. Молчание — это зависший
        // демон, и без предела ожидания интерфейс остаётся с заблокированной кнопкой
        // навсегда и без единого объяснения.
        engine.reply = { _ in nil }

        let started = ContinuousClock.now
        do {
            _ = try await client.snapshot()
            XCTFail("ожидался отказ по таймауту")
        } catch {
            guard case .unreachable = error else { return XCTFail("неожиданно: \(error)") }
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(3))
    }

    func testMissingSocketIsReportedAsNotInstalled() async {
        engine.stop()
        let orphan = EngineSessionClient(socketPath: "/tmp/awgroute-missing-\(UUID().uuidString).sock")
        do {
            _ = try await orphan.snapshot()
            XCTFail("ожидался отказ")
        } catch {
            XCTAssertEqual(error, .notInstalled)
        }
    }
}

// MARK: - Подставной движок

/// Слушает Unix-сокет и отвечает по сценарию. Ровно столько, сколько нужно, чтобы
/// клиент считал его настоящим.
private final class StubEngine: @unchecked Sendable {

    let path = "/tmp/awgroute-stub-\(UUID().uuidString.prefix(8)).sock"

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var accepted = 0
    private var stopped = false

    /// Что ответить на сообщение. nil — не отвечать вовсе.
    var reply: (@Sendable (EngineProtocol.ClientMessage) -> EngineProtocol.ServerMessage?)?

    var acceptedConnections: Int { lock.withLock { accepted } }

    func start() throws {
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
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw StubFailure.cannotListen(errno: errno)
        }
        lock.withLock { listenFD = fd }

        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.start()
    }

    func stop() {
        let (listener, client) = lock.withLock { () -> (Int32, Int32) in
            stopped = true
            let pair = (listenFD, clientFD)
            listenFD = -1
            clientFD = -1
            return pair
        }
        if listener >= 0 { close(listener) }
        if client >= 0 { close(client) }
        unlink(path)
    }

    func push(_ message: EngineProtocol.ServerMessage) {
        let fd = lock.withLock { clientFD }
        guard fd >= 0 else { return }
        send(message, to: fd)
    }

    func dropCurrentConnection() {
        let fd = lock.withLock { () -> Int32 in
            let current = clientFD
            clientFD = -1
            return current
        }
        if fd >= 0 { close(fd) }
    }

    // MARK: - Private

    private func acceptLoop(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 { return }
            let shouldStop = lock.withLock { () -> Bool in
                guard !stopped else { return true }
                clientFD = fd
                accepted += 1
                return false
            }
            if shouldStop { close(fd); return }
            readLoop(fd)
        }
    }

    private func readLoop(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { return }
            buffer.append(chunk, count: n)
            while let newline = buffer.firstIndex(of: EngineProtocol.messageDelimiter) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let message = try? EngineProtocol.Codec.decoder()
                    .decode(EngineProtocol.ClientMessage.self, from: line) else { continue }
                if let answer = reply?(message) { send(answer, to: fd) }
            }
        }
    }

    private func send(_ message: EngineProtocol.ServerMessage, to fd: Int32) {
        guard var data = try? EngineProtocol.Codec.encoder().encode(message) else { return }
        data.append(EngineProtocol.messageDelimiter)
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var sent = 0
            while sent < buffer.count {
                let n = write(fd, base.advanced(by: sent), buffer.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }

    enum StubFailure: Error { case cannotListen(errno: Int32) }
}

private enum Stub {
    static let profileID = UUID()

    static func spec() -> TunnelSpec {
        TunnelSpec(profileID: profileID, profileName: "office",
                   config: AwgConfig(interface: .init(address: ["10.0.0.1/32"], privateKey: "pk"),
                                     peers: [.init(publicKey: "pub", endpointHost: "1.2.3.4",
                                                   endpointPort: 51820, allowedIPs: ["0.0.0.0/0"])]),
                   rules: .empty)
    }

    static func snapshot(phase: TunnelPhase = .down,
                         desired: DesiredSummary = .down) -> EngineSnapshot {
        EngineSnapshot(epoch: UUID(), generation: 1, desired: desired, phase: phase,
                       engine: EngineInfo(pid: 1, startedAt: Date(),
                                          protocolVersion: EngineProtocol.version,
                                          backendVersion: nil))
    }
}
