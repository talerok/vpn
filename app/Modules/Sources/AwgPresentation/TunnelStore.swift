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
/// Теперь желаемое состояние живёт в движке. Здесь остались две команды и подписка.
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

    public init(session: EngineSession,
                buildSpec: BuildTunnelSpec,
                activeProfile: @escaping @MainActor () -> Profile? = { nil }) {
        self.session = session
        self.buildSpec = buildSpec
        self.activeProfile = activeProfile
        observe()
    }

    deinit { observation?.cancel() }

    // MARK: - Производные

    public var phase: TunnelPhase { snapshot?.phase ?? .down }
    public var desired: DesiredSummary { snapshot?.desired ?? .down }
    public var telemetry: TelemetryEndpoint? { snapshot?.telemetry }
    public var isEngineAvailable: Bool { link == .connected }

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
    public func reassertIfAdopted(profile: Profile?) async {
        guard desired == .adopted, !isBusy, let profile else { return }
        await connect(profile: profile)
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
        if let latest = try? await session.snapshot() {
            snapshot = latest
            link = .connected
        }
    }

    // MARK: - Поток для наблюдателей

    /// Поток фаз — для панели логов: она по нему решает, следить ли за файлом.
    public nonisolated func phaseUpdates() -> AsyncStream<TunnelPhase> {
        updates { $0?.phase ?? .down }
    }

    /// Куда стучаться за телеметрией и с какого момента поднят туннель.
    public struct TelemetryLink: Equatable, Sendable {
        public var endpoint: TelemetryEndpoint
        /// Момент подъёма ПО ДАННЫМ ДВИЖКА. Раньше приложение считало от того
        /// мгновения, когда впервые увидело туннель: перезапустил приложение при
        /// работающем туннеле — и «Uptime 0:00».
        public var since: Date
    }

    /// Поток точек телеметрии. nil — туннеля нет, спрашивать некого.
    ///
    /// Адрес и секрет приходят вместе с фактом «поднят», от того, кто собрал конфиг.
    /// Раньше телеметрию включала отдельная проводка в делегате приложения, а секрет
    /// жил в третьем месте — и рассинхрон этих трёх мест был вопросом времени.
    public nonisolated func telemetryUpdates() -> AsyncStream<TelemetryLink?> {
        updates { snapshot in
            guard let snapshot, case .up(_, let since) = snapshot.phase,
                  let endpoint = snapshot.telemetry else { return nil }
            return TelemetryLink(endpoint: endpoint, since: since)
        }
    }

    private nonisolated func updates<T: Sendable>(
        _ transform: @escaping @Sendable (EngineSnapshot?) -> T
    ) -> AsyncStream<T> {
        AsyncStream { continuation in
            let task = Task { @MainActor [weak self] in
                guard let self else { return continuation.finish() }
                continuation.yield(transform(self.snapshot))
                for await value in self.$snapshot.values {
                    continuation.yield(transform(value))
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
            snapshot = try await session.setDesired(desired)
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
                self.link = value == nil ? .unavailable : .connected
                // Ошибка команды гаснет, когда заказанное всё-таки случилось.
                // Иначе экран показывает зелёное «Connected» и красное «движок не
                // отвечает» одновременно — с прошлой, уже неактуальной попытки.
                if value?.phase.isUp == true { self.lastFailure = nil }
                // Подхваченный туннель приводим к определённости сразу, как только
                // это увидели. Раньше попытка была одна — при появлении окна, — и
                // если движок перезапускался позже, состояние оставалось
                // неопределённым до следующего запуска приложения. А неопределённое
                // не переживает сна: спеки для него нет.
                if value?.desired == .adopted {
                    await self.reassertIfAdopted(profile: self.activeProfile())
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
