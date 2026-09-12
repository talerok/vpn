import Foundation
import AwgDomain

/// Настройки поверх `UserDefaults`.
///
/// Порт, а не обращение к `UserDefaults.standard` из слоя представления. Разделение
/// слоёв проверяет компилятор через граф модулей, но `UserDefaults.standard` и
/// `Bundle.main` лежат в Foundation, которую импортируют все, — и на них проверка
/// заканчивалась. Два места в интерфейсе так и лезли на диск в обход правила.
public struct UserDefaultsPreferences: Preferences {

    /// `UserDefaults` потокобезопасен, но не помечен `Sendable`.
    private nonisolated(unsafe) let defaults: UserDefaults

    private enum Key {
        static let activeProfile = "dev.awgroute.activeProfileID"
        static let installDeclined = "dev.awgroute.engineInstallDeclined"
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func activeProfileID() -> UUID? {
        defaults.string(forKey: Key.activeProfile).flatMap(UUID.init(uuidString:))
    }

    public func setActiveProfileID(_ id: UUID?) {
        defaults.set(id?.uuidString, forKey: Key.activeProfile)
    }

    public func engineInstallDeclined() -> Bool {
        defaults.bool(forKey: Key.installDeclined)
    }

    public func setEngineInstallDeclined(_ value: Bool) {
        defaults.set(value, forKey: Key.installDeclined)
    }
}

/// Готовые наборы правил из ресурсов приложения.
///
/// Читаются один раз при сборке зависимостей: слой представления получает текст,
/// а не путь к бандлу.
public struct BundledPresetCatalog: PresetCatalog {

    private let bundle: Bundle

    private static let known: [(id: String, name: String)] = [
        ("empty", "Empty"),
        ("ru-routing", "RU routing"),
        ("ad-blocking", "Ad blocking"),
        ("full-clash-style", "Full Clash-style"),
    ]

    public init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    public func presets() -> [RulesPreset] {
        Self.known.compactMap { entry in
            guard let url = bundle.url(forResource: entry.id, withExtension: "json",
                                       subdirectory: "rule-presets")
                    ?? bundle.url(forResource: entry.id, withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let rules = try? JSONDecoder().decode(RoutingRules.self, from: data)
            else { return nil }
            return RulesPreset(id: entry.id, name: entry.name, rules: rules)
        }
    }
}
