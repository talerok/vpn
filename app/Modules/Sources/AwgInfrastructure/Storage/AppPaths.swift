import Foundation
import AwgProtocol

/// Пути, которыми пользуется приложение.
///
/// Заметно короче прежнего: конфиг с секретами, кеш rule-set'ов и pid-файл переехали
/// в root-only каталог движка. Приложению остались профили, правила и лог backend'а —
/// то, что оно действительно читает и пишет само.
public struct AppPaths: Sendable {

    public static let shared = AppPaths()

    /// `~/Library/Application Support/AwgRoute/`
    public let appSupport: URL
    /// `~/Library/Logs/AwgRoute/`
    public let logsDir: URL

    public init() {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AwgRoute", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        self.appSupport = support

        // Путь считается ровно так же, как его считает движок, и из той же
        // константы: он пишет лог в домашний каталог владельца, а читает приложение.
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(EngineProtocol.Paths.backendLogSubpath, isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        self.logsDir = logs
    }

    /// Каталог прошлых версий: `~/Library/Caches/AwgRoute/`.
    ///
    /// Туда до перехода на движок клался собранный конфиг — с распакованным
    /// приватным ключом. Ключ мог пережить обновление приложения и остаться лежать
    /// в домашнем каталоге пользователя навсегда, потому что удалять его стало
    /// некому. Убираем при первом запуске новой версии.
    public func removeLegacyCache() {
        let legacy = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AwgRoute", isDirectory: true)
        try? FileManager.default.removeItem(at: legacy)
    }

    public var profilesDir: URL { appSupport.appendingPathComponent("profiles", isDirectory: true) }
    public var rulesFile: URL { appSupport.appendingPathComponent("rules.json") }
    /// Лог backend'а: движок пишет его в домашний каталог владельца именно затем,
    /// чтобы приложение читало без прав root.
    public var backendLog: URL { logsDir.appendingPathComponent(EngineProtocol.Paths.backendLogName) }
}
