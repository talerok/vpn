import XCTest
import AwgDomain
import AwgConfig
@testable import AwgEngineCore

/// Проверки цикла сверки.
///
/// Он существует потому, что раньше желаемое состояние жило в приложении, а
/// фактическое — в демоне, и между ними был сокет. Каждый тест здесь описывает
/// поведение, которого при таком разделении не было ни у кого.
///
/// Ожидание снимка всегда идёт от метки, взятой ПЕРЕД действием: иначе проверка
/// находит совпадение среди уже случившегося и не проверяет ничего.
final class TunnelReconcilerTests: XCTestCase {

    private var timeline: Timeline!
    private var backend: FakeBackend!
    private var dns: FakeDNS!
    private var vault: FakeVault!
    private var sink: RecordingSink!
    private var reconciler: TunnelReconciler!

    override func setUp() {
        super.setUp()
        timeline = Timeline()
        backend = FakeBackend(timeline: timeline)
        dns = FakeDNS(timeline: timeline)
        vault = FakeVault(timeline: timeline)
        sink = RecordingSink()
        reconciler = makeReconciler(config: Sample.configuration())
    }

    private func makeReconciler(config: EngineConfiguration) -> TunnelReconciler {
        TunnelReconciler(config: config,
                         backend: backend,
                         dns: dns,
                         vault: vault,
                         log: SilentLogger())
    }

    private func attach() async {
        await reconciler.attach(sink: sink)
    }

    /// Поднять туннель и дождаться этого. Возвращает метку после подъёма, чтобы
    /// следующее ожидание не поймало уже случившееся.
    @discardableResult
    private func bringUp(_ spec: TunnelSpec = Sample.spec()) async throws -> Int {
        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(spec))
        _ = try await sink.wait(from: mark) { $0.phase.isUp }
        return sink.mark()
    }

    private var starts: Int { timeline.count(.backendStart) }

    // MARK: - Подъём

    func testDesiredUpBringsTheTunnelUp() async throws {
        await attach()
        let mark = sink.mark()
        let result = await reconciler.setDesired(.up(Sample.spec()))
        guard case .success = result else { return XCTFail("спека должна быть принята") }

        let snapshot = try await sink.wait(from: mark) { $0.phase.isUp }
        XCTAssertEqual(snapshot.desired.profileName, "office")
        XCTAssertEqual(timeline.count(.backendCheck), 1, "конфиг обязан проверяться до запуска")
    }

    func testDNSIsAppliedBeforeTheBackendStarts() async throws {
        // Иначе первые запросы, включая скачивание rule-set'ов самим backend'ом,
        // уходят в резолвер провайдера.
        //
        // Порядок сверяется по ОБЩЕЙ ленте вызовов. Пока каждая подделка вела свой
        // список, перестановка `dns.apply` за `backend.start` этот тест не роняла.
        await attach()
        try await bringUp(Sample.spec(dns: ["9.9.9.9"]))

        let expected = Timeline.Event.dnsApply(["9.9.9.9", "1.1.1.1", "8.8.8.8"])
        XCTAssertEqual(timeline.precedes(expected, .backendStart), true,
                       "лента: \(timeline.all)")
    }

    func testConfigIsCheckedBeforeItIsStarted() async throws {
        await attach()
        try await bringUp()
        XCTAssertEqual(timeline.precedes(.backendCheck, .backendStart), true)
        XCTAssertEqual(timeline.precedes(.vaultStore, .backendCheck), true)
    }

    func testTunnelStillComesUpWhenDNSOverrideFails() async throws {
        // Туннель работоспособен и без подмены резолвера — падать незачем.
        await dns.set(applyFailure: .dnsOverrideFailed(detail: "scutil refused"))
        await attach()
        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec()))

        let snapshot = try await sink.wait(from: mark) { $0.phase.isUp }
        XCTAssertTrue(snapshot.phase.isUp)
    }

    // MARK: - Отказы

    func testRejectedSpecIsRefusedSynchronouslyAndChangesNothing() async {
        await attach()
        let bad = TunnelSpec(profileID: UUID(), profileName: "bad",
                             config: Sample.config(),
                             rules: RoutingRules(
                                rules: [.init(matchers: [.ruleSet(["geoip-ru"])], decision: .direct)]))
        let result = await reconciler.setDesired(.up(bad))

        guard case .failure(let fault) = result else {
            return XCTFail("нарушение контракта клиентом должно отвергаться сразу")
        }
        XCTAssertEqual(fault, .specRejected(.unknownRuleSet(tag: "geoip-ru")))
        // Состояние не тронуто: отказ на приёме не должен ронять работающий туннель.
        let snapshot = await reconciler.snapshot()
        XCTAssertEqual(snapshot.desired, .down)
        XCTAssertEqual(snapshot.generation, 0)
    }

    func testConfigRejectedByBackendIsNotRetriedAtAll() async throws {
        // Схема конфига сама не починится. «Не повторяем» должно означать именно
        // это: раньше сторож каждые три секунды заново порождал проверку конфига,
        // хотя UI сообщал, что попыток больше не будет.
        await backend.set(checkResult: "FATAL decode config: unknown field \"geoip\"")
        await attach()
        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec()))

        let snapshot = try await sink.wait(from: mark) { $0.phase.fault != nil }
        XCTAssertEqual(snapshot.phase.fault,
                       .backendRejectedConfig(detail: "FATAL decode config: unknown field \"geoip\""))
        guard case .failed(_, let retryAt) = snapshot.phase else { return XCTFail() }
        XCTAssertNil(retryAt, "неисправимый отказ не должен обещать повтор")

        let checksAfterFailure = timeline.count(.backendCheck)
        await reconciler.tick()
        await reconciler.tick()
        await reconciler.tick()
        XCTAssertEqual(timeline.count(.backendCheck), checksAfterFailure,
                       "обещали не повторять — значит не повторяем")

        // Ни подменённого DNS, ни конфига с приватным ключом не остаётся.
        XCTAssertTrue(timeline.all.contains(.dnsRestore))
        XCTAssertNil(vault.stored())
    }

    func testANewOrderAfterAFatalFailureIsObeyed() async throws {
        // «Повторов не будет» относилось к фазе, а не к заказу, — и молчаливо
        // распространялось на все последующие. Пользователь правил конфиг,
        // нажимал «Подключить», и демон не делал ничего: ни попытки, ни отказа.
        // Выйти можно было только перезапуском демона.
        await backend.set(checkResult: "FATAL decode config: unknown field \"geoip\"")
        await attach()
        var mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec()))
        _ = try await sink.wait(from: mark) { $0.phase.fault != nil }

        // Пользователь исправил конфиг и заказал заново.
        await backend.set(checkResult: nil)
        mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec(name: "fixed")))

        let snapshot = try await sink.wait(from: mark) { $0.phase.isUp }
        XCTAssertEqual(snapshot.desired.profileName, "fixed")
    }

    func testWakingUpGivesAFailedTunnelOneMoreTry() async throws {
        // Отказ во сне — обычно следствие сна: сети не было. Просыпаясь, демон
        // обязан попробовать снова, не дожидаясь паузы, назначенной до сна.
        await backend.set(startResult: .failure(.backendSpawnFailed(code: 12, detail: "no memory")))
        await attach()
        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec()))
        _ = try await sink.wait(from: mark) { $0.phase.fault != nil }

        await reconciler.suspend()
        await backend.set(startResult: .success(4242))
        await reconciler.resume()
        await reconciler.tick()

        _ = try await sink.wait(from: mark) { $0.phase.isUp }
    }

    func testSpawnFailureIsRetriedWithAPromiseInTheSnapshot() async throws {
        await backend.set(startResult: .failure(.backendSpawnFailed(code: 12, detail: "no memory")))
        await attach()
        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec()))

        let snapshot = try await sink.wait(from: mark) { $0.phase.fault != nil }
        guard case .failed(let fault, let retryAt) = snapshot.phase else { return XCTFail() }
        XCTAssertEqual(fault, .backendSpawnFailed(code: 12, detail: "no memory"))
        // Демон не сдаётся, пока желаемое состояние — «поднят», и говорит об этом:
        // раньше попыток было ровно три, после чего туннель лежал до вмешательства.
        XCTAssertNotNil(retryAt)

        _ = try await sink.wait(from: mark) { snapshot in
            if case .activating(let attempt) = snapshot.phase { return attempt >= 2 }
            return false
        }
    }

    func testBackendThatDiesOnItsOwnIsNoticedByTheWatchdog() async throws {
        await attach()
        let mark = try await bringUp()

        await backend.set(fatalLine: "FATAL start service: bind: address already in use")
        await backend.die(status: 2)
        await reconciler.tick()

        let snapshot = try await sink.wait(from: mark) { $0.phase.fault != nil }
        XCTAssertEqual(snapshot.phase.fault,
                       .backendExited(status: 2,
                                      lastLog: "FATAL start service: bind: address already in use"))
    }

    func testTheDNSOverrideMovesWhenThePrimaryServiceChangesUnderALiveTunnel() async throws {
        // Wi-Fi → Ethernet не порождает ни отказа, ни события о потере пути:
        // сверке нечего замечать. А override остаётся на сервисе, который больше не
        // primary, — новый резолвит через провайдера. Утечка DNS без единого
        // признака в интерфейсе.
        await attach()
        _ = try await bringUp()
        let applies = timeline.dnsApplies
        let stops = timeline.count(.backendStop)

        await dns.set(primaryChanged: true)
        await reconciler.tick()

        XCTAssertEqual(timeline.dnsApplies, applies + 1, "override обязан переехать")
        XCTAssertEqual(timeline.count(.backendStop), stops, "туннель при этом трогать незачем")
    }

    // MARK: - Остановка

    func testDesiredDownTearsEverythingDownInReverseOrder() async throws {
        await attach()
        let mark = try await bringUp()

        // Ленту чистим перед самой разборкой: `backend.stop` вызывается ещё и в
        // начале активации, и поиск первого вхождения дал бы верный порядок по
        // совпадению.
        timeline.reset()
        _ = await reconciler.setDesired(.down)
        _ = try await sink.wait(from: mark) { $0.phase == .down && $0.desired == .down }

        // Сначала процесс, затем системные настройки, затем конфиг: иначе на время
        // остаётся туннель без резолвера, а на диске — ключ без туннеля. Раньше
        // проверялось только наличие вызовов, и перевёрнутая разборка не роняла тест.
        XCTAssertEqual(timeline.all, [.backendStop, .dnsRestore, .vaultDiscard])

        XCTAssertNil(vault.stored())
    }

    // MARK: - Смена профиля

    func testChangingProfileWhileUpReappliesTheTunnel() async throws {
        // Раньше команда «поднять» на живом туннеле молча не делала ничего: движок
        // считал идемпотентность по «жив ли процесс», а не по «тот ли конфиг».
        await attach()
        let mark = try await bringUp(Sample.spec(name: "office"))
        let before = starts

        _ = await reconciler.setDesired(.up(Sample.spec(name: "home")))
        let snapshot = try await sink.wait(from: mark) {
            $0.phase.isUp && $0.desired.profileName == "home"
        }
        XCTAssertEqual(snapshot.desired.profileName, "home")
        XCTAssertEqual(starts, before + 1)
    }

    // MARK: - Сон

    func testSleepDropsTheTunnelButKeepsTheIntent() async throws {
        await attach()
        let mark = try await bringUp()

        await reconciler.suspend()
        let asleep = await reconciler.snapshot()
        XCTAssertEqual(asleep.phase, .down)
        XCTAssertTrue(asleep.desired.isUp, "намерение обязано пережить сон")
        let startsWhileAsleep = starts

        await reconciler.resume()
        let awake = try await sink.wait(from: mark) { $0.phase.isUp }
        XCTAssertTrue(awake.phase.isUp)
        XCTAssertEqual(starts, startsWhileAsleep + 1, "после пробуждения туннель поднимается заново")
    }

    func testNothingIsBroughtUpWhileSuspended() async throws {
        await attach()
        await reconciler.suspend()
        _ = await reconciler.setDesired(.up(Sample.spec()))
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(starts, 0, "поднимать туннель в момент засыпания бессмысленно")
    }

    // MARK: - Сеть

    func testRestoredNetworkReappliesEvenWhenTheProcessIsAlive() async throws {
        // Процесс жив, но его сокет смотрит в исчезнувший интерфейс — нужен именно
        // перезапуск, а не ожидание.
        await attach()
        let mark = try await bringUp()
        let before = starts

        await reconciler.networkChanged(satisfied: false)
        await reconciler.networkChanged(satisfied: true)
        _ = try await sink.wait(from: mark) { $0.phase.isUp }
        XCTAssertEqual(starts, before + 1)
    }

    func testPathUpdateWithoutLosingThePathDoesNotRestartAnything() async throws {
        // NWPathMonitor шлёт обновление на любое изменение маршрутизации — в том
        // числе на появление utun, который поднимает сам backend. Реакция
        // «перезапустить» на такое обновление порождает следующее такое же:
        // бесконечный цикл перезапусков вместо переподключения.
        await attach()
        try await bringUp()
        let before = starts

        await reconciler.networkChanged(satisfied: true)
        await reconciler.networkChanged(satisfied: true)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(starts, before, "туннель перезапускать не из-за чего")
    }

    func testWakeIsTreatedAsPathLossSoTheNextUpdateReconnects() async throws {
        // Во сне сеть исчезает, но монитор сообщить об этом не успевает. Если не
        // считать пробуждение потерей пути, первое обновление после него окажется
        // «просто изменением маршрутизации» и переподключения не вызовет.
        await attach()
        let mark = try await bringUp()
        await reconciler.suspend()
        await reconciler.resume()
        _ = try await sink.wait(from: mark) { $0.phase.isUp }
        let afterWake = starts

        let beforeUpdate = sink.mark()
        await reconciler.networkChanged(satisfied: true)
        _ = try await sink.wait(from: beforeUpdate) { $0.phase.isUp }
        XCTAssertEqual(starts, afterWake + 1,
                       "первое сообщение о пригодном пути после сна — это восстановление")
    }

    // MARK: - Подхват

    func testAdoptPicksUpASurvivingBackend() async throws {
        // Демон переживает собственный перезапуск, и туннель вместе с ним.
        await backend.set(state: .running(pid: 777))
        await attach()
        await reconciler.adopt()

        let snapshot = await reconciler.snapshot()
        XCTAssertTrue(snapshot.phase.isUp)
        XCTAssertEqual(snapshot.desired, .adopted, "спеки нет, но туннель заказан не нами")

        // Уборка чужого override'а — медленный хвост подхвата, и он идёт уже при
        // открытом сокете: раньше сокет молчал из-за него до тридцати пяти секунд.
        await reconciler.finishAdopting()
        XCTAssertTrue(timeline.all.contains(.dnsCleanup(true)))
    }

    func testAdoptClearsAnOrphanDNSOverrideAndTheLeftoverConfig() async throws {
        // Подменённый резолвер без живого туннеля не бесполезен, а вреден. И конфиг
        // с распакованным приватным ключом не должен переживать падение демона:
        // `discard()` вызывается при остановке, а её не было.
        await attach()
        await reconciler.adopt()
        await reconciler.finishAdopting()

        XCTAssertTrue(timeline.all.contains(.dnsCleanup(false)))
        XCTAssertTrue(timeline.all.contains(.vaultDiscard),
                      "оставшийся конфиг с ключом обязан быть стёрт")
    }

    func testReapplyingTheSameProfileDoesNotBreakAnAdoptedTunnel() async throws {
        // Подхват был декоративным: у подхваченного туннеля нет поколения, поэтому
        // первое же «вот мой профиль» уходило в полную активацию — остановку и
        // новый запуск. То есть штатное возвращение определённости рвало
        // соединение, ради сохранения которого подхват и написан.
        let spec = Sample.spec(name: "office")
        let runtime = SingBoxConfig.Runtime(cacheFilePath: Sample.configuration().backendCache)
        vault.seed(try SingBoxConfig.render(spec: spec, runtime: runtime))
        await backend.set(state: .running(pid: 777))
        await attach()
        await reconciler.adopt()

        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(spec))
        let snapshot = try await sink.wait(from: mark) {
            $0.phase.isUp && $0.desired.profileName == "office"
        }

        XCTAssertFalse(sink.snapshots.dropFirst(mark).contains { $0.phase.isTransitioning },
                       "фаза не должна мигать «подключение» там, где ничего не происходит")
        XCTAssertEqual(timeline.count(.backendStop), 0, "живое соединение трогать нельзя")
        XCTAssertEqual(starts, 0)
        XCTAssertTrue(snapshot.phase.isUp)
    }

    func testClaimingWithAForeignProfileChangesNothing() async throws {
        // Приложение знает свой ВЫБРАННЫЙ профиль, но не знает, из какого собран
        // туннель, подхваченный после перезапуска демона: выбор мог смениться, пока
        // демона не было. Обычный заказ на несовпавшей спеке снёс бы работающий
        // туннель и поднял другой — молча, с чужим выходом в сеть. `claim` при
        // несовпадении обязан не делать ничего.
        let runtime = SingBoxConfig.Runtime(cacheFilePath: Sample.configuration().backendCache)
        vault.seed(try SingBoxConfig.render(spec: Sample.spec(name: "office"), runtime: runtime))
        await backend.set(state: .running(pid: 777))
        await attach()
        await reconciler.adopt()

        // Различаются именно параметры туннеля, а не имя: сверка идёт по
        // отрендеренному конфигу. Два профиля с одинаковым сервером, ключами и
        // правилами дают один и тот же конфиг — и присвоить работающий туннель
        // любому из них одинаково безвредно, чем бы он ни назывался.
        let result = await reconciler.claim(Sample.spec(name: "berlin", dns: ["9.9.9.9"]))

        guard case .failure(let fault) = result else {
            return XCTFail("чужой профиль присваивать нельзя")
        }
        XCTAssertEqual(fault, .doesNotMatchRunningTunnel)
        XCTAssertEqual(timeline.count(.backendStop), 0, "живой туннель трогать нельзя")
        XCTAssertEqual(starts, 0)
        let snapshot = await reconciler.snapshot()
        XCTAssertEqual(snapshot.desired, .adopted, "состояние осталось неопределённым")
    }

    func testClaimingWithTheRightProfileMakesTheStateDefiniteWithoutRestarting() async throws {
        let runtime = SingBoxConfig.Runtime(cacheFilePath: Sample.configuration().backendCache)
        vault.seed(try SingBoxConfig.render(spec: Sample.spec(name: "office"), runtime: runtime))
        await backend.set(state: .running(pid: 777))
        await attach()
        await reconciler.adopt()

        guard case .success = await reconciler.claim(Sample.spec(name: "office")) else {
            return XCTFail("свой профиль обязан присвоиться")
        }
        XCTAssertEqual(timeline.count(.backendStop), 0)
        XCTAssertEqual(starts, 0)
        let snapshot = await reconciler.snapshot()
        XCTAssertEqual(snapshot.desired.profileName, "office")
        XCTAssertTrue(snapshot.phase.isUp)
    }

    func testReapplyingADifferentProfileDoesRestartAnAdoptedTunnel() async throws {
        let runtime = SingBoxConfig.Runtime(cacheFilePath: Sample.configuration().backendCache)
        vault.seed(try SingBoxConfig.render(spec: Sample.spec(name: "office"), runtime: runtime))
        await backend.set(state: .running(pid: 777))
        await attach()
        await reconciler.adopt()

        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec(name: "home", dns: ["9.9.9.9"])))
        _ = try await sink.wait(from: mark) { $0.phase.isUp && $0.desired.profileName == "home" }

        XCTAssertEqual(starts, 1, "другой профиль — значит перезапуск")
    }

    func testAdoptedTunnelSurvivesReconciliation() async throws {
        // Желаемое состояние перезапуск демона не пережило, и наивная сверка сочла
        // бы живой туннель расхождением: `.down` против `.up`.
        await backend.set(state: .running(pid: 777))
        await attach()
        await reconciler.adopt()

        await reconciler.tick()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(timeline.count(.backendStop), 0, "подхваченный туннель трогать нельзя")
        let snapshot = await reconciler.snapshot()
        XCTAssertTrue(snapshot.phase.isUp)
    }

    func testDisconnectStopsAnAdoptedTunnel() async throws {
        await backend.set(state: .running(pid: 777))
        await attach()
        await reconciler.adopt()
        let mark = sink.mark()

        _ = await reconciler.setDesired(.down)
        _ = try await sink.wait(from: mark) { $0.phase == .down }
        XCTAssertEqual(timeline.count(.backendStop), 1)
    }

    // MARK: - Вклинивание в активацию

    func testProfileChangedMidActivationDoesNotLeaveTheOldOneRunning() async throws {
        // Активация висит на ожиданиях; за это время клиент заказывает другой
        // профиль. Раньше поколение снималось ПОСЛЕ ожидания, поэтому поднятая
        // старая спека помечалась номером нового поколения — и сверка считала,
        // что работает заказанное. Движок и интерфейс сообщали профиль B, работал A.
        await backend.set(holdsCheck: true)
        await attach()

        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec(name: "office", dns: ["1.1.1.1"])))
        await backend.waitUntilCheckIsHeld()

        // Вклиниваемся: заказываем другой профиль, пока активация ждёт.
        _ = await reconciler.setDesired(.up(Sample.spec(name: "home", dns: ["9.9.9.9"])))
        await backend.set(holdsCheck: false)
        await backend.releaseCheck()

        let snapshot = try await sink.wait(from: mark, timeout: .seconds(5)) {
            $0.phase.isUp && $0.desired.profileName == "home"
        }
        XCTAssertEqual(snapshot.desired.profileName, "home")
        // Применён должен быть DNS заказанного профиля, а не того, что успел уйти.
        XCTAssertEqual(timeline.all.last { if case .dnsApply = $0 { return true } else { return false } },
                       .dnsApply(["9.9.9.9", "1.1.1.1", "8.8.8.8"]),
                       "лента: \(timeline.all)")
    }

    func testSleepDuringActivationStopsIt() async throws {
        // Сон вклинивается в любое из шести ожиданий активации. Раньше она
        // невозмутимо доводила дело до конца уже после подтверждения засыпания:
        // машина спала с работающим backend'ом, подменённым DNS и конфигом на
        // диске, а сверка после пробуждения считала всё применённым.
        await backend.set(holdsCheck: true)
        await attach()

        _ = await reconciler.setDesired(.up(Sample.spec()))
        await backend.waitUntilCheckIsHeld()

        await reconciler.suspend()
        await backend.set(holdsCheck: false)
        await backend.releaseCheck()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(starts, 0, "после подтверждения сна запускать backend нельзя")
        let snapshot = await reconciler.snapshot()
        XCTAssertEqual(snapshot.phase, .down)
        XCTAssertTrue(snapshot.desired.isUp, "намерение сохраняется — поднимем после пробуждения")
    }

    func testAdoptDoesNotOverrideAnExplicitDesiredState() async throws {
        // Демон открывает сокет и подхватывает туннель не мгновенно. Команда,
        // пришедшая в этот зазор, не должна теряться: раньше подхват объявлял
        // туннель «подхваченным» уже после явного «выключить», и снять его было
        // нельзя ничем — сверка защищает подхваченный туннель от остановки.
        await backend.set(state: .running(pid: 777))
        await attach()

        _ = await reconciler.setDesired(.down)
        await reconciler.adopt()

        let snapshot = await reconciler.snapshot()
        XCTAssertEqual(snapshot.desired, .down, "явная воля клиента важнее подхвата")

        await reconciler.tick()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertGreaterThan(timeline.count(.backendStop), 0, "туннель обязан быть снят")
    }

    // MARK: - Повторы

    func testWatchdogDoesNotBypassTheBackoff() async throws {
        // Сверка идёт каждые три секунды, а пауза перед повтором растёт. Если сторож
        // будет запускать активацию сам, паузы не существует.
        await backend.set(startResult: .failure(.backendSpawnFailed(code: 1, detail: "boom")))
        var slowRetry = Sample.configuration()
        slowRetry.backoff = BackoffPolicy(initial: .seconds(30), multiplier: 2, maximum: .seconds(60))
        reconciler = makeReconciler(config: slowRetry)
        await attach()

        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec()))
        _ = try await sink.wait(from: mark) { $0.phase.fault != nil }
        let attemptsAfterFailure = starts

        await reconciler.tick()
        await reconciler.tick()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(starts, attemptsAfterFailure,
                       "пока пауза не истекла, новых попыток быть не должно")
    }

    func testRestoredNetworkCancelsTheBackoffInsteadOfWaitingItOut() async throws {
        // Сеть вернулась — ждать нечего. Раньше восстановление отменяло таймер
        // повтора и тут же упиралось в срок, прочитанный из фазы: переподключение,
        // которое должно быть немедленным, откладывалось на всю паузу, до минуты.
        await backend.set(startResult: .failure(.backendSpawnFailed(code: 1, detail: "no network")))
        var slowRetry = Sample.configuration()
        slowRetry.backoff = BackoffPolicy(initial: .seconds(60), multiplier: 2, maximum: .seconds(60))
        reconciler = makeReconciler(config: slowRetry)
        await attach()

        let mark = sink.mark()
        _ = await reconciler.setDesired(.up(Sample.spec()))
        _ = try await sink.wait(from: mark) { $0.phase.fault != nil }
        let beforeRecovery = starts

        await backend.set(startResult: .success(4242))
        await reconciler.networkChanged(satisfied: false)
        await reconciler.networkChanged(satisfied: true)

        _ = try await sink.wait(from: mark, timeout: .seconds(5)) { $0.phase.isUp }
        XCTAssertEqual(starts, beforeRecovery + 1, "повтор должен пойти сразу, а не через минуту")
    }

    // MARK: - Снимок

    func testSnapshotNeverCarriesTheSpec() async throws {
        await attach()
        try await bringUp()

        // Снимки уезжают в UI и в лог, а спека содержит приватный ключ.
        let encoded = try JSONEncoder().encode(await reconciler.snapshot())
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("cHJpdmF0ZQ=="), "приватный ключ не должен попадать в снимок")
    }

    func testEpochIsStableAndGenerationGrows() async {
        await attach()
        let first = await reconciler.snapshot()
        _ = await reconciler.setDesired(.up(Sample.spec()))
        let second = await reconciler.snapshot()

        XCTAssertEqual(first.epoch, second.epoch, "epoch меняется только при перезапуске демона")
        XCTAssertEqual(second.generation, first.generation + 1)
    }
}

extension DesiredSummary {
    var profileName: String? {
        if case .up(_, let name) = self { return name }
        return nil
    }
}
