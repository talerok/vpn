import XCTest
import AwgDomain
@testable import AwgPresentation

/// Проверки зеркала состояния.
///
/// Тестов здесь стало меньше, и это результат перестройки, а не потеря покрытия:
/// намерение пользователя, отмена идущей операции, поколения и отложенное
/// переподключение после сна больше не живут в приложении. Их проверяет цикл сверки
/// в движке — там, где они теперь и находятся.
@MainActor
final class TunnelStoreTests: XCTestCase {

    private var session: FakeEngineSession!
    private var secrets: FakeSecrets!
    private var rules: FakeRulesRepository!
    private var validator: FakeRulesValidator!
    private var store: TunnelStore!
    private let profileID = UUID()

    override func setUp() {
        super.setUp()
        session = FakeEngineSession()
        secrets = FakeSecrets()
        rules = FakeRulesRepository()
        validator = FakeRulesValidator()
        store = TunnelStore(
            session: session,
            buildSpec: BuildTunnelSpec(materialize: MaterializeProfile(secrets: secrets),
                                       rules: rules,
                                       validator: validator),
            activeProfile: { [profileID] in
                Profile(id: profileID, name: "office", createdAt: Date(),
                        config: AwgConfig(interface: .init(address: ["10.0.0.1/32"],
                                                           privateKey: Profile.secretPlaceholder),
                                          peers: [.init(publicKey: "pub", endpointHost: "1.2.3.4",
                                                        endpointPort: 51820,
                                                        allowedIPs: ["0.0.0.0/0"])]))
            })
    }

    private func profile() -> Profile {
        Profile(id: profileID, name: "office", createdAt: Date(),
                config: AwgConfig(interface: .init(address: ["10.0.0.1/32"],
                                                   privateKey: Profile.secretPlaceholder),
                                  peers: [.init(publicKey: "pub", endpointHost: "1.2.3.4",
                                                endpointPort: 51820, allowedIPs: ["0.0.0.0/0"])]))
    }

    // MARK: - Команды

    func testConnectSendsDesiredStateWithRealSecrets() async {
        secrets.privateKeys[profileID] = "REAL-PRIVATE"
        await store.connect(profile: profile())

        guard case .up(let spec) = session.lastDesired else {
            return XCTFail("ожидалось желаемое состояние «поднят»")
        }
        XCTAssertEqual(spec.profileID, profileID)
        XCTAssertEqual(spec.profileName, "office")
        // Секрет подставляется здесь и только здесь: движок получает спеку целиком.
        XCTAssertEqual(spec.config.interface.privateKey, "REAL-PRIVATE")
        XCTAssertNil(store.lastFailure)
    }

    func testDisconnectSendsDown() async {
        await store.disconnect()
        XCTAssertEqual(session.lastDesired, .down)
    }

    func testConnectWithoutProfileIsRefusedLocally() async {
        await store.connect(profile: nil)
        XCTAssertEqual(store.lastFailure, .noActiveProfile)
        XCTAssertNil(session.lastDesired, "движок дёргать незачем")
    }

    func testMissingSecretIsReportedWithoutTouchingTheEngine() async {
        await store.connect(profile: profile())
        XCTAssertEqual(store.lastFailure,
                       .cannotBuildSpec(.privateKeyMissing(profileName: "office")))
        XCTAssertNil(session.lastDesired)
    }

    func testBrokenRulesStopTheConnection() async {
        // Раньше битые правила глотались, и пользователь подключался без них,
        // ничего об этом не зная.
        secrets.privateKeys[profileID] = "REAL-PRIVATE"
        validator.result = .rejected(.unknownRuleSet(tag: "geoip-ru"))
        await store.connect(profile: profile())

        XCTAssertEqual(store.lastFailure, .cannotBuildSpec(.rulesRejected(.unknownRuleSet(tag: "geoip-ru"))))
        XCTAssertNil(session.lastDesired)
    }

    func testEngineRejectionIsSurfaced() async {
        secrets.privateKeys[profileID] = "REAL-PRIVATE"
        session.failure = .rejected(.backendMissing(path: "/usr/local/bin/amnezia-box"))
        await store.connect(profile: profile())

        XCTAssertEqual(store.lastFailure,
                       .engine(.rejected(.backendMissing(path: "/usr/local/bin/amnezia-box"))))
    }

    // MARK: - Наблюдение

    func testSnapshotsFromTheEngineDriveTheState() async throws {
        session.emit(Snapshot.make(phase: .up(pid: 7, since: Date()),
                                   desired: .up(profileID: profileID, profileName: "office")))
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(store.phase.isUp)
        XCTAssertTrue(store.desired.isUp)
    }

    func testDesiredSurvivesAFailedPhase() async throws {
        // Пока движок переподключается, туннель не поднят — но заказан, и кнопка
        // должна предлагать «отключить», а не «подключить».
        session.emit(Snapshot.make(
            phase: .failed(.backendExited(status: 1, lastLog: nil), willRetryAt: Date()),
            desired: .up(profileID: profileID, profileName: "office")))
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(store.phase.isUp)
        XCTAssertTrue(store.desired.isUp)
    }

    func testRefreshKeepsTheKnownStateWhenTheEngineStumbles() async throws {
        // Раньше `try?` превращал любую осечку в nil, и работающий туннель
        // показывался как «не подключено». Следом ломалось переприменение
        // подхваченного туннеля: оно смотрит на желаемое, которое уже обнулилось.
        session.emit(Snapshot.make(phase: .up(pid: 7, since: Date()),
                                   desired: .up(profileID: profileID, profileName: "office")))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(store.phase.isUp)

        session.failure = .unreachable(detail: "движок перезапускается")
        await store.refresh()

        XCTAssertTrue(store.phase.isUp, "известное состояние стирать нельзя")
        XCTAssertTrue(store.desired.isUp)
    }

    func testAdoptedTunnelIsReassertedAsSoonAsItIsSeen() async throws {
        // Раньше попытка была одна — при появлении окна. Если движок перезапускался
        // позже, состояние оставалось неопределённым до следующего запуска
        // приложения, а неопределённое не переживает сна: спеки для него нет.
        secrets.privateKeys[profileID] = "REAL-PRIVATE"
        session.emit(Snapshot.make(phase: .up(pid: 7, since: Date()), desired: .adopted))
        try await Task.sleep(for: .milliseconds(200))

        guard case .up(let spec)? = session.lastDesired else {
            return XCTFail("подхваченный туннель должен быть переприменён, а не оставлен")
        }
        XCTAssertEqual(spec.profileID, profileID)
    }

    func testLostConnectionMakesTheStateUnknownRatherThanDown() async throws {
        // Снимок, переживший исчезновение движка, давал экран с «Connected (pid N)»
        // и «движок не отвечает» одновременно — и так до перезапуска приложения.
        session.emit(Snapshot.make(phase: .up(pid: 7, since: Date()),
                                   desired: .up(profileID: profileID, profileName: "office")))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.link, .connected)

        session.emitConnectionLoss()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(store.link, .unavailable)
        XCTAssertNil(store.snapshot, "состояние туннеля неизвестно, а не «снят»")
        XCTAssertFalse(store.isEngineAvailable)
    }

    func testTheConnectionMomentComesFromTheEngine() async throws {
        // Аптайм считается от момента, который сообщил движок, а не от того, когда
        // приложение впервые увидело туннель: иначе перезапуск приложения при
        // работающем туннеле показывал «Uptime 0:00».
        let since = Date(timeIntervalSince1970: 1000)
        session.emit(Snapshot.make(phase: .up(pid: 1, since: since),
                                   desired: .up(profileID: profileID, profileName: "office")))
        try await Task.sleep(for: .milliseconds(100))

        var moments = store.connectionUpdates().makeAsyncIterator()
        let current = await moments.next()
        XCTAssertEqual(current ?? nil, since)

        session.emit(Snapshot.make(phase: .down, desired: .down))
        let afterDown = await moments.next()
        XCTAssertNil(afterDown ?? nil, "туннеля нет — считать нечего")
    }
}
