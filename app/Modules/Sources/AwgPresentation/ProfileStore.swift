import Foundation
import AwgDomain

/// Коллекция профилей для интерфейса.
///
/// Тонкая обёртка над репозиторием и сценариями: работа с диском и Keychain — в
/// адаптерах, здесь только наблюдаемое состояние и выбранный профиль.
@MainActor
public final class ProfileStore: ObservableObject {

    @Published public private(set) var profiles: [Profile] = []
    /// Файлы, которые прочитать не удалось. Показываются пользователю: молча терять
    /// профиль вместе со ссылкой на его секреты в Keychain — худший вариант.
    @Published public private(set) var unreadable: [UnreadableProfile] = []
    /// Предупреждения последнего импорта: неподдерживаемые параметры и подозрительные
    /// значения. Иначе часть `.conf` теряется молча.
    @Published public private(set) var lastImportWarnings: [ConfigWarning] = []
    @Published public var activeID: UUID? {
        didSet {
            guard oldValue != activeID else { return }
            preferences.setActiveProfileID(activeID)
        }
    }

    private let repository: ProfileRepository
    private let importProfile: ImportProfile
    private let deleteProfile: DeleteProfile
    private let preferences: Preferences

    public init(repository: ProfileRepository,
                importProfile: ImportProfile,
                deleteProfile: DeleteProfile,
                preferences: Preferences) {
        self.repository = repository
        self.importProfile = importProfile
        self.deleteProfile = deleteProfile
        self.preferences = preferences
        self.activeID = preferences.activeProfileID()
        reload()
    }

    public var activeProfile: Profile? {
        guard let activeID else { return nil }
        return profiles.first { $0.id == activeID }
    }

    public func reload() {
        let loaded = (try? repository.load()) ?? ProfileLoad(profiles: [])
        profiles = loaded.profiles
        unreadable = loaded.unreadable
        if let id = activeID, !profiles.contains(where: { $0.id == id }) { activeID = nil }
    }

    /// Импорт `.conf`. Разбор, раскладка секретов и откат при сбое — в сценарии;
    /// здесь только чтение файла и обновление наблюдаемого состояния.
    @discardableResult
    public func importConf(at url: URL, name: String? = nil) throws -> Profile {
        let text = try String(contentsOf: url, encoding: .utf8)
        let result = try importProfile(
            confText: text,
            name: name ?? url.deletingPathExtension().lastPathComponent)
        lastImportWarnings = result.warnings
        reload()
        return result.profile
    }

    public func delete(_ profile: Profile) throws {
        try deleteProfile(profile)
        if activeID == profile.id { activeID = nil }
        reload()
    }
}
