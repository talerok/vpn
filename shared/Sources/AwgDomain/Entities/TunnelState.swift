import Foundation

// Словарь состояния туннеля. Общий для приложения и движка: движок линкует этот же
// модуль, поэтому обе стороны говорят одними и теми же типами, а не двумя наборами
// констант, которые надо держать синхронными вручную.
//
// Разделение здесь одно и оно несущее: ЖЕЛАЕМОЕ состояние отдельно от ФАКТИЧЕСКОГО.
// Владелец обоих — движок. Приложение задаёт желаемое и наблюдает фактическое;
// сводить их — работа движка, а не UI.

// MARK: - Желаемое

/// Что должно быть, по мнению пользователя.
///
/// Хранится в движке, а не в приложении. Раньше намерение жило в `TunnelStore`, то
/// есть в процессе, который умирает первым: закрыл окно — и переподключать туннель
/// после сна стало некому, а отменить уже идущее переподключение — тем более.
public enum DesiredTunnelState: Equatable, Sendable, Codable {
    case down
    case up(TunnelSpec)

    public var isUp: Bool {
        if case .up = self { return true }
        return false
    }
}

/// Полное описание туннеля, который нужно поднять.
///
/// Именно описание, а не готовый конфиг backend'а: рендерингом занимается движок.
/// Приложение не называет ни имён полей sing-box, ни путей на диске — значит и
/// подсунуть движку произвольный конфиг для запуска от root не может.
public struct TunnelSpec: Equatable, Sendable, Codable {
    /// Профиль, из которого спека собрана. Движок возвращает эти два поля в снимке
    /// состояния — так приложение узнаёт, ЧТО именно работает, даже если туннель
    /// пережил его перезапуск. Раньше это приходилось угадывать.
    public var profileID: UUID
    public var profileName: String
    /// Конфиг с подставленными настоящими секретами.
    public var config: AwgConfig
    /// Пользовательские правила роутинга.
    public var rules: RoutingRules

    public init(profileID: UUID, profileName: String, config: AwgConfig, rules: RoutingRules) {
        self.profileID = profileID
        self.profileName = profileName
        self.config = config
        self.rules = rules
    }
}

/// Желаемое состояние без секретов — для снимков, которые уезжают в UI и в лог.
///
/// `TunnelSpec` содержит приватный ключ, поэтому в поток событий он не попадает
/// никогда: движок отдаёт только то, что нужно, чтобы нарисовать экран.
public enum DesiredSummary: Equatable, Sendable, Codable {
    case down
    case up(profileID: UUID, profileName: String)
    /// Движок перезапустился и подхватил работающий туннель, но не знает, из какого
    /// профиля тот собран: желаемое состояние перезапуск демона не пережило.
    ///
    /// Отдельный случай, а не `.down`: иначе цикл сверки счёл бы живой туннель
    /// расхождением и снял его — то есть перезапуск движка (обновление, kickstart,
    /// падение) рвал бы соединение, ради сохранения которого подхват и сделан.
    /// Приложение, увидев это, переприменяет свой профиль, и состояние снова
    /// становится определённым.
    case adopted

    /// Туннель заказан. `adopted` тоже: он работает, и осмысленное действие
    /// для пользователя — «отключить».
    public var isUp: Bool {
        switch self {
        case .up, .adopted: true
        case .down:         false
        }
    }
}

// MARK: - Фактическое

/// Где туннель находится прямо сейчас.
///
/// Переходные состояния принадлежат движку, а не клиенту. Раньше `starting` и
/// `stopping` существовали только в приложении, движок о них не знал — и клиенту
/// приходилось защищаться от собственных событий, которые «откатывали» UI назад.
public enum TunnelPhase: Equatable, Sendable, Codable {
    case down
    /// Идёт попытка поднять. `attempt` считается с 1 и растёт при авто-повторах.
    case activating(attempt: Int)
    case up(pid: Int32, since: Date)
    case deactivating
    /// Не поднялся или упал. `willRetryAt` заполнен, пока желаемое состояние — `up`:
    /// движок сам повторит попытку, и UI может это показать, вместо того чтобы
    /// оставлять пользователя перед неподвижной надписью «ошибка».
    case failed(EngineFault, willRetryAt: Date?)

    public var isUp: Bool {
        if case .up = self { return true }
        return false
    }

    /// Идёт ли переход. Управляющие команды в переходе принимать МОЖНО — их принимает
    /// сверяющий цикл, а не транспорт. Это свойство существует только для индикации.
    public var isTransitioning: Bool {
        switch self {
        case .activating, .deactivating: return true
        case .down, .up, .failed:        return false
        }
    }

    public var fault: EngineFault? {
        if case .failed(let fault, _) = self { return fault }
        return nil
    }
}

// MARK: - Отказы

/// Типизированный отказ движка.
///
/// Ни одной строки для человека: текст собирает слой представления, потому что
/// только он знает язык и контекст. Раньше на проводе был свободный `String`, и
/// клиенту приходилось угадывать смысл ошибки по её тексту — например, объявлять
/// несовпадением версий вообще любой отказ.
public enum EngineFault: Error, Equatable, Sendable, Codable {

    // ── нарушение контракта клиентом ──
    case protocolMismatch(engine: Int, client: Int)
    case malformedRequest(detail: String)
    case specRejected(SpecRejection)

    // ── отказы времени выполнения ──
    case backendMissing(path: String)
    /// `amnezia-box check` отверг конфиг: строка — его собственное объяснение.
    case backendRejectedConfig(detail: String)
    case backendSpawnFailed(code: Int32, detail: String)
    /// Backend завершился сам. `lastLog` — последняя строка FATAL, если она есть.
    case backendExited(status: Int32, lastLog: String?)
    case dnsOverrideFailed(detail: String)

    case engineInternal(detail: String)
}

/// Почему спека отвергнута до применения.
///
/// Это отдельный тип, а не строка: приложение обязано уметь показать пользователю
/// точное место ошибки в его же `rules.json`, а не общий текст «конфиг не принят».
public enum SpecRejection: Error, Equatable, Sendable, Codable {
    // ── Правила ──
    //
    // Список короткий, потому что правила теперь тип, а не чужой JSON: выразить
    // путь в файловой системе или адрес управляющего API в нём нечем, и
    // процеживать нечего. Осталось то, что может быть неправильно по существу:
    // ссылка в никуда, адрес не по https, пустое правило.
    case tooManyRules(count: Int, limit: Int)
    case tooManyRuleSets(count: Int, limit: Int)
    case ruleWithoutMatchers(index: Int)
    case tooManyValues(index: Int, count: Int, limit: Int)
    case invalidValue(index: Int, value: String)
    case unknownRuleSet(tag: String)
    case invalidRuleSetTag(tag: String)
    case invalidRuleSetURL(tag: String, url: String)
    case duplicateRuleSetTag(tag: String)

    /// Собранный объект не представим в JSON. Пользовательских значений в нём
    /// больше нет, так что это может означать только ошибку в самом рендерере.
    case configRenderFailed(detail: String)

    // ── Профиль ──
    case emptyPeerList
    case missingPrivateKey
    case invalidEndpoint(detail: String)
}

// MARK: - Снимок

/// Всё, что движок рассказывает о себе одним сообщением.
///
/// Один тип и для ответа на запрос, и для события в подписке: два формата для одних
/// и тех же сведений неизбежно разъезжаются.
public struct EngineSnapshot: Equatable, Sendable, Codable {
    /// Идентификатор ЗАПУСКА движка. Меняется при каждом старте демона — по нему
    /// клиент отличает «движок перезапустился» от «состояние изменилось».
    /// Без этого обрыв потока событий неотличим от смены состояния.
    public var epoch: UUID
    /// Номер применённого желаемого состояния. Растёт на каждый принятый `setDesired`.
    /// Ответ с меньшим номером — устаревший, его можно игнорировать.
    public var generation: UInt64
    public var desired: DesiredSummary
    public var phase: TunnelPhase
    /// Куда стучаться за телеметрией, пока туннель поднят. Секрет выдаёт тот, кто
    /// собрал конфиг, — то есть движок. Раньше его генерировало приложение заранее,
    /// и при неудачном применении оно оставалось с секретом, которого backend не знает.
    public var telemetry: TelemetryEndpoint?
    public var engine: EngineInfo

    public init(epoch: UUID,
                generation: UInt64,
                desired: DesiredSummary,
                phase: TunnelPhase,
                telemetry: TelemetryEndpoint? = nil,
                engine: EngineInfo) {
        self.epoch = epoch
        self.generation = generation
        self.desired = desired
        self.phase = phase
        self.telemetry = telemetry
        self.engine = engine
    }
}

public struct TelemetryEndpoint: Equatable, Sendable, Codable {
    /// `127.0.0.1:9090` — движок решает, приложение не угадывает.
    public var address: String
    public var secret: String

    public init(address: String, secret: String) {
        self.address = address
        self.secret = secret
    }
}

/// Сведения о самом демоне — для диагностики и для окна настроек.
public struct EngineInfo: Equatable, Sendable, Codable {
    public var pid: Int32
    public var startedAt: Date
    public var protocolVersion: Int
    /// Версия backend'а, которым движок реально располагает. Приложение больше не
    /// проверяет конфиг своим бинарём: бинарь один, и знает о нём движок.
    public var backendVersion: String?

    public init(pid: Int32, startedAt: Date, protocolVersion: Int, backendVersion: String?) {
        self.pid = pid
        self.startedAt = startedAt
        self.protocolVersion = protocolVersion
        self.backendVersion = backendVersion
    }

    public var uptime: TimeInterval { Date().timeIntervalSince(startedAt) }
}
