import Foundation
@testable import AwgDomain

// Подделки портов. Ровно ради этого домен и отделён: сценарии проверяются
// без macOS, без root, без движка и без реального backend'а.
//
// `@unchecked Sendable` здесь честен: обращение к ним однопоточное, внутри одного
// теста, и синхронизировать нечего.

final class FakeSecrets: SecretStore, @unchecked Sendable {
    var privateKeys: [UUID: String] = [:]
    var psks: [String: String] = [:]
    var failOnRead: Error?

    func privateKey(profileID: UUID) throws -> String? {
        if let failOnRead { throw failOnRead }
        return privateKeys[profileID]
    }
    func setPrivateKey(_ value: String, profileID: UUID) throws { privateKeys[profileID] = value }
    func presharedKey(profileID: UUID, peerIndex: Int) throws -> String? {
        if let failOnRead { throw failOnRead }
        return psks["\(profileID)-\(peerIndex)"]
    }
    func setPresharedKey(_ value: String, profileID: UUID, peerIndex: Int) throws {
        psks["\(profileID)-\(peerIndex)"] = value
    }
    func deleteAll(profileID: UUID, peerCount: Int) {
        privateKeys[profileID] = nil
        for i in 0..<max(peerCount, 0) { psks["\(profileID)-\(i)"] = nil }
    }
}

final class FakeRules: RulesRepository, @unchecked Sendable {
    var rules: RoutingRules = .empty
    var migrationNotes: [String] = []
    func load() -> RulesLoad { RulesLoad(rules: rules, migrationNotes: migrationNotes) }
    func save(_ rules: RoutingRules) throws { self.rules = rules }
}

final class FakeRulesValidator: RulesValidating, @unchecked Sendable {
    var result: RulesValidation = .ok
    func validate(_ rules: RoutingRules) -> RulesValidation { result }
}

final class FakeParser: ConfigParsing, @unchecked Sendable {
    var result = ParsedConfig(config: Sample.config(), warnings: [])
    var error: Error?
    func parse(_ text: String) throws -> ParsedConfig {
        if let error { throw error }
        return result
    }
}

final class FakeProfileRepo: ProfileRepository, @unchecked Sendable {
    var stored: [UUID: Profile] = [:]
    var unreadable: [UnreadableProfile] = []
    var saveError: Error?

    func load() throws -> ProfileLoad {
        ProfileLoad(profiles: stored.values.sorted { $0.createdAt < $1.createdAt },
                    unreadable: unreadable)
    }
    func save(_ profile: Profile) throws {
        if let saveError { throw saveError }
        stored[profile.id] = profile
    }
    func delete(id: UUID) throws { stored[id] = nil }
}

enum Sample {
    static func config(dns: [String] = [], withPSK: Bool = false) -> AwgConfig {
        AwgConfig(
            interface: .init(address: ["10.0.0.1/32"],
                             privateKey: Profile.secretPlaceholder,
                             dns: dns),
            peers: [.init(publicKey: "pub",
                          presharedKey: withPSK ? Profile.secretPlaceholder : nil,
                          endpointHost: "1.2.3.4", endpointPort: 51820,
                          allowedIPs: ["0.0.0.0/0"])]
        )
    }

    static func profile(_ id: UUID = UUID(), dns: [String] = [], withPSK: Bool = false) -> Profile {
        Profile(id: id, name: "test", createdAt: Date(), config: config(dns: dns, withPSK: withPSK))
    }
}
