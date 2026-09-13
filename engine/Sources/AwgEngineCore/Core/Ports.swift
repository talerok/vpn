import Foundation
import AwgDomain

// Порты движка. Швы, по которым он проверяется без root, без сети и без реального
// backend'а. Раньше их не было вовсе: адаптеры создавались прямо в `main.swift`,
// читали глобальные константы и звали `Logger.shared`, поэтому единственным
// способом проверить логику была установка демона в систему.

/// Процесс backend'а.
protocol BackendRunning: Sendable {
    /// Подхватить процесс, переживший перезапуск движка.
    func adoptExisting() async
    func poll() async -> BackendState
    /// Проверить конфиг, не запуская туннель. Возвращает объяснение отказа либо nil.
    ///
    /// Проверяет ТОТ ЖЕ бинарь, который потом и запустится. Раньше конфиг проверяло
    /// приложение своей копией backend'а и от имени пользователя, а запускал движок
    /// другую и от root — расхождение версий давало «проверка прошла, запуск упал».
    func check(configPath: String) async -> String?
    func start(configPath: String) async throws(EngineFault) -> Int32
    func stop() async
    /// Версия backend'а — для диагностики в UI.
    func version() async -> String?
    /// Последняя строка FATAL из лога: причина падения вместо абстрактного «завершился».
    func lastFatalLine() async -> String?
}

enum BackendState: Equatable, Sendable {
    case notStarted
    case running(pid: Int32)
    /// Статус nil, если процесс не наш ребёнок (движок перезапускался).
    case exited(status: Int32?)
}

/// Системный DNS.
protocol SystemDNSControlling: Sendable {
    func apply(servers: [String]) async throws(EngineFault)
    /// Не сменился ли primary-сервис под уже применённым override'ом.
    ///
    /// Wi-Fi → Ethernet на живом туннеле сверку не запускает: путь как был
    /// пригоден, так и остался, а перенос override'а умеет только `apply`. Итог —
    /// наш DNS остаётся на сервисе, который больше не primary, новый primary
    /// резолвит через провайдера, и ни туннель, ни интерфейс об этом не сообщают.
    func primaryServiceChanged() async -> Bool
    func restore() async
    /// Снять «осиротевший» override, оставшийся от прошлого запуска без живого backend'а.
    func cleanupOrphan(backendIsAlive: Bool) async
}

/// Где живёт конфиг backend'а, пока работает туннель.
///
/// Сегодня — файл в root-only каталоге, существующий ровно столько, сколько работает
/// туннель. Когда движку понадобится поднимать туннель самостоятельно (после
/// перезагрузки, до входа пользователя), появится реализация поверх System keychain,
/// и цикл сверки при этом не изменится.
protocol ConfigVault: Sendable {
    func store(_ config: Data) throws(EngineFault) -> String
    /// Что лежит сейчас. Файл переживает перезапуск демона вместе с процессом
    /// backend'а, и это единственный способ узнать, ЧТО именно работает после
    /// подхвата: желаемое состояние перезапуск не пережило.
    func stored() -> Data?
    func discard()
}

/// Запуск внешней команды.
///
/// Порт, потому что вся логика системного DNS — это разговор со `scutil`, и без
/// этого шва её нельзя проверить, не будучи root и не ломая машину, на которой
/// идут тесты. Именно в ней жили самые дорогие ошибки.
protocol CommandRunning: Sendable {
    func run(_ executable: String,
             arguments: [String],
             input: String?,
             timeout: Duration) async -> CommandOutcome
}

struct CommandOutcome: Equatable, Sendable {
    var status: Int32
    var output: String
    var timedOut: Bool

    static func success(_ output: String = "") -> Self {
        CommandOutcome(status: 0, output: output, timedOut: false)
    }
}

/// Состояние сетевого пути.
protocol NetworkObserving: Sendable {
    /// true — путь пригоден, false — потерян.
    func pathUpdates() -> AsyncStream<Bool>
}

/// Засыпание и пробуждение машины.
protocol PowerObserving: Sendable {
    func events() -> AsyncStream<PowerEvent>
}

enum PowerEvent: Sendable {
    /// Система собирается уснуть и БУДЕТ ЖДАТЬ вызова `acknowledge`.
    ///
    /// Это существенно: остановка backend'а занимает секунды, и без подтверждения
    /// машина засыпала в середине. Приложение раньше решало это ассершном на три
    /// секунды, которых не хватало.
    case willSleep(acknowledge: @Sendable () -> Void)
    case didWake
}

/// Куда движок сообщает о смене состояния.
///
/// Реализуется транспортом, и от него требуется одно: НЕ БЛОКИРОВАТЬ. Раньше
/// рассылка шла блокирующей записью в сокет прямо под замком, владеющим состоянием
/// туннеля, — один не читающий подписчик останавливал весь демон.
protocol SnapshotSink: Sendable {
    func publish(_ snapshot: EngineSnapshot)
    /// Строки, напечатанные backend'ом.
    func publish(log lines: [String])
}
