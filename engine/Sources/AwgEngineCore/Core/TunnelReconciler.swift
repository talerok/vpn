import Foundation
import AwgDomain
import AwgConfig
import AwgProtocol

/// Единственный владелец состояния туннеля.
///
/// Устроен как цикл сверки: снаружи задаётся ЖЕЛАЕМОЕ состояние, внутри крутится
/// приведение фактического к желаемому. Это не стилистический выбор.
///
/// Раньше желаемое состояние жило в приложении, а фактическое — здесь, и между ними
/// был сокет. Из этого росло всё: намерение исчезало вместе с закрытым окном,
/// переподключением после сна не владел никто, отменить его было некому, повторные
/// попытки заканчивались через три раза и туннель оставался лежать, а команда
/// «поднять» на живом туннеле молча не делала ничего, потому что идемпотентность
/// определялась через «жив ли процесс», а не «тот ли конфиг».
///
/// Здесь всё это — свойства одного цикла: желаемое переживает и приложение, и сон;
/// повторные попытки не кончаются, пока желаемое не изменят; применённое поколение
/// сравнивается с текущим, поэтому смена профиля на живом туннеле его перезапускает.
actor TunnelReconciler {

    // MARK: - Зависимости

    private let config: EngineConfiguration
    private let backend: BackendRunning
    private let dns: SystemDNSControlling
    private let vault: ConfigVault
    private let log: Logging
    private let now: @Sendable () -> Date
    private var sink: SnapshotSink?

    // MARK: - Состояние

    /// Идентификатор запуска демона: по нему клиент отличает «движок перезапустился»
    /// от «состояние изменилось».
    private let epoch = UUID()
    private let startedAt: Date
    private var backendVersion: String?

    private var desired: DesiredTunnelState = .down
    private var phase: TunnelPhase = .down
    /// Растёт на каждое принятое желаемое состояние.
    private var generation: UInt64 = 0
    /// Поколение, которое реально применено. Расхождение с `generation` означает,
    /// что работает не то, что заказано, — и это повод перезапустить туннель.
    private var appliedGeneration: UInt64?
    private var attempt = 0

    /// Туннель подхвачен у прошлого запуска демона, и спеки для него нет.
    /// Снимать его нельзя (ради этого подхват и делается), переприменить — тоже:
    /// нечего применять. Ждём, пока приложение задаст желаемое состояние заново.
    private var adopted = false
    /// Конфиг, с которым работает подхваченный backend, и его токен телеметрии.
    ///
    /// Читаются с диска при подхвате. Без них переприменение профиля рвало живое
    /// соединение: сверка считала применённым только то, чьё поколение совпало, а
    /// у подхваченного туннеля поколения нет вовсе. То есть штатное «приложение
    /// вернуло определённость» останавливало и заново поднимало туннель — ровно
    /// то, ради сохранения чего подхват и сделан.
    private var adoptedConfig: Data?

    /// Был ли путь пригоден в прошлый раз.
    ///
    /// Реагировать надо на ПЕРЕХОД, а не на каждое сообщение монитора. `NWPathMonitor`
    /// шлёт обновление на любое изменение маршрутизации — в том числе на появление
    /// собственного `utun`, который поднимает backend. Реакция «перезапустить туннель»
    /// на такое обновление сама порождает следующее: получается бесконечный цикл
    /// перезапусков вместо переподключения.
    private var lastPathSatisfied = true

    /// Между `willSleep` и `didWake` сверка не работает: поднимать туннель в момент,
    /// когда машина засыпает, бессмысленно, а желаемое состояние при этом сохраняется.
    private var suspended = false

    /// Когда можно пробовать снова. Отдельным полем, а не только внутри фазы:
    /// фаза — это отчёт для наблюдателя, а поведением управляет вот это. Раньше
    /// восстановление сети отменяло таймер повтора и тут же упиралось в срок,
    /// прочитанный из фазы, — то есть переподключение, которое должно быть
    /// немедленным, откладывалось на весь остаток паузы, до минуты.
    private var retryAt: Date?
    /// Поколение, к которому относится отказ в текущей фазе.
    ///
    /// Без него «повтора не будет» распространялось на СЛЕДУЮЩИЕ заказы: новая
    /// команда обнуляла срок повтора, фаза оставалась `.failed`, и сверка выходила
    /// по тому же `guard`. Пользователь чинил профиль, жал «подключить» — и не
    /// происходило ничего, навсегда. Выйти можно было только через «отключить».
    private var failedGeneration: UInt64?

    private var reconciling = false
    private var reconcileRequested = false
    private var retryTask: Task<Void, Never>?

    init(config: EngineConfiguration,
         backend: BackendRunning,
         dns: SystemDNSControlling,
         vault: ConfigVault,
         log: Logging,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config
        self.backend = backend
        self.dns = dns
        self.vault = vault
        self.log = log
        self.now = now
        self.startedAt = now()
    }

    func attach(sink: SnapshotSink) {
        self.sink = sink
    }

    // MARK: - Запуск

    /// Подхватить то, что осталось от прошлого запуска движка.
    ///
    /// Демон переживает и собственный перезапуск, и перезапуск приложения. Если
    /// backend жив — принимаем его как факт; если нет, а системный DNS остался
    /// подменённым, снимаем override: он без туннеля не просто бесполезен, а вреден.
    /// Быстрая часть подхвата: только то, без чего нельзя принимать команды.
    ///
    /// Медленное вынесено в `finishAdopting()` и делается уже при открытом сокете.
    /// Раньше здесь же стояли запуск бинаря за версией (таймаут 5 с) и уборка
    /// осиротевшего override'а (до трёх вызовов `scutil` по 10 с плюс
    /// `dscacheutil` и `killall` по 5 с) — до тридцати пяти секунд, в течение
    /// которых launchd-сокет слушает, но никто не принимает. Приложение упиралось
    /// в собственный таймаут и показывало «движок не отвечает» на здоровом движке.
    func adopt() async {
        await backend.adoptExisting()
        let state = await backend.poll()
        if case .running(let pid) = state {
            phase = .up(pid: pid, since: now())
            // Только если желаемого состояния ещё не задавали. Иначе подхват
            // затирает явную волю клиента: команда «выключить», пришедшая раньше,
            // теряется, а туннель становится подхваченным — то есть защищённым от
            // остановки.
            //
            // Снаружи порядок тоже выстроен (сокет открывается после подхвата), но
            // тестом это не покрыто: проводка в `Bootstrap` не является объектом.
            // Проверка здесь — то, что действительно держится проверкой.
            adopted = (generation == 0)
            if !adopted {
                log.info("not adopting: a desired state was already set")
            } else {
                adoptedConfig = vault.stored()
                log.info("adopted config on disk: \(adoptedConfig == nil ? "absent" : "present")")
            }
            log.info("adopted running backend pid=\(pid)")
        } else {
            // Backend не пережил прошлый запуск, а конфиг с распакованным приватным
            // ключом остался лежать: `discard()` вызывается при остановке, а её не
            // было — демон упал или машину выключили. Без этого ключ переживает
            // и падение, и перезагрузку, вопреки заявленному «секрета в покое нет».
            vault.discard()
        }
        publish()
    }

    /// Медленный хвост подхвата: версия backend'а и уборка чужого override'а.
    /// Идёт уже при открытом сокете — управлять туннелем это не мешает.
    func finishAdopting() async {
        let alive = await backend.poll().isRunning
        await dns.cleanupOrphan(backendIsAlive: alive)
        backendVersion = await backend.version()
        publish()
    }

    // MARK: - Команды

    func snapshot() -> EngineSnapshot {
        EngineSnapshot(
            epoch: epoch,
            generation: generation,
            desired: desiredSummary,
            phase: phase,
            engine: EngineInfo(pid: getpid(),
                               startedAt: startedAt,
                               protocolVersion: EngineProtocol.version,
                               backendVersion: backendVersion)
        )
    }

    /// Задать желаемое состояние.
    ///
    /// Отвергает спеку СРАЗУ, если она нарушает контракт: это ошибка клиента, и
    /// сообщить о ней надо синхронно. Всё остальное — сетевые сбои, отказ backend'а,
    /// потеря пути — асинхронно, через цикл сверки, потому что это не ошибки вызова,
    /// а состояние мира, которое может измениться само.
    func setDesired(_ new: DesiredTunnelState) -> Result<EngineSnapshot, EngineFault> {
        if case .up(let spec) = new {
            do {
                try SingBoxConfig.validate(spec: spec)
            } catch {
                log.warn("rejected spec for '\(spec.profileName)': \(error)")
                return .failure(.specRejected(error))
            }
        }

        generation += 1
        desired = new
        adopted = false
        attempt = 0
        retryAt = nil
        retryTask?.cancel()
        retryTask = nil
        log.info("desired=\(desiredSummary) generation=\(generation)")

        kickReconcile()
        return .success(snapshot())
    }

    /// Признать подхваченный туннель собранным из этой спеки — если это правда.
    ///
    /// Отдельно от `setDesired` из-за цены ошибки. Приложение знает свой выбранный
    /// профиль, но не знает, из какого профиля собран туннель, который демон
    /// подхватил после перезапуска: выбор мог смениться, пока демона не было.
    /// Обычный заказ на несовпавшей спеке снёс бы работающий туннель и поднял
    /// другой — без единого действия пользователя, молча, с чужим выходом в сеть.
    ///
    /// Здесь при несовпадении не делается ничего, и об этом говорится вслух.
    func claim(_ spec: TunnelSpec) async -> Result<EngineSnapshot, EngineFault> {
        do {
            try SingBoxConfig.validate(spec: spec)
        } catch {
            return .failure(.specRejected(error))
        }
        guard adopted else { return .failure(.nothingToClaim) }

        // Сверка побайтная: рендер детерминирован, и совпадение означает, что
        // работающий процесс запущен ровно из этой спеки.
        let runningTunnelIsThisSpec = adoptRunningTunnelMatches(spec)
        guard runningTunnelIsThisSpec else {
            log.info("refusing to claim the running tunnel as '\(spec.profileName)': it does not match")
            return .failure(.doesNotMatchRunningTunnel)
        }

        generation += 1
        desired = .up(spec)
        adopted = false
        appliedGeneration = generation
        attempt = 0
        log.info("the running tunnel is claimed as '\(spec.profileName)' generation=\(generation)")
        publish()
        return .success(snapshot())
    }

    // MARK: - Внешние события

    /// Периодическая сверка. Backend может умереть сам, и узнать об этом можно
    /// только спросив.
    func tick() async {
        guard !suspended else { return }
        await moveDNSOverrideIfPrimaryChanged()
        if case .up = phase {
            let state = await backend.poll()
            // Фаза читалась ДО ожидания. За это время пользователь мог заказать
            // остановку, сверка честно её выполнить — и тогда «процесс не
            // работает» означает «мы его сами и остановили», а не падение.
            guard case .up = phase else { return }
            if !state.isRunning {
                let status: Int32? = if case .exited(let s) = state { s } else { nil }
                let reason = await backend.lastFatalLine()
                log.warn("backend is gone (status \(status.map(String.init) ?? "unknown"))")
                await failed(.backendExited(status: status ?? -1, lastLog: reason), retryable: true)
                return
            }
        }
        await reconcileNow()
    }

    func networkChanged(satisfied: Bool) async {
        let recovered = satisfied && !lastPathSatisfied
        lastPathSatisfied = satisfied
        guard !suspended else { return }
        guard satisfied else {
            log.info("network path lost")
            return
        }
        // Только переход «не было пути → есть». Обновление при уже пригодном пути
        // означает смену маршрутизации, и одну из них вызываем мы сами, поднимая TUN.
        guard recovered else { return }
        log.info("network path restored")
        guard desired.isUp else { return }
        // Даже если процесс жив, его сокет смотрит в исчезнувший интерфейс —
        // нужен именно перезапуск, а не ожидание.
        appliedGeneration = nil
        attempt = 0
        retryTask?.cancel()
        retryTask = nil
        // Срок наступил прямо сейчас — но только если повтор вообще обещан.
        // Обнулять поле нельзя: `nil` означает «повтора не будет», и тогда
        // восстановление сети запрещало бы попытку вместо того, чтобы её ускорить.
        if retryAt != nil { retryAt = now() }
        await reconcileNow()
    }

    /// Машина засыпает. Система ждёт нашего подтверждения, поэтому здесь можно
    /// спокойно остановить backend, а не гнаться за трёхсекундным окном.
    func suspend() async {
        guard !suspended else { return }
        suspended = true
        retryTask?.cancel()
        retryTask = nil
        log.info("suspending for sleep")
        if phase.isUp || phase.isTransitioning {
            await tearDown()
        }
        // Подхваченный туннель после сна не вернуть — спеки для него нет. Признаём
        // это честно, вместо того чтобы обещать состояние, которого не будет.
        adopted = false
        // Во сне сеть исчезает; помечаем это сразу, чтобы пробуждение выглядело как
        // восстановление пути, а не как очередное изменение маршрутизации.
        lastPathSatisfied = false
        // Желаемое состояние НЕ трогаем: после пробуждения оно и поднимет туннель.
        phase = .down
        publish()
    }

    func resume() async {
        guard suspended else { return }
        suspended = false
        attempt = 0
        // Отказ, случившийся во сне, повтора не получил: `willRetry` учитывает
        // `suspended`. После пробуждения одна попытка положена.
        if case .failed = phase, desired.isUp { retryAt = now() }
        log.info("resuming after wake")
        await reconcileNow()
    }

    // MARK: - Цикл сверки

    private func kickReconcile() {
        Task { await self.reconcileNow() }
    }

    /// Один вход в сверку за раз. Повторный запрос не выстраивается в очередь, а
    /// сворачивается в один флаг: сверять надо конечное состояние, а не каждое
    /// промежуточное.
    private func reconcileNow() async {
        if reconciling {
            reconcileRequested = true
            return
        }
        reconciling = true
        defer { reconciling = false }
        repeat {
            reconcileRequested = false
            await step()
        } while reconcileRequested
    }

    private func step() async {
        guard !suspended else { return }
        switch desired {
        case .down:
            // Подхваченный туннель не трогаем: желаемого состояния для него нет,
            // а снять живое соединение из-за собственного перезапуска — худшее,
            // что демон может сделать.
            guard !adopted, phase != .down else { return }
            await tearDown()
            phase = .down
            publish()

        case .up(let spec):
            // Поколение снимается здесь же, вместе со спекой.
            //
            // Раньше его читала `activate` — уже после `await backend.poll()`.
            // За это время клиент успевал заказать другой профиль, и активация
            // поднимала СТАРУЮ спеку, помечая её номером НОВОГО поколения. Дальше
            // сверка считала, что работает заказанное, и состояние застывало:
            // движок и интерфейс сообщали профиль B, работал профиль A.
            let target = generation
            // Отказ сдерживает повторы только для СВОЕГО поколения: новый заказ
            // от пользователя — не повтор, а другая команда.
            if case .failed = phase, failedGeneration == target {
                // Повтора не обещано — значит его и не должно быть. Иначе «не
                // повторяем» на деле означает повтор на каждом тике сторожа.
                guard let retryAt else { return }
                // Пауза ещё идёт — сторож не должен её обходить, иначе backoff
                // не существует.
                guard retryAt <= now() else { return }
            }
            if case .up = phase, appliedGeneration == generation,
               await backend.poll().isRunning {
                return
            }
            await activate(spec, generation: target)
        }
    }

    private func activate(_ spec: TunnelSpec, generation target: UInt64) async {
        if await adoptRunningTunnelIfItMatches(spec, generation: target) { return }

        attempt += 1
        setPhase(.activating(attempt: attempt))
        log.info("activating '\(spec.profileName)' attempt=\(attempt)")

        let runtime = SingBoxConfig.Runtime(cacheFilePath: config.backendCache)
        let rendered: Data
        do {
            rendered = try SingBoxConfig.render(spec: spec, runtime: runtime)
        } catch {
            // Спека проверялась при приёме, поэтому сюда попадаем только если она
            // непредставима в конфиге. Повторять нечего.
            await failed(.specRejected(error), retryable: false)
            return
        }

        // Останавливаем прошлый процесс, но НЕ снимаем DNS-override: иначе резолвер
        // «моргает» на каждом переподключении.
        await backend.stop()
        if await abortedBySleep() { return }

        let path: String
        do {
            path = try vault.store(rendered)
        } catch {
            await failed(error, retryable: true)
            return
        }

        if await abortedBySleep() { return }
        // Проверяем ДО запуска — тем же бинарём, который и будет работать.
        if let problem = await backend.check(configPath: path) {
            vault.discard()
            await failed(.backendRejectedConfig(detail: problem), retryable: false)
            return
        }

        // DNS до старта backend'а: иначе первые запросы, включая скачивание
        // rule-set'ов самим backend'ом, уйдут в резолвер провайдера.
        let servers = DNSPolicy.systemOverride(profileDNS: spec.config.interface.dns)
        do {
            try await dns.apply(servers: servers)
        } catch {
            // Туннель работоспособен и без override'а — не повод отказываться.
            log.warn("DNS override failed, continuing: \(error)")
        }

        if await abortedBySleep() { return }

        let pid: Int32
        do {
            pid = try await backend.start(configPath: path)
        } catch {
            await failed(error, retryable: true)
            return
        }

        // Ранний отказ (битый ключ, занятый интерфейс) виден почти сразу, и лучше
        // сообщить о нём здесь, чем показать «поднято» и отобрать через три секунды.
        try? await Task.sleep(for: config.startupSettle)
        if await abortedBySleep() { return }
        guard await backend.poll().isRunning else {
            let reason = await backend.lastFatalLine()
            await failed(.backendExited(status: -1, lastLog: reason), retryable: true)
            return
        }

        guard target == generation else {
            // Пока поднимались, заказали другое. Не фиксируем результат: следующий
            // проход цикла применит актуальное.
            log.info("generation moved on during activation, re-running")
            reconcileRequested = true
            return
        }

        appliedGeneration = generation
        attempt = 0
        if backendVersion == nil { backendVersion = await backend.version() }
        setPhase(.up(pid: pid, since: now()))
        log.info("tunnel up pid=\(pid) profile='\(spec.profileName)'")
    }

    /// Не начался ли сон, пока мы ждали.
    ///
    /// `activate` висит на шести ожиданиях, самое долгое — остановка прошлого
    /// процесса, до пяти секунд. Сон вклинивается в любое из них: `suspend`
    /// снимает туннель, подтверждает засыпание системе — и машина засыпает, пока
    /// активация невозмутимо доводит дело до конца. Просыпались с работающим
    /// backend'ом, подменённым DNS и конфигом на диске, причём сверка после
    /// пробуждения считала всё применённым и ничего не переподнимала.
    private func abortedBySleep() async -> Bool {
        guard suspended else { return false }
        log.info("aborting activation: the machine is going to sleep")
        await tearDown()
        phase = .down
        publish()
        return true
    }

    /// Не работает ли УЖЕ ровно этот конфиг.
    ///
    /// Проверяется до перевода фазы в «подключение»: иначе интерфейс мигает
    /// «Connecting…» там, где ничего не происходит.
    ///
    /// Рендер детерминирован, поэтому сверка идёт побайтно. (Пока в конфиге жил
    /// свежий токен управляющего API, для сверки приходилось вынимать его из
    /// сохранённого конфига и рендерить с ним.) Совпало и процесс жив — соединение
    /// не трогаем, только принимаем его как применённое. Без этого подхват был
    /// декоративным: первое же «вот мой профиль» останавливало и заново поднимало
    /// туннель, ради сохранения которого подхват и сделан.
    private func adoptRunningTunnelIfItMatches(_ spec: TunnelSpec,
                                               generation target: UInt64) async -> Bool {
        guard adoptRunningTunnelMatches(spec) else {
            adoptedConfig = nil
            return false
        }
        guard case .running(let pid) = await backend.poll() else {
            adoptedConfig = nil
            return false
        }
        // Ожидание выше — такое же, как в активации, и требует той же проверки:
        // иначе после подтверждения засыпания мы объявим туннель поднятым, при
        // уже снятом DNS-override, и после пробуждения ничего не переподнимем.
        guard !suspended, target == generation else { return false }
        log.info("the running tunnel already matches the requested profile — keeping it")
        adopted = false
        appliedGeneration = target
        attempt = 0
        setPhase(.up(pid: pid, since: now()))
        return true
    }

    /// Перенести DNS-override, если система сменила primary-сервис.
    ///
    /// Wi-Fi → Ethernet при поднятом туннеле не порождает ни отказа, ни события о
    /// потере пути: сверке нечего замечать. А override остаётся прописанным
    /// сервису, который больше не primary, — новый резолвит через провайдера.
    /// Утечка DNS без единого признака в интерфейсе.
    private func moveDNSOverrideIfPrimaryChanged() async {
        guard case .up = phase, desired.isUp else { return }
        guard await dns.primaryServiceChanged() else { return }
        guard case .up(let spec) = desired else { return }
        log.info("primary network service changed under a live tunnel — moving the DNS override")
        do {
            try await dns.apply(servers: DNSPolicy.systemOverride(profileDNS: spec.config.interface.dns))
        } catch {
            log.warn("cannot move the DNS override: \(error)")
        }
    }

    /// Собран ли работающий туннель ровно из этой спеки.
    ///
    /// Тождество здесь — по отрендеренному конфигу, а не по имени профиля: имя в
    /// конфиг не попадает. Два профиля с одинаковым сервером, ключами и правилами
    /// неразличимы для сверки, и это верно — туннель у них один и тот же.
    ///
    /// Сверка побайтная и без единого ожидания: рендер детерминирован, а всё, что
    /// нужно для сравнения, уже лежит в памяти. Отсутствие `await` здесь не мелочь —
    /// именно на ожидании внутри быстрого пути подхвата открывалось окно, в котором
    /// машина успевала уснуть, а мы объявляли туннель поднятым при уже снятом
    /// DNS-override.
    private func adoptRunningTunnelMatches(_ spec: TunnelSpec) -> Bool {
        guard let existing = adoptedConfig else { return false }
        let runtime = SingBoxConfig.Runtime(cacheFilePath: config.backendCache)
        guard let candidate = try? SingBoxConfig.render(spec: spec, runtime: runtime) else {
            return false
        }
        return candidate == existing
    }

    /// Снять всё, что мы навязали системе. Порядок обратный установке: сначала
    /// процесс, затем DNS, затем конфиг — иначе остаётся туннель без резолвера.
    private func tearDown() async {
        if phase != .down { setPhase(.deactivating) }
        await backend.stop()
        await dns.restore()
        vault.discard()
        appliedGeneration = nil
        adoptedConfig = nil
        attempt = 0
    }

    private func failed(_ fault: EngineFault, retryable: Bool) async {
        // Ни подменённого DNS, ни конфига с приватным ключом после неудачи не остаётся.
        await dns.restore()
        vault.discard()
        appliedGeneration = nil
        adopted = false

        let willRetry = retryable && desired.isUp && !suspended
        retryAt = nil
        failedGeneration = generation
        if willRetry {
            let delay = config.backoff.delay(attempt: max(attempt, 1))
            retryAt = now().addingTimeInterval(delay.inSeconds)
            scheduleRetry(after: delay)
        }
        log.error("activation failed: \(fault)"
                  + (willRetry ? " — retry scheduled" : " — not retrying"))
        setPhase(.failed(fault, willRetryAt: retryAt))
    }

    private func scheduleRetry(after delay: Duration) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.reconcileNow()
        }
    }

    // MARK: - Публикация

    private func setPhase(_ new: TunnelPhase) {
        guard phase != new else { return }
        phase = new
        publish()
    }

    private func publish() {
        sink?.publish(snapshot())
    }

    private var desiredSummary: DesiredSummary {
        switch desired {
        case .down: adopted ? .adopted : .down
        case .up(let spec): .up(profileID: spec.profileID, profileName: spec.profileName)
        }
    }
}

extension BackendState {
    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}
