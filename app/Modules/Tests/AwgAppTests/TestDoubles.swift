import Foundation
import AwgDomain
@testable import AwgPresentation

// Подделки портов, общие для проверок слоя представления. В одном месте, потому что
// два набора одинаковых заглушек неизбежно разъезжаются.

enum Snapshot {
    static func make(phase: TunnelPhase,
                     desired: DesiredSummary,
                     ) -> EngineSnapshot {
        EngineSnapshot(epoch: UUID(), generation: 1, desired: desired, phase: phase,
                       engine: EngineInfo(pid: 1, startedAt: Date(),
                                          protocolVersion: 4, backendVersion: nil))
    }
}

final class FakeEngineSession: EngineSession, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<EngineSnapshot?>.Continuation] = [:]

    var lastDesired: DesiredTunnelState?
    var failure: EngineError?

    var isReachable = true

    func snapshot() async throws(EngineError) -> EngineSnapshot {
        if let failure { throw failure }
        return Snapshot.make(phase: .down, desired: .down)
    }

    @discardableResult
    func setDesired(_ desired: DesiredTunnelState) async throws(EngineError) -> EngineSnapshot {
        if let failure { throw failure }
        lastDesired = desired
        return Snapshot.make(phase: .activating(attempt: 1),
                             desired: desired.isUp
                                ? .up(profileID: UUID(), profileName: "office")
                                : .down)
    }

    /// Что ответить на `claim`. По умолчанию — «не совпало»: именно этот случай
    /// опаснее, и подделка не должна делать его незаметным.
    var claimResult: Result<EngineSnapshot, EngineError> = .failure(.rejected(.doesNotMatchRunningTunnel))
    private(set) var claimed: [TunnelSpec] = []

    @discardableResult
    func claim(_ spec: TunnelSpec) async throws(EngineError) -> EngineSnapshot {
        claimed.append(spec)
        switch claimResult {
        case .success(let snapshot): return snapshot
        case .failure(let error):    throw error
        }
    }

    func logLines() -> AsyncStream<[String]> { AsyncStream { $0.finish() } }

    func snapshots() -> AsyncStream<EngineSnapshot?> {
        AsyncStream { continuation in
            let id = UUID()
            lock.withLock { continuations[id] = continuation }
            continuation.onTermination = { _ in
                self.lock.withLock { _ = self.continuations.removeValue(forKey: id) }
            }
        }
    }

    func emit(_ snapshot: EngineSnapshot?) {
        let targets = lock.withLock { Array(continuations.values) }
        targets.forEach { $0.yield(snapshot) }
    }

    /// Связь потеряна: состояние туннеля неизвестно.
    func emitConnectionLoss() { emit(nil) }
}

final class FakeSecrets: SecretStore, @unchecked Sendable {
    var privateKeys: [UUID: String] = [:]
    func privateKey(profileID: UUID) throws -> String? { privateKeys[profileID] }
    func setPrivateKey(_ value: String, profileID: UUID) throws { privateKeys[profileID] = value }
    func presharedKey(profileID: UUID, peerIndex: Int) throws -> String? { nil }
    func setPresharedKey(_ value: String, profileID: UUID, peerIndex: Int) throws {}
    func deleteAll(profileID: UUID, peerCount: Int) {}
}

final class FakeRulesRepository: RulesRepository, @unchecked Sendable {
    var rules: RoutingRules = .empty
    var migrationNotes: [String] = []
    func load() -> RulesLoad { RulesLoad(rules: rules, migrationNotes: migrationNotes) }
    func save(_ rules: RoutingRules) throws { self.rules = rules }
}

final class FakeRulesValidator: RulesValidating, @unchecked Sendable {
    var result: RulesValidation = .ok
    func validate(_ rules: RoutingRules) -> RulesValidation { result }
}

final class FakeEngineLifecycle: EngineLifecycle, @unchecked Sendable {
    enum Call: Equatable, Sendable { case install, uninstall, restart }

    private let lock = NSLock()
    private var recorded: [Call] = []

    var installed = false
    var upgradeAvailable = false
    var failure: EngineInstallError?

    var calls: [Call] { lock.withLock { recorded } }

    var isInstalled: Bool { lock.withLock { installed } }

    func needsUpgrade() async -> Bool { lock.withLock { upgradeAvailable } }

    func install() async throws(EngineInstallError) {
        lock.withLock { recorded.append(.install) }
        if let failure { throw failure }
        lock.withLock { installed = true; upgradeAvailable = false }
    }

    func uninstall() async throws(EngineInstallError) {
        lock.withLock { recorded.append(.uninstall) }
        if let failure { throw failure }
        lock.withLock { installed = false }
    }

    func restart() async throws(EngineInstallError) {
        lock.withLock { recorded.append(.restart) }
        if let failure { throw failure }
    }
}

final class FakePreferences: Preferences, @unchecked Sendable {
    private let lock = NSLock()
    private var profile: UUID?
    private var declined = false

    func activeProfileID() -> UUID? { lock.withLock { profile } }
    func setActiveProfileID(_ id: UUID?) { lock.withLock { profile = id } }
    func engineInstallDeclined() -> Bool { lock.withLock { declined } }
    func setEngineInstallDeclined(_ value: Bool) { lock.withLock { declined = value } }
}
