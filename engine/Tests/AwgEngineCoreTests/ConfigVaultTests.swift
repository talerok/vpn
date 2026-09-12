import XCTest
import Darwin
import AwgDomain
@testable import AwgEngineCore

/// Права на файл с распакованным приватным ключом.
///
/// Скрипт выкусывания показал, что до этого теста ослабление прав до 0644 в
/// каталоге 0755 не роняло ни одной проверки: ключ становился читаемым любому
/// пользователю машины, и набор оставался зелёным.
final class ConfigVaultTests: XCTestCase {

    private var directory: String!
    private var vault: EphemeralConfigVault!

    override func setUp() {
        super.setUp()
        directory = "/tmp/awgroute-vault-\(UUID().uuidString.prefix(8))"
        vault = EphemeralConfigVault(path: directory + "/active-config.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: directory)
        super.tearDown()
    }

    func testConfigIsReadableOnlyByItsOwner() throws {
        let path = try vault.store(Data(#"{"private_key":"secret"}"#.utf8))

        var file = stat()
        XCTAssertEqual(stat(path, &file), 0)
        XCTAssertEqual(file.st_mode & 0o777, 0o600, "конфиг содержит приватный ключ")

        var folder = stat()
        XCTAssertEqual(stat(directory, &folder), 0)
        XCTAssertEqual(folder.st_mode & 0o777, 0o700, "каталог не должен просматриваться")
    }

    func testDiscardRemovesTheKeyFromDisk() throws {
        let path = try vault.store(Data(#"{"private_key":"secret"}"#.utf8))
        vault.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testStoreReplacesAPreviousConfig() throws {
        _ = try vault.store(Data("first".utf8))
        let path = try vault.store(Data("second".utf8))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "second")
    }
}
