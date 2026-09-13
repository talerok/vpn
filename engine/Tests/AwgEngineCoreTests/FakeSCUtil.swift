import Foundation
@testable import AwgEngineCore

/// Подделка `scutil` с состоянием.
///
/// Моделирует динамическое хранилище: `show`, `d.init`/`d.add`/`set`, `remove`.
///
/// Появилась потому, что прежняя подделка отвечала заранее заданными строками и
/// изображала отказ кодом возврата 1 — значением, которого настоящий `scutil`
/// не производит. Живая утилита печатает «Permission denied» в stdout и
/// завершается с **нулём** (снято запуском 2026-09-12, см. CLAUDE.md). Из-за
/// этого каждая ветка обработки отказа в `SystemDNS` была недостижима в бою, а
/// тесты проверяли мир, которого нет.
final class FakeSCUtil: CommandRunning, @unchecked Sendable {

    struct Entry: Equatable {
        var servers: [String] = []
        var domains: [String] = []
        /// Прочие ключи словаря DNS: массивы и одиночные значения.
        var other: [String: [String]] = [:]
    }

    private let lock = NSLock()
    private var store: [String: Entry] = [:]
    private var _invocations: [String] = []

    var primaryIPv4: String? = "SVC-A"
    var primaryIPv6: String?
    /// Ключи, запись в которые система отклоняет — как она это и делает:
    /// сообщение в stdout, код возврата ноль.
    var refusedKeys: Set<String> = []
    /// Ключи, на которых `configd` подвисает.
    var timeoutKeys: Set<String> = []

    var scripts: [String] { lock.withLock { _invocations } }

    func entry(_ serviceID: String) -> Entry? {
        lock.withLock { store["Setup:/Network/Service/\(serviceID)/DNS"] }
    }

    func seed(_ serviceID: String, _ entry: Entry) {
        lock.withLock { store["Setup:/Network/Service/\(serviceID)/DNS"] = entry }
    }

    func run(_ executable: String, arguments: [String], input: String?,
             timeout: Duration) async -> CommandOutcome {
        guard executable.hasSuffix("scutil") else { return .success() }
        let script = input ?? ""
        lock.withLock { _invocations.append(script) }

        if let key = Self.targetKey(of: script), timeoutKeys.contains(key) {
            return CommandOutcome(status: -1, output: "", timedOut: true)
        }
        return lock.withLock { execute(script) }
    }

    // MARK: - Разбор скрипта

    private func execute(_ script: String) -> CommandOutcome {
        let lines = script.split(separator: "\n").map(String.init)

        if let show = lines.first(where: { $0.hasPrefix("show ") }) {
            let key = String(show.dropFirst("show ".count)).trimmingCharacters(in: .whitespaces)
            return CommandOutcome(status: 0, output: rendered(key), timedOut: false)
        }
        if let remove = lines.first(where: { $0.hasPrefix("remove ") }) {
            let key = String(remove.dropFirst("remove ".count)).trimmingCharacters(in: .whitespaces)
            guard !refusedKeys.contains(key) else { return .denied }
            store[key] = nil
            return .success()
        }
        if let set = lines.first(where: { $0.hasPrefix("set ") }) {
            let key = String(set.dropFirst("set ".count)).trimmingCharacters(in: .whitespaces)
            guard !refusedKeys.contains(key) else { return .denied }
            var entry = Entry()
            for line in lines where line.hasPrefix("d.add ") {
                let parts = line.split(separator: " ").map(String.init)
                guard parts.count >= 3 else { continue }
                let values = Array(parts.dropFirst(3))
                switch parts[1] {
                case "ServerAddresses": entry.servers = values
                case "SearchDomains":   entry.domains = values
                default:
                    // Прочие ключи словаря: их движок обязан пронести через подмену
                    // и вернуть при откате.
                    entry.other[parts[1]] = parts[2] == "*" ? values : [parts[2]]
                }
            }
            store[key] = entry
            return .success()
        }
        return .success()
    }

    private func rendered(_ key: String) -> String {
        if key == "State:/Network/Global/IPv4" {
            guard let service = primaryIPv4 else { return "  No such key\n" }
            return "<dictionary> {\n  PrimaryInterface : en0\n  PrimaryService : \(service)\n}\n"
        }
        if key == "State:/Network/Global/IPv6" {
            guard let service = primaryIPv6 else { return "  No such key\n" }
            return "<dictionary> {\n  PrimaryService : \(service)\n}\n"
        }
        guard let entry = store[key] else { return "  No such key\n" }
        var text = "<dictionary> {\n"
        if !entry.servers.isEmpty {
            text += "  ServerAddresses : <array> {\n"
            for (index, value) in entry.servers.enumerated() { text += "    \(index) : \(value)\n" }
            text += "  }\n"
        }
        if !entry.domains.isEmpty {
            text += "  SearchDomains : <array> {\n"
            for (index, value) in entry.domains.enumerated() { text += "    \(index) : \(value)\n" }
            text += "  }\n"
        }
        // Живой scutil печатает одиночные значения строкой «Ключ : значение», а
        // массивы — блоком. Модель обязана уметь обе формы: иначе разбор проверялся
        // бы только на той, которую сам же и породил.
        for key in entry.other.keys.sorted() {
            let values = entry.other[key] ?? []
            if values.count == 1 {
                text += "  \(key) : \(values[0])\n"
            } else {
                text += "  \(key) : <array> {\n"
                for (index, value) in values.enumerated() { text += "    \(index) : \(value)\n" }
                text += "  }\n"
            }
        }
        text += "}\n"
        return text
    }

    private static func targetKey(of script: String) -> String? {
        for line in script.split(separator: "\n") {
            for verb in ["show ", "set ", "remove "] where line.hasPrefix(verb) {
                return String(line.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}

private extension CommandOutcome {
    /// Так выглядит отказ живого `scutil`: объяснение в stdout, код возврата ноль.
    static var denied: CommandOutcome {
        CommandOutcome(status: 0, output: "  Permission denied\n", timedOut: false)
    }
}
