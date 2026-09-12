import XCTest
import AwgDomain
@testable import AwgConfig

final class AwgConfigParserTests: XCTestCase {

    private func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: name, withExtension: "conf", subdirectory: "Fixtures"),
            "фикстура \(name).conf не попала в бандл")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func parse(_ name: String) throws -> ParsedConfig {
        try AwgConfigParser.parse(try fixture(name))
    }

    // MARK: - Разбор

    func testMinimal() throws {
        let cfg = try parse("minimal").config
        XCTAssertEqual(cfg.interface.address, ["10.8.0.2/24"])
        XCTAssertEqual(cfg.interface.privateKey, "aGVsbG93b3JsZGZha2Vwcml2YXRla2V5MTIzNDU2Nzg5MA==")
        XCTAssertEqual(cfg.interface.dns, [])
        XCTAssertNil(cfg.interface.mtu)
        XCTAssertNil(cfg.interface.jc)
        XCTAssertEqual(cfg.peers.count, 1)
        XCTAssertEqual(cfg.peers[0].endpointHost, "198.51.100.10")
        XCTAssertEqual(cfg.peers[0].endpointPort, 51820)
        XCTAssertEqual(cfg.peers[0].allowedIPs, ["0.0.0.0/0"])
        XCTAssertNil(cfg.peers[0].presharedKey)
    }

    func testFullAwg() throws {
        let cfg = try parse("full_awg").config
        let i = cfg.interface
        XCTAssertEqual(i.dns, ["1.1.1.1", "1.0.0.1"])
        XCTAssertEqual(i.mtu, 1280)
        XCTAssertEqual(i.listenPort, 51820)
        XCTAssertEqual(i.jc, 4)
        XCTAssertEqual(i.jmin, 40)
        XCTAssertEqual(i.jmax, 70)
        XCTAssertEqual(i.s1, 50)
        XCTAssertEqual(i.s2, 100)
        XCTAssertEqual(i.i1, "<b 0xf6><t><r 10>")
        XCTAssertEqual(i.i2, "<b 0x00 0x01><r 30>")
        // Пустые I3-I5 — это отсутствие значения, а не пустая строка.
        XCTAssertNil(i.i3)
        XCTAssertNil(i.i4)
        XCTAssertNil(i.i5)
        XCTAssertEqual(cfg.peers[0].presharedKey, "ZmFrZXByZXNoYXJlZGtleWZvcnRlc3RpbmcxMjM0NTY3ODkwYWE=")
        XCTAssertEqual(cfg.peers[0].endpointHost, "vpn.example.com")
        XCTAssertEqual(cfg.peers[0].allowedIPs, ["0.0.0.0/0", "::/0"])
        XCTAssertEqual(cfg.peers[0].persistentKeepalive, AwgRange(25))
    }

    func testNoPSK() throws {
        let cfg = try parse("no_psk").config
        XCTAssertNil(cfg.peers[0].presharedKey)
        XCTAssertEqual(cfg.peers[0].persistentKeepalive, AwgRange(25))
        XCTAssertEqual(cfg.interface.dns, ["9.9.9.9"])
    }

    func testIPv6Endpoint() throws {
        let cfg = try parse("ipv6_endpoint").config
        XCTAssertEqual(cfg.interface.address, ["10.0.0.7/32", "fd00::7/128"])
        XCTAssertEqual(cfg.peers[0].endpointHost, "2001:db8::1")
        XCTAssertEqual(cfg.peers[0].endpointPort, 51820)
    }

    func testMultiPeer() throws {
        let cfg = try parse("multi_peer").config
        XCTAssertEqual(cfg.peers.count, 2)
        XCTAssertEqual(cfg.peers[0].endpointHost, "peer1.example.com")
        XCTAssertEqual(cfg.peers[1].endpointHost, "peer2.example.com")
        XCTAssertEqual(cfg.peers[1].persistentKeepalive, AwgRange(30))
    }

    func testDuplicateInterfaceSectionMerges() throws {
        // Раньше второй [Interface] затирал первый и парсер падал на missing Address.
        let cfg = try AwgConfigParser.parse("""
        [Interface]
        Address = 10.0.0.1/32

        [Peer]
        PublicKey = def
        Endpoint = 1.2.3.4:51820
        AllowedIPs = 0.0.0.0/0

        [Interface]
        PrivateKey = abc
        """).config
        XCTAssertEqual(cfg.interface.address, ["10.0.0.1/32"])
        XCTAssertEqual(cfg.interface.privateKey, "abc")
    }

    // MARK: - Предупреждения

    func testUnsupportedAndUnknownKeysBecomeTypedWarnings() throws {
        let warnings = try parse("with_unknown_keys").warnings
        XCTAssertTrue(warnings.contains(.unsupportedParameter(key: "J1", value: "something")))
        XCTAssertTrue(warnings.contains(.unsupportedParameter(key: "Itime", value: "60")))
        XCTAssertTrue(warnings.contains(.unknownKey(section: .interface, key: "SomeRandomKey")))
    }

    func testUnknownPeerKeyIsWarning() throws {
        let warnings = try AwgConfigParser.parse("""
        [Interface]
        Address = 10.0.0.1/32
        PrivateKey = abc

        [Peer]
        PublicKey = abc
        Endpoint = 1.2.3.4:51820
        AllowedIPs = 0.0.0.0/0
        SomePeerKey = value
        """).warnings
        XCTAssertTrue(warnings.contains(.unknownKey(section: .peer, key: "SomePeerKey")))
    }

    func testHeaderProtectionRequiresLargeS() throws {
        // backend откажется стартовать: "s4 must be at least 12 when
        // header_protection_key is set". Ловим на импорте.
        let warnings = try AwgConfigParser.parse("""
        [Interface]
        Address = 10.0.0.1/32
        PrivateKey = abc
        S1 = 643
        S4 = 8
        HeaderProtectionKey = ZmFrZQ==

        [Peer]
        PublicKey = def
        Endpoint = 1.2.3.4:51820
        AllowedIPs = 0.0.0.0/0
        """).warnings
        XCTAssertTrue(warnings.contains(
            .headerProtectionNeedsLargerS(offending: [ObfuscationSize(name: "S4", value: 8)],
                                          minimum: 12)),
            "warnings: \(warnings)")
    }

    func testUnknownObfuscationTagWarns() throws {
        // <c> (счётчик пакетов) был в AWG 1.5, в amneziawg-go v3 его нет.
        // Backend отвергает такой профиль на старте: IPC error -22.
        let warnings = try AwgConfigParser.parse("""
        [Interface]
        Address = 10.0.0.1/32
        PrivateKey = abc
        I1 = <b 0xf6><c><t><r 10>

        [Peer]
        PublicKey = def
        Endpoint = 1.2.3.4:51820
        AllowedIPs = 0.0.0.0/0
        """).warnings
        XCTAssertTrue(warnings.contains { warning in
            if case .unknownObfuscationTag(let key, let tag, _) = warning { return key == "I1" && tag == "c" }
            return false
        }, "warnings: \(warnings)")

        // Валидные теги молчат.
        XCTAssertEqual(AwgConfigParser.unknownTagWarnings("<b 0xf6><t><r 10><rc 5><dz>", key: "I1"), [])
    }

    func testRangeCollapseReportsWhatItDid() throws {
        let warnings = try AwgConfigParser.parse("""
        [Interface]
        Address = 10.0.0.1/32
        PrivateKey = abc
        Jc = 4-8

        [Peer]
        PublicKey = def
        Endpoint = 1.2.3.4:51820
        AllowedIPs = 0.0.0.0/0
        """).warnings
        XCTAssertTrue(warnings.contains(.rangeCollapsed(key: "Jc", raw: "4-8", used: "6")),
                      "warnings: \(warnings)")
    }

    // MARK: - AWG 3.x

    func testAwg31RangesArePreservedVerbatim() throws {
        let parsed = try parse("awg31_ranges")
        let i = parsed.config.interface
        // Диапазон НЕ схлопывается: рандомизация внутри интервала — смысл параметра.
        XCTAssertEqual(parsed.config.peers[0].persistentKeepalive, AwgRange("25-35"))
        XCTAssertEqual(parsed.config.peers[0].persistentKeepalive?.description, "25-35")
        XCTAssertEqual(i.rekeyAfterTime, AwgRange("100-120"))
        XCTAssertEqual(i.rekeyTimeout, AwgRange("3-8"))
        XCTAssertEqual(i.rejectAfterTime, AwgRange("150-180"))
        XCTAssertEqual(i.keepaliveTimeout, AwgRange("7-13"))
        XCTAssertEqual(i.maxHandshakeAttempts, AwgRange("15-20"))
        XCTAssertEqual(i.contentPaddingAddition, AwgRange("10-100"))
        XCTAssertNotNil(i.headerProtectionKey)
        XCTAssertEqual(i.jc, 4)
        XCTAssertEqual(i.s3, 1051)
        // Всё поддержано backend'ом — предупреждать не о чем.
        XCTAssertEqual(parsed.warnings, [], "неожиданные предупреждения: \(parsed.warnings)")
    }

    func testParsingIsDeterministic() throws {
        let text = try fixture("awg31_ranges")
        XCTAssertEqual(try AwgConfigParser.parse(text).config,
                       try AwgConfigParser.parse(text).config)
    }

    func testAwgRangeParsingAndCodable() throws {
        XCTAssertEqual(AwgRange("25")?.description, "25")
        XCTAssertEqual(AwgRange(" 25 - 35 ")?.description, "25-35")
        XCTAssertFalse(try XCTUnwrap(AwgRange("25")).isRange)
        XCTAssertTrue(try XCTUnwrap(AwgRange("25-35")).isRange)
        XCTAssertNil(AwgRange("35-25"), "верхняя граница ниже нижней")
        XCTAssertNil(AwgRange("1-2-3"))
        XCTAssertNil(AwgRange("abc"))

        // Профили, сохранённые до AWG 3.x, хранят скаляр ЧИСЛОМ — должны читаться.
        XCTAssertEqual(try JSONDecoder().decode(AwgRange.self, from: Data("25".utf8)), AwgRange(25))
        XCTAssertEqual(try JSONDecoder().decode(AwgRange.self, from: Data("\"25-35\"".utf8)),
                       AwgRange("25-35"))
        // Пишем всегда строкой.
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(AwgRange("25-35")), as: UTF8.self),
                       "\"25-35\"")
    }

    func testLegacyProfileWithNumericKeepaliveDecodes() throws {
        let legacy = """
        {"interface":{"address":["10.0.0.1/32"],"privateKey":"abc","dns":[]},
         "peers":[{"publicKey":"def","endpointHost":"1.2.3.4","endpointPort":51820,
                   "allowedIPs":["0.0.0.0/0"],"persistentKeepalive":25}]}
        """
        let cfg = try JSONDecoder().decode(AwgConfig.self, from: Data(legacy.utf8))
        XCTAssertEqual(cfg.peers[0].persistentKeepalive, AwgRange(25))
    }

    // MARK: - Отказы

    func testMalformedNumberThrows() {
        XCTAssertThrowsError(try AwgConfigParser.parse("""
        [Interface]
        Address = 10.0.0.1/32
        PrivateKey = abc
        MTU = 12-34-56

        [Peer]
        PublicKey = abc
        Endpoint = 1.2.3.4:51820
        AllowedIPs = 0.0.0.0/0
        """)) { error in
            XCTAssertEqual(error as? AwgConfigError, .invalidNumber(key: "MTU", value: "12-34-56"))
        }
    }

    func testMissingInterface() {
        XCTAssertThrowsError(try AwgConfigParser.parse("""
        [Peer]
        PublicKey = abc
        Endpoint = 1.2.3.4:51820
        AllowedIPs = 0.0.0.0/0
        """)) { error in
            XCTAssertEqual(error as? AwgConfigError, .missingSection("Interface"))
        }
    }

    func testMissingPeer() {
        XCTAssertThrowsError(try AwgConfigParser.parse("""
        [Interface]
        Address = 10.0.0.1/32
        PrivateKey = abc
        """)) { error in
            XCTAssertEqual(error as? AwgConfigError, .missingSection("Peer"))
        }
    }

    func testEndpointParsing() throws {
        XCTAssertEqual(try AwgConfigParser.parseEndpoint("1.2.3.4:51820").0, "1.2.3.4")
        XCTAssertEqual(try AwgConfigParser.parseEndpoint("1.2.3.4:51820").1, 51820)
        XCTAssertEqual(try AwgConfigParser.parseEndpoint("vpn.example.com:443").0, "vpn.example.com")
        XCTAssertEqual(try AwgConfigParser.parseEndpoint("[::1]:51820").0, "::1")
        XCTAssertEqual(try AwgConfigParser.parseEndpoint("[2001:db8::1]:443").1, 443)
        XCTAssertThrowsError(try AwgConfigParser.parseEndpoint("noport"))
        XCTAssertThrowsError(try AwgConfigParser.parseEndpoint(":51820"))
    }

    func testCRLFIsHandled() throws {
        let raw = "[Interface]\r\nAddress = 10.0.0.1/32\r\nPrivateKey = abc\r\n\r\n"
            + "[Peer]\r\nPublicKey = def\r\nEndpoint = 1.2.3.4:51820\r\nAllowedIPs = 0.0.0.0/0\r\n"
        let cfg = try AwgConfigParser.parse(raw).config
        XCTAssertEqual(cfg.interface.privateKey, "abc", "\\r не должен попадать в значение")
        XCTAssertEqual(cfg.peers[0].endpointPort, 51820)
    }

    func testCRLFMalformedLineNumberIsCorrect() {
        XCTAssertThrowsError(
            try AwgConfigParser.parse("[Interface]\r\nAddress = 10.0.0.1/32\r\ngarbage-without-equals\r\n")
        ) { error in
            // Строка 3 — раньше CRLF удваивал индекс и получалось 5.
            XCTAssertEqual(error as? AwgConfigError,
                           .malformedLine(line: "garbage-without-equals", lineNumber: 3))
        }
    }
}
