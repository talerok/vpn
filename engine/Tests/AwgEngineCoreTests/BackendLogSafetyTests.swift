import XCTest
import Darwin
@testable import AwgEngineCore

/// Проверки открытия лога backend'а.
///
/// Файл лежит в домашнем каталоге пользователя, а открывает его процесс с правами
/// root и потом назначает владельца. Здесь было локальное повышение привилегий:
/// `O_NOFOLLOW` отсекает симлинки и только их, а жёсткую ссылку на чужой root-файл
/// macOS позволяет создать любому пользователю на том же томе. Подставив такую
/// ссылку вместо своего лога, пользователь получал во владение root-файл.
final class BackendLogSafetyTests: XCTestCase {

    private var directory: String!

    override func setUp() {
        super.setUp()
        directory = "/tmp/awgroute-log-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
        super.tearDown()
    }

    private func openLog(_ name: String = "amnezia-box.log") -> Int32? {
        guard let dirFD = BackendProcess.openOwnerDirectory(directory, ownerUID: getuid(),
                                                            log: SilentLogger()) else { return nil }
        defer { close(dirFD) }
        return BackendProcess.openOwnedLog(name: name, in: dirFD, ownerUID: getuid(),
                                           log: SilentLogger())
    }

    // MARK: - Норма

    func testCreatesTheLogWhenItIsMissing() throws {
        let fd = try XCTUnwrap(openLog())
        defer { close(fd) }
        var info = stat()
        XCTAssertEqual(fstat(fd, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(info.st_nlink, 1)
    }

    func testReusesTheOwnersExistingLog() throws {
        let path = directory + "/amnezia-box.log"
        FileManager.default.createFile(atPath: path, contents: Data("previous session\n".utf8))
        let fd = try XCTUnwrap(openLog())
        defer { close(fd) }
        // Дописываем, а не затираем: история прошлой сессии нужна пользователю.
        XCTAssertEqual(lseek(fd, 0, SEEK_END), 17)
    }

    func testRotationHappensBeforeTheBackendHoldsTheFile() async throws {
        // Ротация переехала в движок именно поэтому: он единственный, кто может
        // сделать её в момент, когда файл никем не открыт. Приложение
        // переименовывало файл, уже открытый backend'ом, — тот продолжал писать в
        // переименованный, а панель логов оставалась пустой всю сессию.
        let path = directory + "/amnezia-box.log"
        FileManager.default.createFile(atPath: path, contents: Data(repeating: 0x41, count: 2048))

        let backend = BackendProcess(binary: "/usr/bin/true", pidFile: directory + "/pid",
                                     logPath: path, ownerUID: getuid(),
                                     terminationGrace: .milliseconds(10),
                                     runner: ProcessRunner(), log: SilentLogger())
        await backend.rotateLogIfNeeded(maxBytes: 1024)

        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".1"), "старый лог отложен")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "новый создаст открытие")
    }

    // MARK: - Подставленный файл

    func testRefusesAFileWithMoreThanOneLink() throws {
        // Тот самый приём: жёсткая ссылка не симлинк, O_NOFOLLOW её пропускает.
        // Настоящая атака ссылается на root-файл; здесь достаточно проверить, что
        // сам признак множественных ссылок останавливает открытие.
        let target = directory + "/target"
        let path = directory + "/amnezia-box.log"
        FileManager.default.createFile(atPath: target, contents: Data())
        XCTAssertEqual(link(target, path), 0, "жёсткая ссылка должна создаться")

        XCTAssertNil(openLog(), "файл с несколькими ссылками трогать нельзя")
    }

    func testRefusesALogThatBelongsToSomeoneElse() throws {
        // Создать файл от чужого имени без root нельзя, поэтому проверяем с другой
        // стороны: подставляем движку другого владельца. Смысл тот же — файл,
        // принадлежащий не тому, кому мы собираемся его отдать, не трогаем.
        FileManager.default.createFile(atPath: directory + "/amnezia-box.log", contents: Data())
        let dirFD = try XCTUnwrap(BackendProcess.openOwnerDirectory(directory, ownerUID: getuid(),
                                                                    log: SilentLogger()))
        defer { close(dirFD) }

        XCTAssertNil(BackendProcess.openOwnedLog(name: "amnezia-box.log", in: dirFD,
                                                 ownerUID: getuid() + 1, log: SilentLogger()))
    }

    func testRefusesASymlink() throws {
        let target = directory + "/target"
        FileManager.default.createFile(atPath: target, contents: Data())
        XCTAssertEqual(symlink(target, directory + "/amnezia-box.log"), 0)

        XCTAssertNil(openLog())
    }

    func testRefusesSomethingThatIsNotARegularFile() throws {
        // Именованный канал — не просто «не тот тип файла». Открытие канала на
        // запись блокируется до появления читателя, а путь пользовательский:
        // `mkfifo` на месте лога вешал демон внутри активации целиком, вместе с
        // актором, то есть отбирал возможность даже выключить туннель.
        XCTAssertEqual(mkfifo(directory + "/amnezia-box.log", 0o600), 0)
        XCTAssertNil(openLog())
    }

    func testRefusesAPipeThatOpensSuccessfullyBecauseSomeoneIsReadingIt() throws {
        // Предыдущая проверка отсекает канал раньше — на ENXIO от O_NONBLOCK, —
        // и поэтому НЕ доказывает проверку типа файла: с удалённым `S_IFREG` она
        // остаётся зелёной. Читатель на другом конце снимает ENXIO, и открытие
        // проходит: тогда единственное, что стоит между stdout backend'а и чужой
        // трубой, — сверка типа.
        let path = directory + "/amnezia-box.log"
        XCTAssertEqual(mkfifo(path, 0o600), 0)
        let reader = open(path, O_RDONLY | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(reader, 0)
        defer { close(reader) }

        XCTAssertNil(openLog(), "канал с читателем открывается — отсечь его может только тип")
    }

    func testRefusesADirectoryReachedThroughASymlinkedParent() throws {
        // `O_NOFOLLOW` проверяет только ПОСЛЕДНИЙ компонент пути; промежуточные
        // ядро разворачивает молча. А промежуточные здесь пользовательские:
        // подменив `~/Library/Logs` ссылкой на root-only дерево, пользователь
        // получал `mkdir` каталога внутри него и `fchown` этого каталога себе.
        let parent = directory + "/parent"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        XCTAssertEqual(symlink(parent, directory + "/link"), 0)

        XCTAssertNil(BackendProcess.openOwnerDirectory(directory + "/link/AwgRoute",
                                                       ownerUID: getuid(), log: SilentLogger()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: parent + "/AwgRoute"),
                       "за подставленной ссылкой не должно появиться ничего")
    }

    func testCreatesTheDirectoryWhenTheWholePathIsHonest() throws {
        let path = directory + "/AwgRoute"
        let fd = try XCTUnwrap(BackendProcess.openOwnerDirectory(path, ownerUID: getuid(),
                                                                 log: SilentLogger()))
        defer { close(fd) }
        var info = stat()
        XCTAssertEqual(fstat(fd, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testReadingTheLastFatalLineDoesNotBlockOnAPipe() async throws {
        // Вторая дверь в тот же дом. Открытие на запись защищено, а чтение шло
        // через `FileHandle(forReadingFrom:)`: по пути, по симлинку, блокирующе.
        // Канал на месте лога вешал вызов навсегда — а вызов синхронный и внутри
        // актора, то есть туннель уже не остановить и не опросить.
        XCTAssertEqual(mkfifo(directory + "/amnezia-box.log", 0o600), 0)
        let backend = BackendProcess(binary: "/usr/bin/true", pidFile: directory + "/pid",
                                     logPath: directory + "/amnezia-box.log", ownerUID: getuid(),
                                     terminationGrace: .milliseconds(10),
                                     runner: ProcessRunner(), log: SilentLogger())

        let done = expectation(description: "чтение вернулось")
        Task {
            _ = await backend.lastFatalLine()
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
    }

    func testReadingTheLastFatalLineRefusesASymlink() async throws {
        // Путь пользовательский: подменив лог ссылкой на чужой файл, пользователь
        // прочитал бы его хвост в тексте отказа, который приложение показывает.
        FileManager.default.createFile(atPath: directory + "/target",
                                       contents: Data("FATAL secret\n".utf8))
        XCTAssertEqual(symlink(directory + "/target", directory + "/amnezia-box.log"), 0)
        let backend = BackendProcess(binary: "/usr/bin/true", pidFile: directory + "/pid",
                                     logPath: directory + "/amnezia-box.log", ownerUID: getuid(),
                                     terminationGrace: .milliseconds(10),
                                     runner: ProcessRunner(), log: SilentLogger())

        let line = await backend.lastFatalLine()
        XCTAssertNil(line)
    }

    func testReadsTheLastFatalLineFromAPlainLog() async throws {
        FileManager.default.createFile(
            atPath: directory + "/amnezia-box.log",
            contents: Data("INFO started\nFATAL bind: address already in use\nINFO bye\n".utf8))
        let backend = BackendProcess(binary: "/usr/bin/true", pidFile: directory + "/pid",
                                     logPath: directory + "/amnezia-box.log", ownerUID: getuid(),
                                     terminationGrace: .milliseconds(10),
                                     runner: ProcessRunner(), log: SilentLogger())

        let line = await backend.lastFatalLine()
        XCTAssertEqual(line, "FATAL bind: address already in use")
    }

    func testRefusesADirectoryPlantedInsteadOfTheLogDirectory() {
        // Каталог открывается без следования по ссылкам: подменённый симлинком
        // путь не должен приниматься.
        let elsewhere = "/tmp/awgroute-elsewhere-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: elsewhere) }

        let link = "/tmp/awgroute-link-\(UUID().uuidString.prefix(8))"
        XCTAssertEqual(symlink(elsewhere, link), 0)
        defer { unlink(link) }

        XCTAssertNil(BackendProcess.openOwnerDirectory(link, ownerUID: getuid(), log: SilentLogger()))
    }
}
