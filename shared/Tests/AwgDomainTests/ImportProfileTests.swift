import XCTest
@testable import AwgDomain

final class ImportProfileTests: XCTestCase {

    private var repo: FakeProfileRepo!
    private var secrets: FakeSecrets!
    private var parser: FakeParser!
    private let fixedID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func makeImport() -> ImportProfile {
        let id = fixedID
        return ImportProfile(parser: parser, repository: repo, secrets: secrets,
                             now: { Date(timeIntervalSince1970: 0) },
                             newID: { id })
    }

    override func setUp() {
        super.setUp()
        repo = FakeProfileRepo()
        secrets = FakeSecrets()
        parser = FakeParser()
    }

    func testSecretsGoToStoreAndProfileKeepsPlaceholders() throws {
        var parsed = Sample.config(withPSK: true)
        parsed.interface.privateKey = "REAL-PRIVATE"
        parsed.peers[0].presharedKey = "REAL-PSK"
        parser.result = ParsedConfig(config: parsed, warnings: [])

        let result = try makeImport()(confText: "ignored", name: "office")

        XCTAssertEqual(secrets.privateKeys[fixedID], "REAL-PRIVATE")
        XCTAssertEqual(secrets.psks["\(fixedID)-0"], "REAL-PSK")
        // На диск секреты не попадают ни при каких обстоятельствах.
        XCTAssertEqual(result.profile.config.interface.privateKey, Profile.secretPlaceholder)
        XCTAssertEqual(result.profile.config.peers[0].presharedKey, Profile.secretPlaceholder)
        XCTAssertEqual(repo.stored[fixedID]?.name, "office")
    }

    func testWarningsAreSurfaced() throws {
        parser.result = ParsedConfig(config: Sample.config(),
                                     warnings: [.unknownKey(section: .interface, key: "Foo")])
        let result = try makeImport()(confText: "x", name: "n")
        XCTAssertEqual(result.warnings, [.unknownKey(section: .interface, key: "Foo")])
    }

    func testFailedSaveRollsBackKeychain() {
        // Иначе в Keychain остаются секреты профиля, которого нет ни в одном списке,
        // и удалить их пользователю нечем.
        repo.saveError = CocoaError(.fileWriteNoPermission)
        var parsed = Sample.config(withPSK: true)
        parsed.interface.privateKey = "REAL-PRIVATE"
        parsed.peers[0].presharedKey = "REAL-PSK"
        parser.result = ParsedConfig(config: parsed, warnings: [])

        XCTAssertThrowsError(try makeImport()(confText: "x", name: "n"))
        XCTAssertNil(secrets.privateKeys[fixedID])
        XCTAssertNil(secrets.psks["\(fixedID)-0"])
    }

    func testParserFailurePropagatesAndWritesNothing() {
        parser.error = AwgConfigError.missingSection("Interface")
        XCTAssertThrowsError(try makeImport()(confText: "x", name: "n")) { error in
            XCTAssertEqual(error as? AwgConfigError, .missingSection("Interface"))
        }
        XCTAssertTrue(repo.stored.isEmpty)
        XCTAssertTrue(secrets.privateKeys.isEmpty)
    }

    func testDeleteRemovesProfileAndSecrets() throws {
        let profile = Sample.profile(fixedID, withPSK: true)
        repo.stored[fixedID] = profile
        secrets.privateKeys[fixedID] = "k"
        secrets.psks["\(fixedID)-0"] = "p"

        try DeleteProfile(repository: repo, secrets: secrets)(profile)

        XCTAssertTrue(repo.stored.isEmpty)
        XCTAssertNil(secrets.privateKeys[fixedID])
        XCTAssertNil(secrets.psks["\(fixedID)-0"])
    }
}
