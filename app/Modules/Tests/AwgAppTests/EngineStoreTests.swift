import XCTest
import AwgDomain
@testable import AwgPresentation

@MainActor
final class EngineStoreTests: XCTestCase {

    private var session: FakeEngineSession!
    private var lifecycle: FakeEngineLifecycle!
    private var preferences: FakePreferences!
    private var store: EngineStore!

    override func setUp() {
        super.setUp()
        session = FakeEngineSession()
        lifecycle = FakeEngineLifecycle()
        preferences = FakePreferences()
        store = EngineStore(session: session, lifecycle: lifecycle, preferences: preferences)
    }

    // MARK: - Удаление

    func testRemovingTheEngineStopsTheTunnelFirst() async {
        // Удаление, оставившее root-процесс с подменённым системным DNS и без единого
        // способа его снять, — худшее из возможных состояний.
        lifecycle.installed = true
        await store.uninstall()

        XCTAssertEqual(session.lastDesired, .down)
        XCTAssertEqual(lifecycle.calls, [.uninstall])
    }

    func testRestartKeepsTheTunnelAlone() async {
        // Перезапуск демона туннель переживает: движок подхватит его обратно.
        lifecycle.installed = true
        await store.restart()

        XCTAssertNil(session.lastDesired)
        XCTAssertEqual(lifecycle.calls, [.restart])
    }

    // MARK: - Установка при запуске

    func testFirstLaunchInstallsTheEngine() async {
        await store.installIfNeededOnLaunch()
        XCTAssertEqual(lifecycle.calls, [.install])
    }

    func testCancelledInstallIsRememberedAndNotOfferedAgain() async {
        lifecycle.failure = .cancelledByUser
        await store.installIfNeededOnLaunch()
        XCTAssertTrue(preferences.engineInstallDeclined())

        // Новый запуск: предлагать снова — значит требовать пароль на каждом старте.
        let second = EngineStore(session: session, lifecycle: lifecycle, preferences: preferences)
        await second.installIfNeededOnLaunch()
        XCTAssertEqual(lifecycle.calls, [.install], "второй попытки быть не должно")
    }

    func testOtherInstallFailuresDoNotCountAsRefusal() async {
        // Отказ пользователя и сломанная установка лечатся по-разному.
        lifecycle.failure = .engineDidNotStart
        await store.installIfNeededOnLaunch()

        XCTAssertFalse(preferences.engineInstallDeclined())
        XCTAssertEqual(store.lastError, .engineDidNotStart)
    }

    func testOutdatedEngineIsUpgraded() async {
        lifecycle.installed = true
        lifecycle.upgradeAvailable = true
        await store.installIfNeededOnLaunch()
        XCTAssertEqual(lifecycle.calls, [.install])
    }

    func testLaunchCheckRunsOnlyOnce() async {
        // Окно появляется много раз за сеанс — Spaces, повторное открытие, — а промпт
        // пароля должен быть ровно один.
        lifecycle.installed = true
        lifecycle.upgradeAvailable = true
        await store.installIfNeededOnLaunch()
        await store.installIfNeededOnLaunch()
        XCTAssertEqual(lifecycle.calls, [.install])
    }

    // MARK: - Состояние

    func testHealthDistinguishesOutdatedFromHealthy() async {
        lifecycle.installed = true
        await store.refresh()
        XCTAssertTrue(store.health.isHealthy)

        lifecycle.upgradeAvailable = true
        await store.refresh()
        guard case .outdated = store.health else {
            return XCTFail("устаревший демон должен отличаться от здорового")
        }
    }

    func testVersionMismatchIsNotReportedAsSilence() async {
        // «Движок не отвечает» и «движок другой версии» лечатся по-разному:
        // первое — перезапуском, второе — переустановкой.
        lifecycle.installed = true
        session.failure = .rejected(.protocolMismatch(engine: 9, client: 4))
        await store.refresh()

        guard case .incompatible(let engineVersion, let appVersion) = store.health else {
            return XCTFail("ожидалось несовпадение версий, получено \(store.health)")
        }
        XCTAssertEqual(engineVersion, 9)
        XCTAssertEqual(appVersion, 4)
    }
}
