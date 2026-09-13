import Foundation
import AwgDomain
@testable import AwgEngineCore

// Подделки портов движка. Ровно ради них порты и заведены: цикл сверки, машина
// системного DNS и порядок отката проверяются без root, без сети и без backend'а.

// MARK: - Общая лента

/// Порядок вызовов между РАЗНЫМИ подделками.
///
/// Пока каждая подделка вела свой список, проверить «DNS раньше запуска» или
/// «разборка в обратном порядке» было нечем: два теста носили такие имена и
/// сравнивали элементы внутри одного списка. Перестановка `dns.apply` за
/// `backend.start` их не роняла.
final class Timeline: @unchecked Sendable {

    enum Event: Equatable, Sendable {
        case backendAdopt
        case backendCheck
        case backendStart
        case backendStop
        case dnsApply([String])
        case dnsRestore
        case dnsCleanup(Bool)
        case vaultStore
        case vaultDiscard
    }

    private let lock = NSLock()
    private var events: [Event] = []

    func record(_ event: Event) {
        lock.withLock { events.append(event) }
    }

    var all: [Event] { lock.withLock { events } }

    /// Очистить ленту перед проверяемой операцией: иначе `precedes` находит
    /// первое вхождение события, случившееся в другой операции, и проверка
    /// порядка проходит по совпадению. Например, `backend.stop` вызывается и
    /// в начале активации, и при разборке.
    func reset() { lock.withLock { events.removeAll() } }

    func count(_ event: Event) -> Int { all.filter { $0 == event }.count }

    /// Сколько раз применялся DNS-override, безразлично к адресам.
    var dnsApplies: Int {
        all.filter { if case .dnsApply = $0 { return true } else { return false } }.count
    }

    /// Случилось ли `first` раньше `second`. nil, если хотя бы одного не было.
    func precedes(_ first: Event, _ second: Event) -> Bool? {
        let events = all
        guard let a = events.firstIndex(of: first), let b = events.firstIndex(of: second) else {
            return nil
        }
        return a < b
    }
}

// MARK: - Backend

actor FakeBackend: BackendRunning {

    private let timeline: Timeline

    private(set) var state: BackendState = .notStarted
    var checkResult: String?
    var startResult: Result<Int32, EngineFault> = .success(4242)
    /// Останется ли процесс живым после успешного запуска. false моделирует
    /// backend, который поднялся и сразу умер.
    var staysAlive = true
    var reportedVersion: String? = "amnezia-box 1.14.0"
    var fatalLine: String?
    /// Задержать проверку конфига, пока тест не разрешит продолжить. Так внутрь
    /// активации вклинивается команда или сон — без угадывания пауз.
    private var checkGate: CheckedContinuation<Void, Never>?
    private var gateWaiter: CheckedContinuation<Void, Never>?
    private var gateReached = false
    var holdsCheck = false

    init(timeline: Timeline) {
        self.timeline = timeline
    }

    func adoptExisting() async { timeline.record(.backendAdopt) }

    func poll() async -> BackendState { state }

    func check(configPath: String) async -> String? {
        timeline.record(.backendCheck)
        if holdsCheck {
            gateReached = true
            gateWaiter?.resume()
            gateWaiter = nil
            await withCheckedContinuation { checkGate = $0 }
        }
        return checkResult
    }

    /// Дождаться, пока активация дойдёт до проверки конфига и встанет.
    func waitUntilCheckIsHeld() async {
        guard !gateReached else { return }
        await withCheckedContinuation { gateWaiter = $0 }
    }

    /// Отпустить активацию дальше.
    func releaseCheck() {
        checkGate?.resume()
        checkGate = nil
    }

    func set(holdsCheck: Bool) { self.holdsCheck = holdsCheck }

    func start(configPath: String) async throws(EngineFault) -> Int32 {
        timeline.record(.backendStart)
        switch startResult {
        case .success(let pid):
            state = staysAlive ? .running(pid: pid) : .exited(status: 1)
            return pid
        case .failure(let fault):
            throw fault
        }
    }

    func stop() async {
        timeline.record(.backendStop)
        state = .notStarted
    }

    func version() async -> String? { reportedVersion }

    func lastFatalLine() async -> String? { fatalLine }

    // ── управление из теста ──

    func set(state: BackendState) { self.state = state }
    func set(checkResult: String?) { self.checkResult = checkResult }
    func set(startResult: Result<Int32, EngineFault>) { self.startResult = startResult }
    func set(staysAlive: Bool) { self.staysAlive = staysAlive }
    func set(fatalLine: String?) { self.fatalLine = fatalLine }
    /// Умереть самостоятельно — как это делает упавший backend.
    func die(status: Int32 = 2) { state = .exited(status: status) }
}

// MARK: - DNS

actor FakeDNS: SystemDNSControlling {

    private let timeline: Timeline
    var applyFailure: EngineFault?

    init(timeline: Timeline) {
        self.timeline = timeline
    }

    func apply(servers: [String]) async throws(EngineFault) {
        timeline.record(.dnsApply(servers))
        if let applyFailure { throw applyFailure }
    }

    func restore() async { timeline.record(.dnsRestore) }

    func cleanupOrphan(backendIsAlive: Bool) async { timeline.record(.dnsCleanup(backendIsAlive)) }

    func set(applyFailure: EngineFault?) { self.applyFailure = applyFailure }

    /// Сменился ли primary-сервис. Ставится тестом.
    var primaryChanged = false
    func set(primaryChanged: Bool) { self.primaryChanged = primaryChanged }
    func primaryServiceChanged() async -> Bool { primaryChanged }
}

// MARK: - Хранилище конфига

final class FakeVault: ConfigVault, @unchecked Sendable {

    private let timeline: Timeline
    private let lock = NSLock()
    private var _stored: Data?
    var failure: EngineFault?

    let path = "/tmp/awgroute-test/active-config.json"

    init(timeline: Timeline) {
        self.timeline = timeline
    }

    func store(_ config: Data) throws(EngineFault) -> String {
        if let failure { throw failure }
        timeline.record(.vaultStore)
        lock.withLock { _stored = config }
        return path
    }

    func stored() -> Data? { lock.withLock { _stored } }

    func discard() {
        timeline.record(.vaultDiscard)
        lock.withLock { _stored = nil }
    }

    /// Положить конфиг так, будто он пережил перезапуск демона.
    func seed(_ config: Data) { lock.withLock { _stored = config } }

}

// MARK: - Прочее


/// Записывает снимки и умеет дождаться нужного.
///
/// Ждём именно события, а не угадываем паузу: под нагрузкой угаданный `sleep`
/// даёт ложные падения, и результат теста перестаёт что-либо значить.
final class RecordingSink: SnapshotSink, @unchecked Sendable {

    private struct Waiter {
        let id: UUID
        let matches: (EngineSnapshot) -> Bool
        let resume: (EngineSnapshot?) -> Void
    }

    private let lock = NSLock()
    private var received: [EngineSnapshot] = []
    private var waiters: [Waiter] = []

    func publish(log lines: [String]) {}

    func publish(_ snapshot: EngineSnapshot) {
        let matched: [Waiter] = lock.withLock {
            received.append(snapshot)
            let hit = waiters.filter { $0.matches(snapshot) }
            let ids = Set(hit.map(\.id))
            waiters.removeAll { ids.contains($0.id) }
            return hit
        }
        matched.forEach { $0.resume(snapshot) }
    }

    var snapshots: [EngineSnapshot] { lock.withLock { received } }

    /// Метка в истории. Берётся ПЕРЕД действием, ожидание идёт от неё.
    func mark() -> Int { lock.withLock { received.count } }

    struct Timeout: Error {}

    /// Дождаться снимка среди пришедших ПОСЛЕ метки.
    ///
    /// Метка обязательна и значения по умолчанию не имеет. Раньше ожидание искало
    /// совпадение по всей истории, поэтому «дождаться, что состояние снова стало X»
    /// не ждало ничего: выпотрошенный `resume()` не ронял ни одной проверки сна.
    ///
    /// Сторож снимает ожидание из списка и будит его пустым результатом. Прошлая
    /// версия полагалась на группу задач: при срабатывании таймаута продолжение
    /// оставалось висеть, группа ждала его вечно, и тест не падал, а зависал. Это
    /// не проявлялось ровно потому, что из-за поиска по истории таймаут был
    /// недостижим — один дефект в хелпере скрывал второй.
    func wait(from mark: Int,
              timeout: Duration = .seconds(2),
              for matches: @escaping @Sendable (EngineSnapshot) -> Bool) async throws -> EngineSnapshot {
        let id = UUID()
        let result: EngineSnapshot? = await withCheckedContinuation { continuation in
            let existing: EngineSnapshot? = lock.withLock {
                if let found = received.dropFirst(mark).last(where: matches) { return found }
                waiters.append(Waiter(id: id, matches: matches,
                                      resume: { continuation.resume(returning: $0) }))
                return nil
            }
            if let existing {
                continuation.resume(returning: existing)
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self else { return }
                let expired: Waiter? = self.lock.withLock {
                    guard let index = self.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return self.waiters.remove(at: index)
                }
                expired?.resume(nil)
            }
        }
        guard let result else { throw Timeout() }
        return result
    }
}

// MARK: - Образцы

enum Sample {

    static func config(dns: [String] = ["1.1.1.1"]) -> AwgConfig {
        AwgConfig(
            interface: .init(address: ["10.8.0.2/24"], privateKey: "cHJpdmF0ZQ==", dns: dns),
            peers: [.init(publicKey: "cHVibGlj", endpointHost: "198.51.100.10",
                          endpointPort: 51820, allowedIPs: ["0.0.0.0/0"])]
        )
    }

    static func spec(name: String = "office",
                     id: UUID = UUID(),
                     dns: [String] = ["1.1.1.1"],
                     rules: RoutingRules = .empty) -> TunnelSpec {
        TunnelSpec(profileID: id, profileName: name, config: config(dns: dns), rules: rules)
    }

    /// Конфигурация без единой настоящей паузы: тесты не должны ждать секундами.
    static func configuration() -> EngineConfiguration {
        var config = EngineConfiguration.production(ownerUID: 501, ownerUser: "tester",
                                                    ownerHome: "/tmp/awgroute-test")
        config.watchdogInterval = .milliseconds(10)
        config.terminationGrace = .milliseconds(10)
        config.startupSettle = .zero
        config.backoff = BackoffPolicy(initial: .milliseconds(10), multiplier: 2,
                                       maximum: .milliseconds(50))
        return config
    }
}
