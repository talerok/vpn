import XCTest
import AwgProtocol
@testable import AwgInfrastructure

/// Скрипт установки.
///
/// Он выполняется от root и по одному паролю, поэтому ошибка в нём стоит дорого:
/// прошлая версия начиналась с `bootout` под `set -eu`, и любой отказ дальше
/// оставлял машину без движка, но с подменённым системным DNS — то есть без
/// резолвинга вообще. Проверяем то, что можно проверить не запуская: разбирается
/// ли он оболочкой и в каком порядке трогает работающее.
final class InstallScriptTests: XCTestCase {

    private func script() -> String {
        SystemEngineInstaller.installScript(
            engine: URL(fileURLWithPath: "/tmp/bundle/awgroute-engine"),
            backend: URL(fileURLWithPath: "/tmp/bundle/amnezia-box"),
            plist: "<?xml version=\"1.0\"?>\n<plist><dict><key>Label</key></dict></plist>")
    }

    /// Разбор настоящей оболочкой. Опечатка в heredoc или в кавычках иначе
    /// обнаружилась бы на машине пользователя, посреди установки.
    private func assertParses(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let path = NSTemporaryDirectory() + "/awgroute-script-\(UUID().uuidString).sh"
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-n", path]
        let errors = Pipe()
        process.standardError = errors
        try? process.run()
        process.waitUntilExit()

        let detail = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "оболочка не разобрала скрипт: \(detail)",
                       file: file, line: line)
    }

    func testTheInstallScriptParses() { assertParses(script()) }
    func testTheUninstallScriptParses() { assertParses(SystemEngineInstaller.uninstallScript) }

    func testNothingWorkingIsTouchedBeforeEverythingNewIsReady() throws {
        let text = script()
        let staged = try XCTUnwrap(text.range(of: "/backend\n")).lowerBound
        let bootout = try XCTUnwrap(text.range(of: "launchctl bootout system/dev.awgroute.engine")).lowerBound

        XCTAssertLessThan(staged, bootout,
                          "выгружать демон раньше, чем готовы новые файлы, нельзя: "
                          + "отказ на середине оставит машину без резолвинга")
    }

    func testTheOldBackendIsWaitedForAndItsPidFileSurvivesIfItIsAlive() throws {
        let text = script()
        let kill = try XCTUnwrap(text.range(of: "kill \"$legacy_pid\"")).lowerBound
        let wait = try XCTUnwrap(text.range(of: "kill -0 \"$legacy_pid\"")).lowerBound
        let remove = try XCTUnwrap(text.range(of: "rm -f '\(EngineProtocol.Paths.pidFile)'")).lowerBound

        XCTAssertLessThan(kill, wait, "после TERM надо дождаться смерти")
        XCTAssertLessThan(wait, remove, "pid-файл убирается последним")
        // Условно: живой backend, у которого отняли pid-файл, не остановит уже никто.
        XCTAssertTrue(text.contains("! kill -0 \"$legacy_pid\""),
                      "удаление pid-файла должно быть условным")
    }

    func testTheLaunchdJobDoesNotTravelThroughATemporaryFile() {
        let text = script()
        XCTAssertTrue(text.contains("<<'AWGROUTE_LAUNCHD_JOB'"),
                      "задание вкладывается закавыченным heredoc'ом")
        XCTAssertFalse(text.lowercased().contains("tmpdir"), "задание не должно ехать через временный каталог")
        XCTAssertFalse(text.contains("/var/folders"), text)
    }

    func testTheBinariesAreSwappedByRenameRatherThanRemoveAndCopy() {
        let text = script()
        XCTAssertTrue(text.contains("mv -f"), "подмена переименованием: атомарно и без ETXTBSY")
        XCTAssertFalse(text.contains("rm -f '\(EngineProtocol.Names.installedEngine)'"),
                       "удалять работающий движок перед копированием нельзя")
    }

    func testAFailedBootstrapPutsTheOldJobBack() {
        XCTAssertTrue(script().contains("plist.previous"),
                      "отказ launchd не должен оставлять машину без движка")
    }
}
