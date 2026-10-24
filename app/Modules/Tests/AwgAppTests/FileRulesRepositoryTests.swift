import XCTest
import AwgDomain
@testable import AwgInfrastructure

/// Файл правил правят и руками, поэтому опечатка в нём — обычное дело.
final class FileRulesRepositoryTests: XCTestCase {

    private var file: URL!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileRulesRepositoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("rules.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    }

    func testAnUnreadableFileIsLeftAsItIs() throws {
        // Раньше нечитаемый файл уходил в перевод со старого формата и тут же
        // перезаписывался тем, что из перевода вышло.
        let typo = Data(#"{"rules":[{"matchers":[{"kind":"ipCIDR","values":["1.2.3.0/24"]}],"decision":"direct"},]}"#.utf8)
        try typo.write(to: file)

        let loaded = FileRulesRepository(file: file).load()

        XCTAssertEqual(loaded.rules, .empty)
        XCTAssertNotNil(loaded.unreadable)
        XCTAssertEqual(try Data(contentsOf: file), typo, "файл переписан при чтении")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path),
                       ["rules.json"], "рядом с файлом появилось что-то ещё")
    }

    func testTheReasonPointsAtTheField() throws {
        try Data(#"{"rules":[{"matchers":[{"kind":"ipCIDR","values":"1.2.3.0/24"}],"decision":"direct"}],"ruleSets":[],"fallback":"vpn"}"#.utf8)
            .write(to: file)

        let reason = try XCTUnwrap(FileRulesRepository(file: file).load().unreadable)

        XCTAssertTrue(reason.hasPrefix("rules.0.matchers.0.values:"), reason)
    }

    func testAMissingFileIsNotAnError() {
        XCTAssertEqual(FileRulesRepository(file: file).load(), RulesLoad(rules: .empty))
    }
}
