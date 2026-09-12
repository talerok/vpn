import Foundation

// Порты — единственный способ, которым домен дотягивается наружу. Все зависимости
// направлены сюда, внутрь: адаптеры знают о домене, домен об адаптерах — нет.
//
// Портов стало заметно меньше, чем было. Причина в том, что приложение перестало
// управлять туннелем пошагово: сеть, сон, повторные попытки, рендеринг конфига и
// его проверка переехали в движок, который и владеет результатом. Приложению
// остались профили, секреты, правила и наблюдение.

// MARK: - Движок

/// Сеанс связи с движком.
///
/// Приложение задаёт ЖЕЛАЕМОЕ состояние и наблюдает снимки. Пошаговых команд
/// (`start`/`stop`/`restart`) здесь нет намеренно: они описывают действие, а не
/// цель, поэтому по ним нельзя понять, что должно быть после сбоя. Свести желаемое
/// с фактическим — работа движка; он единственный, кто переживает и сон, и
/// перезапуск приложения.
public protocol EngineSession: Sendable {
    /// Есть ли вообще с кем говорить. Дешёвая проверка без блокирующего ввода-вывода.
    var isReachable: Bool { get }

    /// Текущий снимок. Обычно достаточно потока, это — когда состояние нужно здесь и сейчас.
    func snapshot() async throws(EngineError) -> EngineSnapshot

    /// Задать желаемое состояние. Возвращается снимок сразу после принятия команды:
    /// применение асинхронно, его ход виден в потоке. Поэтому у вызова нет длинных
    /// таймаутов — ждать нечего.
    @discardableResult
    func setDesired(_ desired: DesiredTunnelState) async throws(EngineError) -> EngineSnapshot

    /// Признать подхваченный туннель собранным из этой спеки — если это правда.
    ///
    /// При несовпадении не меняет ничего и бросает `.rejected(.doesNotMatchRunningTunnel)`.
    /// Обычный заказ в этом месте снёс бы чужой работающий туннель.
    @discardableResult
    func claim(_ spec: TunnelSpec) async throws(EngineError) -> EngineSnapshot

    /// Поток снимков. Первым приходит текущий, дальше — каждое изменение.
    ///
    /// `nil` означает потерю связи: состояние туннеля с этого момента НЕИЗВЕСТНО.
    /// Это не то же самое, что «туннель снят», и путать их нельзя — снимок,
    /// переживший исчезновение движка, давал экран с «Connected (pid 812)» и
    /// «движок не установлен» одновременно.
    ///
    /// Поток не завершается: клиент переподключается сам.
    func snapshots() -> AsyncStream<EngineSnapshot?>
}

/// Отказ при обращении к движку: либо не дозвонились, либо он отказал по существу.
///
/// Два случая различаются намеренно: «движка нет» лечится установкой, «движок
/// отверг конфиг» — правкой профиля, и путать их в UI нельзя.
public enum EngineError: Error, Equatable, Sendable {
    case notInstalled
    case unreachable(detail: String)
    /// Ответ не разобрался — почти всегда несовпадение версий сборок.
    case malformedResponse(detail: String)
    case rejected(EngineFault)
}

/// Установка и удаление привилегированного движка.
///
/// Отдельно от `EngineSession`: говорить с движком и ставить его — разные права,
/// разная цена и разные состояния отказа.
public protocol EngineLifecycle: Sendable {
    var isInstalled: Bool { get }
    /// Установленный движок отличается от того, что лежит в бандле приложения.
    /// После обновления .app это единственный признак, по которому видно, что демон
    /// отстал: сам он о своей устарелости не знает.
    ///
    /// Асинхронно: сравнение читает файлы, и делать это на главном потоке при каждом
    /// открытии настроек — значит подвесить интерфейс на время чтения бинаря backend'а.
    func needsUpgrade() async -> Bool
    func install() async throws(EngineInstallError)
    func uninstall() async throws(EngineInstallError)
    /// Перезапустить зависший демон. Отдельно от переустановки: это разные операции
    /// с разной ценой, и туннель перезапуск переживает — движок подхватит его обратно.
    func restart() async throws(EngineInstallError)
}

public enum EngineInstallError: Error, Equatable, Sendable {
    case missingBundledResource(name: String)
    case cancelledByUser
    case privilegedCommandFailed(detail: String)
    case engineDidNotStart
}

// MARK: - Хранилища

public protocol ProfileRepository: Sendable {
    /// Возвращает и профили, и то, что прочитать не удалось: молча терять профиль
    /// вместе со ссылкой на его секреты в Keychain — худший вариант.
    func load() throws -> ProfileLoad
    func save(_ profile: Profile) throws
    func delete(id: UUID) throws
}

public struct ProfileLoad: Equatable, Sendable {
    public var profiles: [Profile]
    public var unreadable: [UnreadableProfile]

    public init(profiles: [Profile], unreadable: [UnreadableProfile] = []) {
        self.profiles = profiles
        self.unreadable = unreadable
    }
}

public struct UnreadableProfile: Equatable, Sendable {
    public var fileName: String
    public var reason: String

    public init(fileName: String, reason: String) {
        self.fileName = fileName
        self.reason = reason
    }
}

/// Секреты профиля. Отдельно от `ProfileRepository`, потому что у них разные
/// требования к хранению: профиль — обычный файл, секрет — Keychain.
public protocol SecretStore: Sendable {
    func privateKey(profileID: UUID) throws -> String?
    func setPrivateKey(_ value: String, profileID: UUID) throws
    func presharedKey(profileID: UUID, peerIndex: Int) throws -> String?
    func setPresharedKey(_ value: String, profileID: UUID, peerIndex: Int) throws
    func deleteAll(profileID: UUID, peerCount: Int)
}

public protocol RulesRepository: Sendable {
    func load() -> RulesLoad
    func save(_ rules: RoutingRules) throws
}

/// Настройки пользователя. Порт, а не `UserDefaults` напрямую: иначе слой
/// представления снова начинает знать про хранилище, и заявленное разделение
/// перестаёт быть проверяемым — компилятор `UserDefaults.standard` не видит,
/// он лежит в Foundation, которую импортируют все.
public protocol Preferences: Sendable {
    func activeProfileID() -> UUID?
    func setActiveProfileID(_ id: UUID?)
    /// Пользователь однажды отказался от установки движка — больше не предлагаем сами.
    func engineInstallDeclined() -> Bool
    func setEngineInstallDeclined(_ value: Bool)
}

// MARK: - Конфиги и правила

/// Разбор `.conf`-файла AmneziaWG.
public protocol ConfigParsing: Sendable {
    func parse(_ text: String) throws -> ParsedConfig
}

public struct ParsedConfig: Equatable, Sendable {
    public var config: AwgConfig
    /// Что парсер счёл нужным сообщить: неподдерживаемые параметры и подозрительные
    /// значения. Без них часть `.conf` терялась бы молча.
    public var warnings: [ConfigWarning]

    public init(config: AwgConfig, warnings: [ConfigWarning]) {
        self.config = config
        self.warnings = warnings
    }
}

/// Проверка пользовательских правил для редактора.
///
/// Та же самая проверка выполняется движком перед применением — здесь она нужна
/// только чтобы подсветить ошибку сразу, не дожидаясь отказа. Доверять этой стороне
/// нельзя: она за границей привилегий.
public protocol RulesValidating: Sendable {
    func validate(_ rules: RoutingRules) -> RulesValidation
}

public enum RulesValidation: Equatable, Sendable {
    case ok
    case rejected(SpecRejection)

    public var isValid: Bool { self == .ok }
}

/// Готовые наборы правил, поставляемые с приложением.
///
/// Порт, потому что иначе слой представления лезет в `Bundle.main` — то есть на
/// диск, чего он делать не должен.
public protocol PresetCatalog: Sendable {
    func presets() -> [RulesPreset]
}

/// Прочитанные правила вместе с тем, что потерялось при переводе старого файла.
///
/// Отдельный тип, потому что перевод бывает неполным, и «молча выбросил чужие
/// правила» — худшее из возможных поведений: пользователь узнаёт об этом трафиком,
/// ушедшим не туда.
public struct RulesLoad: Equatable, Sendable {
    public var rules: RoutingRules
    public var migrationNotes: [String]

    public init(rules: RoutingRules, migrationNotes: [String] = []) {
        self.rules = rules
        self.migrationNotes = migrationNotes
    }
}

public struct RulesPreset: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var rules: RoutingRules

    public init(id: String, name: String, rules: RoutingRules) {
        self.id = id
        self.name = name
        self.rules = rules
    }
}

// MARK: - Наблюдение

/// Источник строк лога backend'а для UI.
///
/// Следование за файлом и разовое чтение хвоста разделены намеренно: следить имеет
/// смысл только пока backend пишет, а показать историю прошлой сессии нужно и при
/// выключенном туннеле.
public protocol LogSource: Sendable {
    /// Поток новых строк. Завершается при отмене задачи-потребителя.
    func follow() -> AsyncStream<String>
    /// Разовый снимок хвоста — история без подписки.
    func recentTail() -> [String]
}

/// Внешний адрес — единственный признак того, что трафик и правда идёт туннелем.
///
/// Управляющий API backend'а (`clash_api`) отсюда убран вместе со счётчиком
/// трафика: интерфейс на loopback показывал адреса назначения всего трафика и
/// позволял менять роутинг, а держался на токене, ездившем в снимке состояния.
/// Внешний адрес к нему отношения не имеет — это обычный https-запрос наружу.
public protocol PublicAddressSource: Sendable {
    func externalIP() async -> String?
}
