import Foundation
import AwgDomain
import AwgConfig

/// Профиль — JSON-файл в Application Support.
///
/// Секретов в файле нет: на их месте `Profile.secretPlaceholder`, настоящие значения
/// живут в `SecretStore`.
public struct FileProfileRepository: ProfileRepository {

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func load() throws -> ProfileLoad {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory,
                                                                 includingPropertiesForKeys: nil)) ?? []
        var profiles: [Profile] = []
        var unreadable: [UnreadableProfile] = []
        for url in urls where url.pathExtension == "json" {
            do {
                profiles.append(try Self.decoder.decode(Profile.self, from: try Data(contentsOf: url)))
            } catch {
                // Нечитаемый профиль возвращается наверх, а не пропадает молча:
                // раньше он просто исчезал из списка вместе со ссылкой на свои
                // секреты в Keychain, и пользователь видел «профилей нет» без
                // единого объяснения.
                unreadable.append(UnreadableProfile(fileName: url.lastPathComponent,
                                                    reason: Self.describe(error)))
            }
        }
        return ProfileLoad(profiles: profiles.sorted { $0.createdAt < $1.createdAt },
                           unreadable: unreadable)
    }

    public func save(_ profile: Profile) throws {
        let url = directory.appendingPathComponent("\(profile.id.uuidString).json")
        try Self.encoder.encode(profile).write(to: url, options: .atomic)
        // Секретов в профиле нет, но есть адреса, endpoint'ы и параметры обфускации —
        // не повод показывать это другим пользователям машины.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func delete(id: UUID) throws {
        let url = directory.appendingPathComponent("\(id.uuidString).json")
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { /* уже удалён извне */ }
    }

    private static func describe(_ error: Error) -> String {
        if case ProfileSchemaError.tooNew(let found, let supported) = error {
            return "schema v\(found), this build understands v\(supported)"
        }
        return "\(error)"
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Правила — один JSON-файл на всё приложение. Он же то, что пользователь правит
/// руками, поэтому формат не оборачиваем ничем своим.
public struct FileRulesRepository: RulesRepository {

    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    /// Нечитаемый файл при чтении не трогается: опечатка в ручной правке не должна
    /// стоить всех правил. Он остаётся как есть до первого сохранения, а причина
    /// уходит в `unreadable` — редактор её показывает.
    public func load() -> RulesLoad {
        guard let data = try? Data(contentsOf: file) else { return RulesLoad(rules: .empty) }
        do {
            return RulesLoad(rules: try JSONDecoder().decode(RoutingRules.self, from: data))
        } catch {
            return RulesLoad(rules: .empty, unreadable: Self.describe(error))
        }
    }

    /// Место и суть ошибки. Текст `DecodingError` по умолчанию — дамп структуры
    /// контекста, по которому опечатку в файле не найти.
    static func describe(_ error: Error) -> String {
        let context: DecodingError.Context
        switch error as? DecodingError {
        case .dataCorrupted(let c)?, .keyNotFound(_, let c)?, .typeMismatch(_, let c)?, .valueNotFound(_, let c)?:
            context = c
        default:
            return "\(error)"
        }
        let path = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }
            .joined(separator: ".")
        return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
    }

    public func save(_ rules: RoutingRules) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        try encoder.encode(rules).write(to: file, options: .atomic)
    }
}
