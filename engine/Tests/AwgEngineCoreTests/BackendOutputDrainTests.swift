import XCTest
import Darwin
@testable import AwgEngineCore

/// Слив вывода backend'а.
///
/// Здесь раньше был файл в домашнем каталоге пользователя, который открывал root.
/// Тестов на это ушло двести строк: жёсткая ссылка, симлинк, канал, симлинк в
/// промежуточном компоненте, тип файла, число ссылок, владелец — и каждая дыра
/// затыкалась после того, как её нашли. Теперь вывод идёт трубой в демон, а файл
/// лежит в каталоге, принадлежащем root целиком. Проверять осталось нарезку строк
/// и то, что они доходят.
final class BackendOutputDrainTests: XCTestCase {

    private var directory: String!

    override func setUp() {
        super.setUp()
        directory = "/tmp/awgroute-drain-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
        super.tearDown()
    }

    private func makeBackend(binary: String = "/usr/bin/true",
                             onLog: @escaping @Sendable ([String]) -> Void = { _ in }) -> BackendProcess {
        BackendProcess(binary: binary,
                       pidFile: directory + "/pid",
                       logPath: directory + "/backend.log",
                       ownerUID: getuid(),
                       terminationGrace: .milliseconds(50),
                       runner: ProcessRunner(),
                       log: SilentLogger(),
                       onLog: onLog)
    }

    // MARK: - Нарезка

    func testALineSplitAcrossReadsArrivesWhole() async {
        // Труба режет как хочет: граница чтения приходится куда угодно, в том числе
        // в середину слова. Хвост обязан дожидаться своего перевода строки.
        let backend = makeBackend()
        var lines = await backend.split(Data("INFO star".utf8))
        XCTAssertTrue(lines.isEmpty, "незавершённую строку отдавать рано")
        lines = await backend.split(Data("ted\nINFO next\n".utf8))
        XCTAssertEqual(lines, ["INFO star" + "ted", "INFO next"])
    }

    func testTheLastFatalLineIsRememberedWithoutTouchingTheFile() async {
        // Раньше строка отказа доставалась чтением файла по пути — по симлинку,
        // блокирующе, с зависанием актора на именованном канале. Всё, что напечатал
        // backend, и так проходит через нас.
        let backend = makeBackend()
        _ = await backend.split(Data("INFO ok\nFATAL bind: address already in use\nINFO bye\n".utf8))

        let fatal = await backend.lastFatalLine()
        XCTAssertEqual(fatal, "FATAL bind: address already in use")
    }

    func testAnEndlessLineDoesNotEatTheDaemonsMemory() async {
        // Демон единолично владеет туннелем: исчерпать ему память — значит отобрать
        // управление VPN. Backend, печатающий без перевода строки, этого не сможет.
        let backend = makeBackend()
        let chunk = Data(repeating: UInt8(ascii: "x"), count: 512 * 1024)
        _ = await backend.split(chunk)
        _ = await backend.split(chunk)
        _ = await backend.split(chunk)

        // Хвост сброшен, и следующая нормальная строка разбирается как обычно.
        let lines = await backend.split(Data("INFO alive\n".utf8))
        XCTAssertEqual(lines, ["INFO alive"])
    }

    // MARK: - Настоящий процесс

    func testOutputOfARealChildReachesBothTheSubscriberAndTheFile() async throws {
        // Сквозная проверка трубы: настоящий `posix_spawn`, настоящий дескриптор,
        // настоящее чтение. `/bin/echo` печатает свои же аргументы и выходит.
        let config = directory + "/config.json"
        FileManager.default.createFile(atPath: config, contents: Data("{}".utf8))

        let received = Received()
        let backend = makeBackend(binary: "/bin/echo", onLog: { received.add($0) })
        _ = try await backend.start(configPath: config)

        try await Task.sleep(for: .milliseconds(400))

        XCTAssertEqual(received.lines, ["run -c \(config)"])
        let onDisk = try String(contentsOfFile: directory + "/backend.log", encoding: .utf8)
        XCTAssertTrue(onDisk.contains(config), onDisk)
    }

    func testABackendWhosePidCannotBeRecordedIsStoppedRatherThanLeftRunning() async throws {
        // Незаписанный pid-файл — не мелочь. После перезапуска демона подхват
        // читает именно его: не найдя, демон считает backend мёртвым, снимает
        // DNS-override при живом туннеле, а следующее подключение поднимает второй
        // amnezia-box. Ссылки на первый при этом нет ни у кого — не остановить.
        let config = directory + "/config.json"
        FileManager.default.createFile(atPath: config, contents: Data("{}".utf8))

        // pid-файл записать некуда: на его месте каталог.
        let pidPath = directory + "/pid"
        try FileManager.default.createDirectory(atPath: pidPath, withIntermediateDirectories: true)

        let backend = BackendProcess(binary: "/bin/cat",   // не завершится сам
                                     pidFile: pidPath,
                                     logPath: directory + "/backend.log",
                                     ownerUID: getuid(),
                                     terminationGrace: .milliseconds(50),
                                     runner: ProcessRunner(),
                                     log: SilentLogger())
        do {
            _ = try await backend.start(configPath: config)
            XCTFail("запуск без возможности запомнить pid обязан считаться неудачей")
        } catch {
            guard case .engineInternal = error else { return XCTFail("неожиданно: \(error)") }
        }

        let state = await backend.poll()
        XCTAssertFalse(state.isRunning, "процесс, которым нельзя управлять, обязан быть остановлен")
    }

    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        var lines: [String] { lock.withLock { storage } }
        func add(_ chunk: [String]) { lock.withLock { storage.append(contentsOf: chunk) } }
    }
}
