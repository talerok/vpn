import Foundation
import Darwin
import AwgDomain
import AwgConfig
import AwgProtocol
import AwgEngineCore

// Стенд: настоящий демон, настоящий сокет, настоящие процессы — без root, без
// launchd и без сети.
//
// Демон запускается обычным пользователем на временном сокете, backend подставной
// (`stand-fake-backend`: туннеля не поднимает, сети не трогает). Системный DNS
// демон пытается подменить как обычно, и система ему отказывает: запись в `Setup:`
// без root невозможна. Стенд сверяет ключ до и после и падает, если он изменился.
//
// Зачем: всё, что ломалось в этом проекте тяжелее всего, ломалось на стыке
// процессов — подхват после перезапуска, сторож, порядок команд, трубы, сигналы.
// Модульные тесты этот стык подделывают. Здесь он настоящий.
//
//   swift run --package-path engine awgroute-stand

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "daemon", arguments.count == 3 {
    EngineBootstrap.runStand(root: arguments[1], backend: arguments[2])
}

let scenario = Scenario()
exit(scenario.run())

// MARK: - Сценарий

final class Scenario {

    private var failures = 0
    private var root = ""
    private var daemon: Process?
    /// Все pid подставного backend'а, увиденные за прогон: убираются в конце при
    /// любом исходе, чтобы стенд не оставлял за собой процессов.
    private var backendPIDs: Set<Int32> = []

    private let executable = Bundle.main.executableURL!.resolvingSymlinksInPath()
    private var backend: String {
        executable.deletingLastPathComponent().appendingPathComponent("stand-fake-backend").path
    }

    func run() -> Int32 {
        defer { cleanUp() }

        guard let spec = loadSpec() else { return 2 }
        guard let dir = makeRoot() else { return 2 }
        root = dir
        print("стенд: \(root)")

        let dnsBefore = setupDNSSnapshot()

        guard startDaemon() else {
            print("  ✗ демон не открыл сокет — см. \(root)/engine.log и daemon.out")
            return 1
        }

        // ── Подключение и состояние ─────────────────────────────────────────
        guard var client = StandClient(path: socketPath) else {
            print("  ✗ к демону не подключиться")
            return 1
        }
        let initial = client.waitForState(seconds: 5) { _ in true }
        check("новому соединению состояние приходит само", initial != nil)
        check("начальное состояние — туннель снят", initial?.phase == .down)

        // ── Подъём ───────────────────────────────────────────────────────────
        _ = client.request(.setDesired(.up(spec)), seconds: 5)
        let up = client.waitForState(seconds: 15) { $0.phase.isUp }
        check("заказ поднимает туннель", up != nil,
              "последняя фаза: \(String(describing: client.lastState?.phase))")
        let firstPID = pid(of: up)
        if let firstPID { backendPIDs.insert(firstPID) }
        check("backend запущен и это именно он",
              firstPID.map { isAlive($0) && processName($0) == "stand-fake-backend" } ?? false)
        check("строки backend'а доходят по сокету",
              client.waitForLog(seconds: 5) { $0.contains("fake backend started") })

        // ── Снятие ───────────────────────────────────────────────────────────
        _ = client.request(.setDesired(.down), seconds: 5)
        let down = client.waitForState(seconds: 15) { $0.phase == .down && $0.desired == .down }
        check("снятие останавливает туннель", down != nil)
        check("процесс backend'а после снятия не живёт",
              firstPID.map { waitUntilDead($0, seconds: 3) } ?? false)

        // ── Сторож ───────────────────────────────────────────────────────────
        _ = client.request(.setDesired(.up(spec)), seconds: 5)
        let second = client.waitForState(seconds: 15) { $0.phase.isUp }
        let secondPID = pid(of: second)
        if let secondPID { backendPIDs.insert(secondPID) }
        if let secondPID {
            kill(secondPID, SIGKILL)
            let revived = client.waitForState(seconds: 30) { state in
                guard let pid = self.pid(of: state) else { return false }
                return pid != secondPID
            }
            if let pid = pid(of: revived) { backendPIDs.insert(pid) }
            check("упавший backend замечается и поднимается снова", revived != nil,
                  "последняя фаза: \(String(describing: client.lastState?.phase))")
        } else {
            check("повторный подъём", false)
        }

        // ── Перезапуск демона под живым туннелем ─────────────────────────────
        // Главное свойство подхвата: демон перезапускается (обновление, kickstart,
        // падение), а туннель — нет.
        let beforeRestart = pid(of: client.lastState)
        client.close()
        stopDaemon()
        // Даём backend'у напечатать несколько строк уже без демона: процесс,
        // пишущий в оборванный вывод, должен это пережить.
        Thread.sleep(forTimeInterval: 2)
        check("backend переживает остановку демона",
              beforeRestart.map(isAlive) ?? false,
              "pid \(beforeRestart.map(String.init) ?? "—") не живёт")

        guard startDaemon(), let restarted = StandClient(path: socketPath) else {
            check("демон поднимается снова", false)
            return finish(dnsBefore: dnsBefore)
        }
        client = restarted
        let adopted = client.waitForState(seconds: 10) { $0.desired == .adopted }
        check("перезапущенный демон подхватывает работающий туннель",
              adopted != nil && pid(of: adopted) == beforeRestart,
              "состояние: \(String(describing: client.lastState))")

        let claim = client.request(.claim(spec), seconds: 5)
        if case .accepted? = claim {
            check("присвоение совпадающим профилем принято", true)
        } else {
            check("присвоение совпадающим профилем принято", false, "\(String(describing: claim))")
        }
        let claimed = client.waitForState(seconds: 5) { $0.desired.profileID == spec.profileID }
        check("после присвоения туннель тот же самый",
              claimed != nil && pid(of: claimed) == beforeRestart)

        // ── Уборка через протокол ────────────────────────────────────────────
        _ = client.request(.setDesired(.down), seconds: 5)
        _ = client.waitForState(seconds: 15) { $0.phase == .down }
        client.close()

        return finish(dnsBefore: dnsBefore)
    }

    private func finish(dnsBefore: String?) -> Int32 {
        stopDaemon()
        // Проверка безопасности самого стенда: подменять системный DNS ему нечем.
        // Если это когда-нибудь окажется неправдой, прогон обязан кричать.
        check("системный DNS стендом не тронут", setupDNSSnapshot() == dnsBefore)
        print(failures == 0 ? "стенд: всё прошло" : "стенд: провалов \(failures)")
        return failures == 0 ? 0 : 1
    }

    // MARK: - Проверки

    private func check(_ title: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        if ok {
            print("  ✓ \(title)")
        } else {
            let extra = detail()
            print("  ✗ \(title)\(extra.isEmpty ? "" : " — \(extra)")")
            failures += 1
        }
    }

    // MARK: - Демон

    private var socketPath: String { root + "/engine.sock" }

    private func startDaemon() -> Bool {
        unlink(socketPath)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["daemon", root, backend]
        let out = FileHandle(forWritingAtPath: root + "/daemon.out")
            ?? FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = out
        do { try process.run() } catch { return false }
        daemon = process
        for _ in 0..<50 {
            if FileManager.default.fileExists(atPath: socketPath) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    private func stopDaemon() {
        guard let process = daemon, process.isRunning else { return }
        process.terminate()
        for _ in 0..<50 where process.isRunning { Thread.sleep(forTimeInterval: 0.1) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        daemon = nil
    }

    private func cleanUp() {
        stopDaemon()
        for pid in backendPIDs where isAlive(pid) && processName(pid) == "stand-fake-backend" {
            kill(pid, SIGKILL)
        }
        if !root.isEmpty { try? FileManager.default.removeItem(atPath: root) }
    }

    // MARK: - Окружение

    private func loadSpec() -> TunnelSpec? {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // awgroute-stand
            .deletingLastPathComponent()   // Sources
            .deletingLastPathComponent()   // engine
            .deletingLastPathComponent()   // корень
        let path = repo.appendingPathComponent("tests/conf-samples/example.conf").path
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let parsed = try? AwgConfigParser.parse(text) else {
            print("  ✗ не прочитать \(path)")
            return nil
        }
        return TunnelSpec(profileID: UUID(), profileName: "stand",
                          config: parsed.config, rules: .empty)
    }

    /// Каталог короткий: путь сокета обязан влезть в `sun_path` (104 байта).
    private func makeRoot() -> String? {
        var template = Array("/tmp/awgroute-stand-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { return nil }
        let dir = String(cString: made)
        FileManager.default.createFile(atPath: dir + "/daemon.out", contents: nil)
        return dir
    }

    /// Содержимое DNS-ключа primary-сервиса в пространстве `Setup:`.
    private func setupDNSSnapshot() -> String? {
        guard let global = scutil("show State:/Network/Global/IPv4\n"),
              let line = global.split(separator: "\n").first(where: { $0.contains("PrimaryService") }),
              let service = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
        else { return nil }
        return scutil("show Setup:/Network/Service/\(service)/DNS\n")
    }

    private func scutil(_ script: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        do { try process.run() } catch { return nil }
        input.fileHandleForWriting.write(Data(script.utf8))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Процессы

    private func pid(of state: EngineSnapshot?) -> Int32? {
        guard case .up(let pid, _)? = state?.phase else { return nil }
        return pid
    }

    private func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    private func waitUntilDead(_ pid: Int32, seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !isAlive(pid) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return !isAlive(pid)
    }

    private func processName(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return (String(decoding: bytes, as: UTF8.self) as NSString).lastPathComponent
    }
}

// MARK: - Клиент протокола

/// Клиент на сыром сокете: стенд проверяет провод, а не удобную обёртку приложения.
final class StandClient {

    private let fd: Int32
    private var buffer = Data()
    private(set) var logs: [String] = []
    /// Последнее состояние из ПОТОКА СОБЫТИЙ. Снимки из ответов на команды сюда не
    /// попадают — ровно как в приложении: ответ бывает старше события.
    private(set) var lastState: EngineSnapshot?

    init?(path: String) {
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(socketFD)
            return nil
        }
        withUnsafeMutablePointer(to: &address.sun_path) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: bytes.count + 1) { destination in
                for (i, byte) in bytes.enumerated() { destination[i] = CChar(bitPattern: byte) }
                destination[bytes.count] = 0
            }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            Darwin.close(socketFD)
            return nil
        }
        var on: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        fd = socketFD
    }

    func close() { Darwin.close(fd) }

    /// Отправить команду и дождаться ответа на неё.
    func request(_ command: EngineProtocol.Command, seconds: Double) -> EngineProtocol.CommandResult? {
        let message = EngineProtocol.ClientMessage(command: command)
        guard var data = try? EngineProtocol.Codec.encoder().encode(message) else { return nil }
        data.append(EngineProtocol.messageDelimiter)
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { return nil }

        let deadline = Date().addingTimeInterval(seconds)
        while let incoming = next(before: deadline) {
            if case .reply(let id, let result) = incoming, id == message.id { return result }
        }
        return nil
    }

    /// Дождаться состояния, удовлетворяющего условию. Уже пришедшее тоже считается.
    func waitForState(seconds: Double, _ condition: (EngineSnapshot) -> Bool) -> EngineSnapshot? {
        if let lastState, condition(lastState) { return lastState }
        let deadline = Date().addingTimeInterval(seconds)
        while let incoming = next(before: deadline) {
            if case .event(let state) = incoming, condition(state) { return state }
        }
        return nil
    }

    func waitForLog(seconds: Double, _ condition: (String) -> Bool) -> Bool {
        if logs.contains(where: condition) { return true }
        let deadline = Date().addingTimeInterval(seconds)
        while let incoming = next(before: deadline) {
            if case .log(let lines) = incoming, lines.contains(where: condition) { return true }
        }
        return false
    }

    /// Следующее сообщение или nil, если до срока ничего не пришло или связь закрыта.
    private func next(before deadline: Date) -> EngineProtocol.ServerMessage? {
        let decoder = EngineProtocol.Codec.decoder()
        while true {
            if let newline = buffer.firstIndex(of: EngineProtocol.messageDelimiter) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard !line.isEmpty,
                      let message = try? decoder.decode(EngineProtocol.ServerMessage.self, from: line)
                else { continue }
                switch message {
                case .log(let lines):     logs.append(contentsOf: lines)
                case .event(let state):   lastState = state
                case .reply:              break
                }
                return message
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining, 1) * 1000))
            guard ready > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}
