import Foundation

/// Сохранённый VPN-профиль.
///
/// Сущность домена: не знает, где и как хранится. Тем, что профиль лежит файлом в
/// Application Support, а секреты — в Keychain, занимается адаптер `ProfileRepository`.
///
/// **Секреты в профиле не хранятся.** `config.interface.privateKey` и
/// `config.peers[].presharedKey` содержат `Profile.secretPlaceholder`, а настоящие
/// значения живут в `SecretStore`.
public struct Profile: Identifiable, Equatable, Codable, Sendable {

    /// Версия схемы файла профиля.
    ///
    /// Заведена до первой миграции, а не после. Прошлый раз обратную совместимость
    /// пришлось встраивать в декодер отдельного поля (`AwgRange` умеет читать и число,
    /// и строку) — это работает ровно один раз и не масштабируется. С явной версией
    /// миграция становится одним понятным местом, а не набором `try?` по декодерам.
    public static let currentSchemaVersion = 1

    public private(set) var schemaVersion: Int
    public let id: UUID
    public var name: String
    public var notes: String
    public let createdAt: Date
    /// Полный AwgConfig с подставленными вместо секретов плейсхолдерами.
    public var config: AwgConfig

    public init(id: UUID, name: String, notes: String = "", createdAt: Date, config: AwgConfig) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.name = name
        self.notes = notes
        self.createdAt = createdAt
        self.config = config
    }

    /// Профили, записанные до появления версии, читаются как версия 0 и молча
    /// поднимаются до текущей. Отсутствие поля — это не ошибка данных, а известный
    /// возраст файла.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.config = try c.decode(AwgConfig.self, forKey: .config)
        guard schemaVersion <= Self.currentSchemaVersion else {
            throw ProfileSchemaError.tooNew(found: schemaVersion, supported: Self.currentSchemaVersion)
        }
        self.schemaVersion = Self.currentSchemaVersion
    }

    /// Значение-заглушка на месте секрета: «настоящее лежит в SecretStore».
    /// Часть контракта домена, а не деталь хранилища: по нему `MaterializeProfile`
    /// понимает, что нужно сходить за секретом.
    public static let secretPlaceholder = "<keychain-ref>"

    /// Маскированный приватный ключ, либо nil — если настоящий лежит в Keychain.
    ///
    /// nil, а не готовая фраза: домен не знает языка интерфейса. Раньше здесь
    /// возвращалась английская строка «(stored in Keychain)», и локализация упёрлась
    /// бы в необходимость переводить сущность.
    public var maskedPrivateKey: String? {
        let pk = config.interface.privateKey
        if pk.isEmpty || pk == Self.secretPlaceholder { return nil }
        return Self.mask(pk)
    }

    public static func mask(_ s: String) -> String {
        guard s.count > 10 else { return String(repeating: "•", count: max(s.count, 4)) }
        return "\(s.prefix(4))…\(s.suffix(4))"
    }
}

/// Файл профиля новее, чем понимает эта сборка. Отдельная ошибка, потому что ответ
/// пользователю здесь единственно возможный — обновить приложение, а не чинить файл.
public enum ProfileSchemaError: Error, Equatable, Sendable {
    case tooNew(found: Int, supported: Int)
}
