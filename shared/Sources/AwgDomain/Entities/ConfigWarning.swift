import Foundation

/// Что парсер `.conf` счёл нужным сообщить пользователю.
///
/// Типы, а не готовые фразы. Раньше это был `[String]` с русско-английским текстом
/// прямо в парсере: перевести такое нельзя, а проверить в тесте можно только
/// сравнением строк, которое ломается от любой правки формулировки.
public enum ConfigWarning: Equatable, Sendable {
    /// Параметр известен клиенту AmneziaVPN, но backend его не поддерживает
    /// (`J1`-`J3`, `Itime` из старых конфигов) — он просто выброшен.
    case unsupportedParameter(key: String, value: String)
    case unknownKey(section: ConfigSection, key: String)
    /// Значение задано диапазоном, а backend ждёт для этого параметра скаляр.
    /// Взята середина интервала — детерминированно, иначе один и тот же `.conf`
    /// давал бы разные профили.
    case rangeCollapsed(key: String, raw: String, used: String)
    /// В `I1`-`I5` встретился тег обфускации, которого backend не знает.
    case unknownObfuscationTag(key: String, tag: String, supported: [String])
    /// `HeaderProtectionKey` требует `S1`-`S4` не меньше `minimum`, иначе backend
    /// откажется стартовать. Ловится при импорте, а не FATAL'ом в логе через минуту.
    case headerProtectionNeedsLargerS(offending: [ObfuscationSize], minimum: Int)
}

public enum ConfigSection: String, Equatable, Sendable, Codable {
    case interface
    case peer
}

public struct ObfuscationSize: Equatable, Sendable {
    public var name: String
    public var value: Int

    public init(name: String, value: Int) {
        self.name = name
        self.value = value
    }
}
