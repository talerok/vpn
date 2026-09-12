import XCTest
@testable import AwgDomain

final class ProfileSchemaTests: XCTestCase {

    private let body = """
    "id":"11111111-2222-3333-4444-555555555555",
    "name":"office","notes":"","createdAt":0,
    "config":{"interface":{"address":["10.0.0.1/32"],"privateKey":"<keychain-ref>","dns":[]},
              "peers":[{"publicKey":"p","endpointHost":"1.2.3.4","endpointPort":51820,
                        "allowedIPs":["0.0.0.0/0"]}]}
    """

    func testProfileWithoutSchemaVersionReadsAsLegacyAndUpgrades() throws {
        // Файлы, записанные до появления версии, — это известный возраст, а не ошибка.
        let profile = try JSONDecoder().decode(Profile.self, from: Data("{\(body)}".utf8))
        XCTAssertEqual(profile.name, "office")
        XCTAssertEqual(profile.schemaVersion, Profile.currentSchemaVersion)
    }

    func testNewerSchemaIsRefusedInsteadOfMisread() {
        // Читать «как получится» файл из будущей версии — верный способ потерять
        // данные при следующей записи.
        let data = Data("{\"schemaVersion\":99,\(body)}".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(Profile.self, from: data)) { error in
            XCTAssertEqual(error as? ProfileSchemaError,
                           .tooNew(found: 99, supported: Profile.currentSchemaVersion))
        }
    }

    func testRoundTripKeepsVersion() throws {
        let original = Sample.profile()
        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(Profile.self, from: data)
        XCTAssertEqual(restored, original)
        XCTAssertEqual(restored.schemaVersion, Profile.currentSchemaVersion)
    }

    func testMaskedPrivateKeyIsNilWhileSecretLivesInKeychain() {
        XCTAssertNil(Sample.profile().maskedPrivateKey)
        var withKey = Sample.profile()
        withKey.config.interface.privateKey = "abcdefghijklmnop"
        XCTAssertEqual(withKey.maskedPrivateKey, "abcd…mnop")
    }
}
