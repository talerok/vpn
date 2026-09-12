import XCTest
@testable import AwgDomain

final class DNSPolicyTests: XCTestCase {

    func testRemoteSkipsCGNAT() {
        // 100.64.0.0/10 — внутренний резолвер VPN-сервера: часто тормозит на части
        // доменов, и до подъёма туннеля недостижим вовсе.
        XCTAssertEqual(DNSPolicy.remote(from: ["100.64.0.1", "8.8.4.4"]), "8.8.4.4")
        XCTAssertEqual(DNSPolicy.remote(from: ["1.1.1.1", "100.64.0.1"]), "1.1.1.1")
    }

    func testRemoteFallsBackWhenNothingUsable() {
        XCTAssertEqual(DNSPolicy.remote(from: []), "1.1.1.1")
        XCTAssertEqual(DNSPolicy.remote(from: ["100.100.0.1"]), "1.1.1.1")
    }

    func testPrivateRangesAreUsable() {
        // RFC1918 через туннель рабочий — отсекать его нет причин.
        XCTAssertEqual(DNSPolicy.remote(from: ["192.168.1.1"]), "192.168.1.1")
    }

    func testSystemOverridePutsReachableResolversFirst() {
        // Недостижимый до подъёма туннеля адрес первым в списке означал таймаут
        // на каждом резолве во время старта.
        XCTAssertEqual(DNSPolicy.systemOverride(profileDNS: ["100.64.0.1", "9.9.9.9"]),
                       ["9.9.9.9", "1.1.1.1", "8.8.8.8", "100.64.0.1"])
    }

    func testSystemOverrideDeduplicatesAndTrims() {
        XCTAssertEqual(DNSPolicy.systemOverride(profileDNS: [" 1.1.1.1 ", "1.1.1.1", ""]),
                       ["1.1.1.1", "8.8.8.8"])
    }

    func testIPv6ResolversAreKeptButLast() {
        // Их не отбрасываем: на IPv6-only сети это единственный рабочий вариант.
        XCTAssertEqual(DNSPolicy.systemOverride(profileDNS: ["2606:4700:4700::1111"]),
                       ["1.1.1.1", "8.8.8.8", "2606:4700:4700::1111"])
    }
}
