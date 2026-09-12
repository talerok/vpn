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

    /// Читает правила, переводя файл старого формата на месте.
    ///
    /// Перевод одноразовый: результат тут же записывается обратно, поэтому дальше
    /// работает только новый путь. Потери перевода видит `migrate`, а не тишина —
    /// стор показывает их пользователю.
    public func load() -> RulesLoad {
        guard let data = try? Data(contentsOf: file) else { return RulesLoad(rules: .empty) }
        if let typed = try? JSONDecoder().decode(RoutingRules.self, from: data) {
            return RulesLoad(rules: typed)
        }
        let result = LegacyRulesImport.convert(String(decoding: data, as: UTF8.self))
        // Старый файл сохраняем рядом: перевод неполон ровно настолько, насколько
        // сообщает `warnings`, и пользователю может понадобиться посмотреть исходник.
        try? data.write(to: file.appendingPathExtension("legacy"), options: .atomic)
        try? save(result.rules)
        return RulesLoad(rules: result.rules, migrationNotes: result.warnings)
    }

    public func save(_ rules: RoutingRules) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        try encoder.encode(rules).write(to: file, options: .atomic)
    }
}
