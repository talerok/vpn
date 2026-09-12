import XCTest
@testable import AwgDomain

final class BuildTunnelSpecTests: XCTestCase {

    private var secrets: FakeSecrets!
    private var rules: FakeRules!
    private var validator: FakeRulesValidator!
    private let id = UUID()

    private func makeBuild() -> BuildTunnelSpec {
        BuildTunnelSpec(materialize: MaterializeProfile(secrets: secrets),
                        rules: rules,
                        validator: validator)
    }

    override func setUp() {
        super.setUp()
        secrets = FakeSecrets()
        rules = FakeRules()
        validator = FakeRulesValidator()
    }

    func testSpecCarriesRealSecretsAndSavedRules() throws {
        secrets.privateKeys[id] = "REAL-PRIVATE"
        secrets.psks["\(id)-0"] = "REAL-PSK"
        rules.rules = RoutingRules(fallback: .direct)

        let spec = try makeBuild()(profile: Sample.profile(id, withPSK: true))

        XCTAssertEqual(spec.profileID, id)
        XCTAssertEqual(spec.config.interface.privateKey, "REAL-PRIVATE")
        XCTAssertEqual(spec.config.peers[0].presharedKey, "REAL-PSK")
        XCTAssertEqual(spec.rules.fallback, .direct)
    }

    func testMissingPrivateKeyIsNamed() {
        // Пустой Keychain — не повод молча подняться без ключа.
        XCTAssertThrowsError(try makeBuild()(profile: Sample.profile(id))) { error in
            XCTAssertEqual(error as? SpecBuildError, .privateKeyMissing(profileName: "test"))
        }
    }

    func testMissingPresharedKeyIsNamedWithItsPeer() {
        secrets.privateKeys[id] = "REAL-PRIVATE"
        // Молчаливый nil давал туннель без PSK, висящий без хендшейка.
        XCTAssertThrowsError(try makeBuild()(profile: Sample.profile(id, withPSK: true))) { error in
            XCTAssertEqual(error as? SpecBuildError,
                           .presharedKeyMissing(profileName: "test", peerIndex: 0))
        }
    }

    func testUnavailableKeychainIsDistinctFromMissingSecret() {
        // «Keychain заблокирован» и «секрета нет» лечатся по-разному.
        secrets.failOnRead = CocoaError(.userCancelled)
        XCTAssertThrowsError(try makeBuild()(profile: Sample.profile(id))) { error in
            guard case .secretStoreUnavailable = error as? SpecBuildError else {
                return XCTFail("ожидался secretStoreUnavailable, получено \(error)")
            }
        }
    }

    func testBrokenRulesStopTheConnection() {
        // Раньше битый rules.json глотался через `try?`: пользователь подключался
        // без своих правил и никак об этом не узнавал.
        secrets.privateKeys[id] = "REAL-PRIVATE"
        validator.result = .rejected(.unknownRuleSet(tag: "geoip-ru"))
        XCTAssertThrowsError(try makeBuild()(profile: Sample.profile(id))) { error in
            XCTAssertEqual(error as? SpecBuildError, .rulesRejected(.unknownRuleSet(tag: "geoip-ru")))
        }
    }
}
