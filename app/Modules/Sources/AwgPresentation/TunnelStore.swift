import Foundation
import Combine
import AwgDomain

/// Состояние туннеля для интерфейса — и всё, что приложение о нём знает.
///
/// Зеркало, а не источник истины, и теперь по-настоящему. Раньше здесь жило
/// НАМЕРЕНИЕ пользователя, и вокруг него пришлось построить целый автомат: флаг
/// «хочет быть подключённым», признак «намерение известно», поколения операций,
/// отмена текущей операции, отложенное переподключение после сна. Всё это
/// существовало потому, что намерение хранилось в процессе, который умирает первым.
///
/// Теперь желаемое состояние живёт в движке. Здесь остались команды и подписка.
///
/// **Снимок присваивается ТОЛЬКО из потока событий.** Ответ на команду его не
/// трогает, хотя и содержит. Причина: ответ и события ехали двумя путями, ответ
/// приходил позже и затирал более свежее событие. Практический вид дефекта —
/// «Connecting…» с неактивной кнопкой навсегда: движок успевал опубликовать `up`
/// раньше, чем возвращался ответ с `activating`, а следующего события уже не
/// будет, потому что состояние больше не меняется. Один поток — один порядок.
@MainActor
public final class TunnelStore: ObservableObject {

    /// Последний снимок от движка. nil — движка нет или он ещё не ответил.
    @Published public private(set) var snapshot: EngineSnapshot?
    /// Отказ последней команды. Отдельно от состояния туннеля: «конфиг не принят»
    /// и «туннель упал» — разные события с разной судьбой.
    @Published public private(set) var lastFailure: TunnelCommandFailure?
    @Published public private(set) var isBusy = false
    /// Есть ли связь с движком. Отдельно от снимка: «состояние неизвестно» и
    /// «туннель снят» — разные вещи, и показывать второе вместо первого значит
    /// врать пользователю.
    @Published public private(set) var link: EngineLink = .unknown

    private let session: EngineSession
    private let buildSpec: BuildTunnelSpec
    /// Чем переприменять подхваченный туннель. Замыкание, а не ссылка на хранилище
    /// профилей: зеркалу состояния незачем знать про коллекцию.
    private let activeProfile: @MainActor () -> Profile?
    private var observation: Task<Void, Never>?
    /// Поколение, для которого уже пробовали вернуть определённость.
    ///
    /// Без него попытка повторялась на каждое событие подхваченного туннеля.
    private var claimedGeneration: UInt64?
    private let isReachable: @Sendable () -> Bool

    public init(session: EngineSession,
                buildSpec: BuildTunnelSpec,
                activeProfile: @escaping @MainActor () -> Profile? = { nil }) {
        self.session = session
        self.buildSpec = buildSpec
        self.activeProfile = activeProfile
        self.isReachable = { session.isReachable }
        observe()
    }

    deinit { observation?.cancel() }

    // MARK: - Производные

    public var phase: TunnelPhase { snapshot?.phase ?? .down }
    public var desired: DesiredSummary { snapshot?.desired ?? .down }
    public var isEngineAvailable: Bool { link == .connected }

    /// Профиль, из которого собран работающий туннель, по данным движка.
    /// nil — туннеля нет либо движок его подхватил и сам не знает, чей он.
    public var runningProfileID: UUID? {
        guard phase.isUp, case .up(let id, _) = desired else { return nil }
        return id
    }

    /// Работает ли туннель ЧУЖОГО профиля — не того, что показан на экране.
    ///
    /// Экран показывал карточку выбранного профиля вместе с зелёным «Connected»,
    /// хотя движок держал другой: достаточно было выбрать профиль, у которого не
    /// собирается спека. Пользователь при этом уверен, что выходит через B.
    public func isRunningSomeoneElse(than profileID: UUID?) -> Bool {
        guard let running = runningProfileID, let profileID else { return false }
        return running != profileID
    }

    /// Движок держит туннель, но не знает, из какого профиля тот собран.
    public var isRunningUnclaimedTunnel: Bool { desired == .adopted && phase.isUp }

    // MARK: - Команды

    public func connect(profile: Profile?) async {
        guard let profile else {
            lastFailure = .noActiveProfile
            return
        }
        let spec: TunnelSpec
        do {
            spec = try buildSpec(profile: profile)
        } catch {
            lastFailure = .cannotBuildSpec(error)
            return
        }
        await apply(.up(spec))
    }

    /// Переприменить текущий профиль — например, после правки правил.
    ///
    /// Отдельной команды «перезапустить» нет: движок сам видит, что заказанное
    /// поколение отличается от применённого, и перезапускает туннель. Раньше это
    /// был отдельный глагол протокола, потому что обычный «поднять» на живом
    /// туннеле молча не делал ничего.
    public func reapply(profile: Profile?) async {
        await connect(profile: profile)
    }

    public func disconnect() async {
        await apply(.down)
    }

    /// Движок пережил перезапуск и подхватил туннель, но не знает, из какого профиля
    /// тот собран. Приложение знает — и возвращает состоянию определённость.
    ///
    /// Соединение при этом не рвётся: движок сверяет отпечаток конфига на диске с
    /// тем, что получилось бы из присланного профиля, и при совпадении просто
    /// принимает работающий туннель как применённый.
    /// Вернуть определённость подхваченному туннелю — не трогая его.
    ///
    /// Шлёт `claim`, а не обычный заказ. Разница в цене ошибки: приложение знает
    /// свой ВЫБРАННЫЙ профиль, но не знает, из какого собран туннель, подхваченный
    /// демоном после перезапуска, — выбор мог смениться, пока демона не было.
    /// Обычный заказ на несовпавшей спеке снёс бы работающий туннель и поднял
    /// другой: молча, без действий пользователя, с чужим выходом в сеть.
    /// `claim` при несовпадении не делает ничего, и тогда решает человек.
    @discardableResult
    public func claimIfAdopted(profile: Profile?) async -> Bool {
        guard isRunningUnclaimedTunnel, !isBusy, let profile else { return false }
        let spec: TunnelSpec
        do { spec = try buildSpec(profile: profile) } catch { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            try await session.claim(spec)
            return true
        } catch {
            // Не совпало — это не отказ, о котором надо кричать: туннель работает,
            // просто он не из этого профиля. Скажет об этом экран, спокойно.
            return false
        }
    }

    /// Явная сверка. Обычно достаточно потока событий; это — когда состояние нужно
    /// здесь и сейчас, например при появлении окна.
    public func refresh() async {
        guard session.isReachable else { return }
        // Присваиваем только удачный ответ. Раньше `try?` превращал любую осечку —
        // таймаут, обрыв в момент переподключения — в nil, и работающий туннель
        // показывался как «не подключено». Следом ломалось переприменение
        // подхваченного туннеля: оно смотрит на желаемое состояние, которое к
        // этому моменту уже обнулилось.
        // Ответ никуда не присваиваем: он приедет тем же потоком, что и события,
        // и в общем с ними порядке. Здесь важно лишь то, что движок ответил.
        if (try? await session.snapshot()) != nil { link = .connected }
    }

    // MARK: - Поток для наблюдателей

    /// Поток фаз. `nil` — состояние НЕИЗВЕСТНО, а не «туннель снят».
    ///
    /// Раньше здесь стояло `?? .down`, и потеря связи с движком превращалась в
    /// «туннель выключен» для всех, кто читает этот поток: иконка в статус-баре
    /// серела, панель логов писала «tunnel stopped» и отцеплялась от файла — при
    /// живом, работающем туннеле. Врали три поверхности из четырёх.
    public nonisolated func phaseUpdates() -> AsyncStream<TunnelPhase?> {
        updates { $0?.phase }
    }

    /// Поток «туннель поднят с этого момента». nil — туннеля нет.
    ///
    /// Момент берётся ПО ДАННЫМ ДВИЖКА. Раньше приложение считало от того мгновения,
    /// когда впервые увидело туннель: перезапустил приложение при работающем
    /// туннеле — и «Uptime 0:00».
    public nonisolated func connectionUpdates() -> AsyncStream<Date?> {
        updates { snapshot in
            guard let snapshot, case .up(_, let since) = snapshot.phase else { return nil }
            return since
        }
    }

    /// Поток производных значений снимка. Повторы не пропускаются.
    ///
    /// Дважды подряд одно и то же — не безобидно. `$snapshot.values` отдаёт текущее
    /// значение сразу при подписке, поэтому первое значение приходило дважды, и
    /// подписчик, который на КАЖДОЕ значение что-то делает, делал это дважды: в
    /// логах появлялось «туннель остановлен» на пустом месте, а телеметрия
    /// перезапускалась на ровно том же соединении.
    private nonisolated func updates<T: Sendable & Equatable>(
        _ transform: @escaping @Sendable (EngineSnapshot?) -> T
    ) -> AsyncStream<T> {
        AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                guard let self else { return continuation.finish() }
                var last = transform(self.snapshot)
                continuation.yield(last)
                for await value in self.$snapshot.values {
                    let next = transform(value)
                    guard next != last else { continue }
                    last = next
                    continuation.yield(next)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Private

    private func apply(_ desired: DesiredTunnelState) async {
        isBusy = true
        lastFailure = nil
        do {
            // Снимок из ответа НЕ присваиваем — см. заголовок типа. Ответ значит
            // «принято», состояние приезжает потоком.
            try await session.setDesired(desired)
            link = .connected
        } catch {
            lastFailure = .engine(error)
        }
        isBusy = false
    }

    /// Подписка на снимки. Поток переживает перезапуск движка: клиент
    /// переподключается сам, а нам достаточно продолжать слушать.
    private func observe() {
        observation?.cancel()
        observation = Task { [weak self] in
            guard let stream = self?.session.snapshots() else { return }
            for await value in stream {
                guard let self else { return }
                self.snapshot = value
                // «Движка нет» и «связь была и пропала» лечатся по-разному, и
                // показывать надо разное: первое — «установите движок», второе —
                // «состояние неизвестно». Раньше первое не показывалось вовсе, и
                // вкладка туннеля вечно писала «подключаемся к движку».
                self.link = if value != nil { .connected }
                            else if self.isReachable() { .unavailable }
                            else { .notInstalled }
                // Ошибка команды гаснет, когда заказанное всё-таки случилось.
                // Иначе экран показывает зелёное «Connected» и красное «движок не
                // отвечает» одновременно — с прошлой, уже неактуальной попытки.
                if value?.phase.isUp == true { self.lastFailure = nil }
                // Подхваченный туннель приводим к определённости сразу, как только
                // это увидели. Раньше попытка была одна — при появлении окна, — и
                // если движок перезапускался позже, состояние оставалось
                // неопределённым до следующего запуска приложения. А неопределённое
                // не переживает сна: спеки для него нет.
                // Решение принимаем по ТОЛЬКО ЧТО ПРИШЕДШЕМУ значению, а не по
                // полю хранилища: раньше проверка смотрела на снимок, который сама
                // же и записала, а пока висело ожидание, в потоке копились новые
                // значения — и лежавший там `.adopted` снова затирал свежее
                // состояние и снова слал команду.
                if let value, value.desired == .adopted, value.phase.isUp,
                   self.claimedGeneration != value.generation {
                    self.claimedGeneration = value.generation
                    await self.claimIfAdopted(profile: self.activeProfile())
                }
            }
        }
    }
}

/// Состояние связи с движком.
public enum EngineLink: Equatable, Sendable {
    /// Ещё не подключались.
    case unknown
    case connected
    /// Связь была и потеряна: состояние туннеля неизвестно.
    case unavailable
    /// Движка нет на месте — сокета не существует. Лечится установкой, а не
    /// ожиданием, и сказать об этом надо прямо.
    case notInstalled
}

/// Почему команда не прошла.
///
/// Три случая различаются намеренно: нет профиля — выбрать; не собралась спека —
/// чинить профиль или правила; отказал движок — смотреть на движок.
public enum TunnelCommandFailure: Equatable, Sendable {
    case noActiveProfile
    case cannotBuildSpec(SpecBuildError)
    case engine(EngineError)
}
