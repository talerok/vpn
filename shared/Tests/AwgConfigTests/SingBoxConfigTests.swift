import XCTest
import AwgDomain
@testable import AwgConfig

final class SingBoxConfigTests: XCTestCase {

    private let runtime = SingBoxConfig.Runtime(
        cacheFilePath: "/var/db/awgroute-engine/backend-cache.db"
    )

    private func config(dns: [String] = [], mtu: UInt32? = nil) -> AwgConfig {
        AwgConfig(
            interface: .init(address: ["10.8.0.2/24"], privateKey: "pk", dns: dns, mtu: mtu),
            peers: [.init(publicKey: "pub", endpointHost: "1.2.3.4", endpointPort: 51820,
                          allowedIPs: ["0.0.0.0/0"])]
        )
    }

    private func spec(dns: [String] = [], mtu: UInt32? = nil,
                      rules: RoutingRules = .empty) -> TunnelSpec {
        TunnelSpec(profileID: UUID(), profileName: "test",
                   config: config(dns: dns, mtu: mtu),
                   rules: rules)
    }

    private func render(_ spec: TunnelSpec) throws -> [String: Any] {
        let data = try SingBoxConfig.render(spec: spec, runtime: runtime)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Endpoint

    func testEndpointFieldsMinimal() throws {
        let root = try render(spec())
        let endpoints = try XCTUnwrap(root["endpoints"] as? [[String: Any]])
        let endpoint = try XCTUnwrap(endpoints.first)
        XCTAssertEqual(endpoint["type"] as? String, "awg")
        XCTAssertEqual(endpoint["tag"] as? String, "vpn")
        XCTAssertEqual(endpoint["private_key"] as? String, "pk")
        XCTAssertEqual(endpoint["address"] as? [String], ["10.8.0.2/24"])
        XCTAssertEqual(endpoint["useIntegratedTun"] as? Bool, false)
        XCTAssertNil(endpoint["jc"], "необъявленные параметры обфускации не должны появляться")

        let peers = try XCTUnwrap(endpoint["peers"] as? [[String: Any]])
        XCTAssertEqual(peers.first?["address"] as? String, "1.2.3.4")
        XCTAssertEqual(peers.first?["port"] as? UInt16, 51820)
        XCTAssertNil(peers.first?["preshared_key"])
    }

    func testEndpointKeepsExplicitZero() throws {
        // S3 = 0 — заданное значение, а не отсутствие: backend различает их.
        var cfg = config()
        cfg.interface.s3 = 0
        let root = try render(TunnelSpec(profileID: UUID(), profileName: "t", config: cfg, rules: .empty))
        let endpoint = try XCTUnwrap((root["endpoints"] as? [[String: Any]])?.first)
        XCTAssertEqual(endpoint["s3"] as? Int, 0)
    }

    func testAwg3FieldsAreStrings() throws {
        var cfg = config()
        cfg.interface.headerProtectionKey = "aGVhZGVy"
        cfg.interface.rekeyAfterTime = AwgRange("100-120")
        cfg.interface.contentPaddingAddition = AwgRange(10)
        cfg.peers[0].persistentKeepalive = AwgRange("25-35")

        let root = try render(TunnelSpec(profileID: UUID(), profileName: "t", config: cfg, rules: .empty))
        let endpoint = try XCTUnwrap((root["endpoints"] as? [[String: Any]])?.first)
        XCTAssertEqual(endpoint["header_protection_key"] as? String, "aGVhZGVy")
        // Диапазон уезжает дословно: рандомизация внутри интервала — смысл параметра.
        XCTAssertEqual(endpoint["rekey_after_time"] as? String, "100-120")
        XCTAssertEqual(endpoint["content_padding_addition"] as? String, "10")
        let peers = try XCTUnwrap(endpoint["peers"] as? [[String: Any]])
        XCTAssertEqual(peers.first?["persistent_keepalive_interval"] as? String, "25-35")
    }

    func testIPv6PeerEndpoint() throws {
        var cfg = config()
        cfg.peers[0].endpointHost = "2001:db8::1"
        let root = try render(TunnelSpec(profileID: UUID(), profileName: "t", config: cfg, rules: .empty))
        let endpoint = try XCTUnwrap((root["endpoints"] as? [[String: Any]])?.first)
        let peers = try XCTUnwrap(endpoint["peers"] as? [[String: Any]])
        XCTAssertEqual(peers.first?["address"] as? String, "2001:db8::1")
    }

    // MARK: - Route

    func testRouteDefaults() throws {
        let route = try XCTUnwrap(try render(spec())["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["action"] as? String, "sniff")
        XCTAssertEqual(rules.dropFirst().first?["action"] as? String, "hijack-dns")
        XCTAssertEqual(route["final"] as? String, "vpn")
        XCTAssertEqual((route["default_domain_resolver"] as? [String: Any])?["server"] as? String, "local")
        XCTAssertEqual(route["auto_detect_interface"] as? Bool, true)
    }

    func testServiceRulesComeFirstAndExactlyOnce() throws {
        // `sniff` и `hijack-dns` — не правила маршрутизации, а условие того, что
        // остальные заработают: без первого не видно домена в TLS/HTTP, без второго
        // DNS уходит мимо sing-box. Пользователь их не задаёт и продублировать не
        // может: в типе их попросту нет.
        let route = try XCTUnwrap(try render(spec(rules: RoutingRules(
            rules: [.init(matchers: [.domainSuffix(["example.com"])], decision: .direct)]
        )))["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.filter { ($0["action"] as? String) == "sniff" }.count, 1)
        XCTAssertEqual(rules.filter { ($0["action"] as? String) == "hijack-dns" }.count, 1)
        XCTAssertEqual(rules.first?["action"] as? String, "sniff")
        XCTAssertEqual(rules[2]["domain_suffix"] as? [String], ["example.com"])
    }

    func testEveryMatcherAndDecisionRenders() throws {
        // Список матчеров закрыт, поэтому его можно проверить целиком — и это
        // единственная защита от «переименовали поле, а рендерер молчит».
        let route = try XCTUnwrap(try render(spec(rules: RoutingRules(
            rules: [
                .init(matchers: [.privateAddress], decision: .direct),
                .init(matchers: [.domainSuffix([".ru"])], decision: .direct),
                .init(matchers: [.domainKeyword(["ads"])], decision: .reject),
                .init(matchers: [.domainExact(["example.com"])], decision: .vpn),
                .init(matchers: [.port([53, 443])], decision: .vpn),
                .init(matchers: [.ruleSet(["geoip-ru"])], decision: .direct),
                .init(matchers: [.ipCIDR(["150.171.109.0/24", "2001:db8::/32"])], decision: .direct),
            ],
            ruleSets: [.init(tag: "geoip-ru", url: "https://example.com/geoip-ru.srs")]
        )))["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]]).dropFirst(2)

        XCTAssertEqual(rules.map { $0.keys.sorted() }, [
            ["ip_is_private", "outbound"],
            ["domain_suffix", "outbound"],
            ["action", "domain_keyword"],
            ["domain", "outbound"],
            ["outbound", "port"],
            ["outbound", "rule_set"],
            ["ip_cidr", "outbound"],
        ])
        XCTAssertEqual(rules.last?["ip_cidr"] as? [String], ["150.171.109.0/24", "2001:db8::/32"])
        XCTAssertEqual(rules.first?["outbound"] as? String, "direct")
        XCTAssertEqual(rules.dropFirst(2).first?["action"] as? String, "reject")
        XCTAssertEqual(rules.dropFirst(3).first?["outbound"] as? String, "vpn")
    }

    func testRuleSetCarriesTheConstantPartTheUserNeverSees() throws {
        // Три поля пользователя разворачиваются в набор опций sing-box. Резолвер
        // `local` здесь обязателен: без него набор качается через DNS туннеля,
        // которого в момент старта ещё нет, и старт падает на `initial rule-set`.
        let route = try XCTUnwrap(try render(spec(rules: RoutingRules(
            rules: [.init(matchers: [.ruleSet(["geoip-ru"])], decision: .direct)],
            ruleSets: [.init(tag: "geoip-ru",
                             url: "https://example.com/geoip-ru.srs",
                             updateIntervalDays: 3)]
        )))["route"] as? [String: Any])
        let set = try XCTUnwrap((route["rule_set"] as? [[String: Any]])?.first)

        XCTAssertEqual(set["type"] as? String, "remote")
        XCTAssertEqual(set["format"] as? String, "binary")
        XCTAssertEqual(set["update_interval"] as? String, "3d")
        let client = try XCTUnwrap(set["http_client"] as? [String: Any])
        XCTAssertEqual((client["domain_resolver"] as? [String: Any])?["server"] as? String, "local")
    }

    func testRuleSetFormatFollowsTheAddress() throws {
        let route = try XCTUnwrap(try render(spec(rules: RoutingRules(
            rules: [.init(matchers: [.ruleSet(["src"])], decision: .direct)],
            ruleSets: [.init(tag: "src", url: "https://example.com/list.json")]
        )))["route"] as? [String: Any])
        XCTAssertEqual((route["rule_set"] as? [[String: Any]])?.first?["format"] as? String, "source")
    }

    func testReservedVpnTagIsRemappedWhenEndpointTagDiffers() throws {
        var custom = runtime
        custom.endpointTag = "awg0"
        let data = try SingBoxConfig.render(spec: spec(rules: RoutingRules(
            rules: [.init(matchers: [.domainSuffix(["a.com"])], decision: .vpn)]
        )), runtime: custom)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        XCTAssertEqual(route["final"] as? String, "awg0")
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains { ($0["outbound"] as? String) == "awg0" })
        XCTAssertFalse(rules.contains { ($0["outbound"] as? String) == "vpn" })
    }

    func testUserFinalDirectIsRespected() throws {
        let route = try XCTUnwrap(
            try render(spec(rules: RoutingRules(fallback: .direct)))["route"] as? [String: Any])
        XCTAssertEqual(route["final"] as? String, "direct")
    }

    // MARK: - DNS

    func testDNSDefaultsFollowProfile() throws {
        let dns = try XCTUnwrap(try render(spec(dns: ["9.9.9.9"]))["dns"] as? [String: Any])
        let servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
        XCTAssertEqual(servers.first?["server"] as? String, "9.9.9.9")
        XCTAssertEqual(servers.first?["detour"] as? String, "vpn")
        XCTAssertEqual(dns["final"] as? String, "remote")
    }

    func testCGNATResolverIsNotUsedAsRemote() throws {
        // 100.64.0.1 — внутренний резолвер VPN-сервера, до подъёма туннеля недостижим.
        let dns = try XCTUnwrap(try render(spec(dns: ["100.64.0.1", "8.8.4.4"]))["dns"] as? [String: Any])
        let servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
        XCTAssertEqual(servers.first?["server"] as? String, "8.8.4.4")
    }


    // MARK: - TUN и experimental

    func testTunMTUDefaultsAndFollowsProfile() throws {
        let byDefault = try XCTUnwrap((try render(spec())["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(byDefault["mtu"] as? UInt32, 1376)

        let fromProfile = try XCTUnwrap((try render(spec(mtu: 1280))["inbounds"] as? [[String: Any]])?.first)
        XCTAssertEqual(fromProfile["mtu"] as? UInt32, 1280)
    }

    func testTheBackendGetsNoControlAPI() throws {
        // `clash_api` — управляющий интерфейс на loopback: чтение адресов
        // назначения всего трафика и правка роутинга на ходу. Держался он на
        // токене, который ездил в снимке состояния, то есть был доступен любому
        // процессу пользователя. Убран вместе со счётчиком трафика.
        let experimental = try XCTUnwrap(try render(spec())["experimental"] as? [String: Any])
        XCTAssertNil(experimental["clash_api"])
        let cache = try XCTUnwrap(experimental["cache_file"] as? [String: Any])
        XCTAssertEqual(cache["path"] as? String, "/var/db/awgroute-engine/backend-cache.db")
        XCTAssertEqual(cache["enabled"] as? Bool, true)
    }

    // MARK: - Отказы

    func testSpecWithoutPeersIsRejected() {
        var cfg = config()
        cfg.peers = []
        let bad = TunnelSpec(profileID: UUID(), profileName: "t", config: cfg, rules: .empty)
        XCTAssertThrowsError(try SingBoxConfig.render(spec: bad, runtime: runtime)) { error in
            XCTAssertEqual(error as? SpecRejection, .emptyPeerList)
        }
    }

    func testSpecWithPlaceholderKeyIsRejected() {
        // Плейсхолдер означает, что секрет не подставили: запускать такое нельзя.
        var cfg = config()
        cfg.interface.privateKey = Profile.secretPlaceholder
        let bad = TunnelSpec(profileID: UUID(), profileName: "t", config: cfg, rules: .empty)
        XCTAssertThrowsError(try SingBoxConfig.render(spec: bad, runtime: runtime)) { error in
            XCTAssertEqual(error as? SpecRejection, .missingPrivateKey)
        }
    }

    func testARuleReferringToAMissingRuleSetIsRejectedBeforeRendering() {
        // Единственный вид ошибки, который в типизированных правилах остался
        // выразимым. Раньше backend узнавал о ней отказом при старте туннеля.
        let bad = spec(rules: RoutingRules(
            rules: [.init(matchers: [.ruleSet(["geoip-ru"])], decision: .direct)]))
        XCTAssertThrowsError(try SingBoxConfig.render(spec: bad, runtime: runtime)) { error in
            XCTAssertEqual(error as? SpecRejection, .unknownRuleSet(tag: "geoip-ru"))
        }
    }
}
