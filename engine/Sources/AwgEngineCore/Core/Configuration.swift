import Foundation
import AwgProtocol

/// Всё, что движок знает о своём окружении.
///
/// Инжектируется, а не читается из глобальных констант. Раньше адаптеры лезли прямо
/// в `EngineProtocol.Paths` и в `Logger.shared`, поэтому запустить движок иначе как
/// от root в реальной системе было нельзя — и он не был покрыт ни одним тестом.
/// Ровно тот компонент, который владеет процессом от root, системным DNS и
/// приватным ключом.
struct EngineConfiguration: Sendable {

    // ── владелец ──
    /// Единственный пользователь, которому движок подчиняется. Проверяется на каждом
    /// соединении: демон один на машину, а сеанс — пользовательский.
    var ownerUID: uid_t
    var ownerUser: String
    /// Настоящий домашний каталог из passwd. Склейка `/Users/<имя>` врёт для сетевых
    /// и переименованных учёток — лог тогда уезжал в несуществующий путь.
    var ownerHome: String

    // ── пути ──
    var backendBinary: String
    var stateDir: String
    var activeConfig: String
    var dnsBackup: String
    var backendCache: String
    var pidFile: String
    var backendLog: String

    // ── параметры backend'а ──
    var clashListen: String

    // ── тайминги ──
    /// Как часто сверять реальность с ожиданием. Backend может умереть сам.
    var watchdogInterval: Duration
    /// Сколько ждать после SIGTERM, прежде чем послать SIGKILL.
    var terminationGrace: Duration
    /// Сколько ждать, пока backend поднимется настолько, чтобы считаться живым.
    var startupSettle: Duration
    var backoff: BackoffPolicy

    static func production(ownerUID: uid_t, ownerUser: String, ownerHome: String) -> Self {
        EngineConfiguration(
            ownerUID: ownerUID,
            ownerUser: ownerUser,
            ownerHome: ownerHome,
            backendBinary: EngineProtocol.Names.installedBackend,
            stateDir: EngineProtocol.Paths.stateDir,
            activeConfig: EngineProtocol.Paths.activeConfig,
            dnsBackup: EngineProtocol.Paths.dnsBackup,
            backendCache: EngineProtocol.Paths.backendCache,
            pidFile: EngineProtocol.Paths.pidFile,
            backendLog: EngineProtocol.Paths.backendLog(home: ownerHome),
            clashListen: "127.0.0.1:9090",
            watchdogInterval: .seconds(3),
            terminationGrace: .seconds(5),
            startupSettle: .milliseconds(300),
            backoff: .default
        )
    }
}

/// Пауза перед следующей попыткой.
///
/// Демон не сдаётся: пока пользователь хочет быть подключённым, попытки продолжаются
/// с ограниченным сверху интервалом. Раньше их было ровно три, после чего туннель
/// оставался лежать до ручного вмешательства — а восстановление сети после долгого
/// оффлайна как раз и наступает позже третьей попытки.
struct BackoffPolicy: Equatable, Sendable {
    var initial: Duration
    var multiplier: Double
    var maximum: Duration

    static let `default` = BackoffPolicy(initial: .seconds(2), multiplier: 2, maximum: .seconds(60))

    /// `attempt` считается с 1.
    func delay(attempt: Int) -> Duration {
        let factor = pow(multiplier, Double(max(attempt, 1) - 1))
        return .seconds(min(initial.inSeconds * factor, maximum.inSeconds))
    }
}

extension Duration {
    /// Дробные секунды. `components.seconds` их отбрасывает, а паузы меньше секунды
    /// нужны и в тестах, и при первой попытке переподключения.
    var inSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
