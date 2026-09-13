import Foundation
import Darwin
import AwgDomain

/// Подмена системного DNS на резолверы из активного профиля.
///
/// Зачем: чтобы приложения macOS шли через DNS туннеля, а не провайдера, и чтобы
/// Private Relay сам выключался при «нестандартном» резолвере, а не подменял ответы
/// своими edge-точками.
///
/// Пишем в `Setup:`-пространство, а не в `State:`. На современной macOS DHCP-клиент
/// периодически перезаписывает `State:/.../DNS` ответом сервера (TTL порядка минуты),
/// и override тихо протухал — со стороны это выглядело как «опять всё виснет».
/// `Setup:` DHCP-клиент не трогает, а `scutil set` без `commit` остаётся
/// runtime-only: после перезагрузки вернутся настройки из системных параметров.
///
/// Актор, потому что состояние здесь общее (файл резервной копии плюс записи в
/// scutil) и его трогают и цикл сверки, и подхват при старте. Гонка `apply`/`restore`
/// рвала инвариант: apply прочитал резерв, restore его удалил — override применён,
/// восстановить нечем, и DNS остаётся подменённым до перезагрузки.
actor SystemDNS: SystemDNSControlling {

    private static let scutil = "/usr/sbin/scutil"
    private static let commandTimeout = Duration.seconds(10)

    private let backupPath: String
    private let runner: CommandRunning
    private let log: Logging

    init(backupPath: String, runner: CommandRunning, log: Logging) {
        self.backupPath = backupPath
        self.runner = runner
        self.log = log
    }

    /// Состояние до подмены: восстанавливать конкретный набор серверов или удалять
    /// запись целиком (её не было — DNS приходил от DHCP).
    enum OriginalState: Codable, Equatable, Sendable {
        case noOverride
        case hadServers([String])
    }

    struct Backup: Codable, Equatable, Sendable {
        var serviceID: String
        var original: OriginalState
        /// Домены поиска из того же словаря. Восстанавливаются вместе с серверами:
        /// раньше сохранялись только адреса, и настроенные пользователем домены
        /// пропадали после первого же отключения.
        var searchDomains: [String]?
        /// Всё прочее из того же словаря: `SupplementalMatchDomains`, `SearchOrder`,
        /// `ServerPort` и что там ещё окажется.
        ///
        /// `d.init` собирает словарь с нуля, поэтому незаписанное исчезает. Раньше
        /// сохранялись только серверы и домены, и остальные ключи пропадали при
        /// первом же подключении, не возвращаясь и при откате. Ровно тот дефект,
        /// который однажды уже чинили для доменов поиска, — на оставшихся ключах.
        var preserved: [Preserved] = []
    }

    /// Ключ словаря DNS, который мы не трогаем, но обязаны сохранить.
    struct Preserved: Codable, Equatable, Sendable {
        var key: String
        var values: [String]
        /// Массив (`<array> { … }`) или одиночное значение.
        var isArray: Bool
    }

    /// Сменился ли primary-сервис с момента подмены.
    ///
    /// Дешёвая проверка: одно чтение глобального состояния. Гоняется сторожем,
    /// поэтому дороже быть не должна.
    func primaryServiceChanged() async -> Bool {
        guard let backup = readBackup() else { return false }
        guard let current = await primaryServiceID() else { return false }
        return current != backup.serviceID
    }

    // MARK: - Применение

    func apply(servers: [String]) async throws(EngineFault) {
        let validated = servers.filter(Self.isValidAddress)
        guard !validated.isEmpty else {
            throw .dnsOverrideFailed(detail: "no valid IPv4/IPv6 addresses among \(servers)")
        }
        guard let serviceID = await primaryServiceID() else {
            throw .dnsOverrideFailed(detail: "no primary network service in scutil global state")
        }

        let original: OriginalState
        var searchDomains: [String]?
        var preserved: [Preserved] = []
        if let existing = readBackup() {
            if existing.serviceID == serviceID {
                // Тот же primary — исходное состояние оставляем как есть, чтобы
                // повторный apply не запомнил как «исходные» наши же значения.
                original = existing.original
                searchDomains = existing.searchDomains
                preserved = existing.preserved
            } else {
                // Сменился primary (Wi-Fi → Ethernet): сначала откатываем override
                // на прежнем сервисе, иначе он застрянет там до перезагрузки.
                log.info("primary service changed \(existing.serviceID) → \(serviceID), restoring the old one")
                guard await restoreOnService(existing.serviceID,
                                             original: existing.original,
                                             searchDomains: existing.searchDomains,
                                             preserved: existing.preserved) else {
                    // Резерв НЕ перезаписываем идентификатором нового сервиса:
                    // иначе на прежнем интерфейсе остаётся наш DNS без единой
                    // записи о том, что там было, и починить это можно только
                    // перезагрузкой. Лучше остаться без подмены — туннель
                    // работоспособен и так.
                    throw .dnsOverrideFailed(
                        detail: "cannot restore the previous service \(existing.serviceID); "
                              + "keeping its backup instead of overwriting it")
                }
                (original, searchDomains, preserved) = await readCurrentDNS(serviceID: serviceID)
            }
        } else {
            (original, searchDomains, preserved) = await readCurrentDNS(serviceID: serviceID)
        }

        do {
            try saveBackup(Backup(serviceID: serviceID, original: original,
                                  searchDomains: searchDomains, preserved: preserved))
        } catch {
            throw .dnsOverrideFailed(detail: "cannot persist DNS backup: \(error)")
        }

        // Домены поиска сохраняем и во время подмены: к выбору резолвера они
        // отношения не имеют, а их пропажа ломает короткие имена в локальной сети.
        guard await setDNS(serviceID: serviceID, servers: validated,
                           searchDomains: searchDomains, preserved: preserved) else {
            throw .dnsOverrideFailed(detail: "scutil refused to apply the override")
        }
        await flushCache()
        log.info("DNS override applied: service=\(serviceID) servers=\(validated)")
    }

    func restore() async {
        guard let backup = readBackup() else { return }
        guard await restoreOnService(backup.serviceID,
                                     original: backup.original,
                                     searchDomains: backup.searchDomains,
                                     preserved: backup.preserved) else {
            // Резерв НЕ удаляем: иначе исходное состояние потеряно навсегда, и
            // следующий запуск уже не починит.
            log.warn("keeping the DNS backup for a retry: restore did not apply")
            return
        }
        try? FileManager.default.removeItem(atPath: backupPath)
        await flushCache()
        log.info("DNS override restored: service=\(backup.serviceID)")
    }

    /// Есть резерв, а backend не работает — значит был неконтролируемый обрыв.
    /// Без этого пользователь остаётся с застрявшим override'ом до перезагрузки.
    func cleanupOrphan(backendIsAlive: Bool) async {
        guard !backendIsAlive, readBackup() != nil else { return }
        log.warn("found an orphan DNS backup with no live backend — restoring")
        await restore()
    }

    // MARK: - Проверка входных данных

    /// Адрес проверяется через `inet_pton`. Это не формальность: строка попадает
    /// в DSL scutil как аргумент, и адрес с переводом строки внутри превратился бы
    /// в произвольную команду. Профили приходят из `.conf`, то есть извне.
    static func isValidAddress(_ s: String) -> Bool {
        guard !s.isEmpty, !s.contains("\0") else { return false }
        var v4 = in_addr()
        if s.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 { return true }
        var v6 = in6_addr()
        if s.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 { return true }
        return false
    }

    /// Идентификатор сервиса подставляется в путь команды scutil.
    ///
    /// Он приходит от configd, а не от клиента, и это единственное значение в DSL,
    /// которое мы не проверяли, — при том что адреса и домены проверяем именно
    /// потому, что они туда подставляются. Исключений в таком месте быть не должно.
    /// Пропускаем всё, что не может сломать команду: пробелы, переводы строк,
    /// кавычки и точку с запятой. Сужать до UUID нельзя — если Apple когда-нибудь
    /// выдаст идентификатор другой формы, мы молча перестанем подменять DNS,
    /// а это ровно тот отказ, который никто не заметит.
    static func isValidServiceID(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 64 else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// Домены приходят из вывода scutil, а не от клиента, но подставляются в тот же
    /// DSL — отсекаем всё, что может сломать команду.
    static func isValidSearchDomain(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 253 else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
    }

    /// Имя ключа словаря. Буквы и цифры — всё, что бывает у ключей configd.
    static func isValidDictionaryKey(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s.allSatisfy { $0.isLetter || $0.isNumber }
    }

    /// Значение, уезжающее аргументом в DSL scutil. Пробел разделяет элементы
    /// массива, перевод строки — команды, поэтому ни того, ни другого.
    static func isValidDictionaryValue(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 253 else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-"
                                          || $0 == "_" || $0 == ":" }
    }

    // MARK: - Разговор со scutil

    /// Восстановить конкретный сервис. Возвращает false, если не применилось —
    /// раньше результат игнорировался, резерв удалялся безусловно, и при сбое
    /// исходное состояние терялось навсегда: следующий apply запоминал как
    /// «исходный» уже наш VPN-DNS.
    private func restoreOnService(_ serviceID: String,
                                  original: OriginalState,
                                  searchDomains: [String]?,
                                  preserved: [Preserved]) async -> Bool {
        switch original {
        case .noOverride where !(searchDomains ?? []).isEmpty || !preserved.isEmpty:
            // Серверов не было, а домены или прочие ключи были: убираем только
            // серверы. `remove` снёс бы словарь целиком вместе с ними.
            return await setDNS(serviceID: serviceID, servers: [],
                                searchDomains: searchDomains, preserved: preserved)
        case .noOverride:
            return await removeDNS(serviceID: serviceID)
        case .hadServers(let servers):
            return await setDNS(serviceID: serviceID, servers: servers,
                                searchDomains: searchDomains, preserved: preserved)
        }
    }

    /// `scutil` показывает primary-сервис в глобальном состоянии. IPv6 проверяем
    /// тоже: в IPv6-only сети (и в момент до получения аренды IPv4) в словаре IPv4
    /// PrimaryService нет, и раньше это молча оставляло пользователя на DNS провайдера.
    private func primaryServiceID() async -> String? {
        for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
            guard let output = await scutil("show \(key)\n") else { continue }
            for raw in output.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("PrimaryService") else { continue }
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                if Self.isValidServiceID(value) { return value }
                if !value.isEmpty {
                    log.error("ignoring an unexpected primary service id: \(value.prefix(64))")
                }
            }
        }
        return nil
    }

    /// Текущее содержимое `Setup:/Network/Service/<id>/DNS`.
    ///
    /// Формат вывода:
    ///     <dictionary> {
    ///       ServerAddresses : <array> {
    ///         0 : 192.168.3.1
    ///       }
    ///     }
    private func readCurrentDNS(serviceID: String) async -> (OriginalState, [String]?, [Preserved]) {
        let entry = await readEntry(serviceID: serviceID)
        return (entry.servers.isEmpty ? .noOverride : .hadServers(entry.servers),
                entry.domains, entry.preserved)
    }

    /// Сырое содержимое ключа. `present == false` — ключа нет.
    private func readEntry(serviceID: String) async
        -> (servers: [String], domains: [String]?, preserved: [Preserved], present: Bool) {
        let output = await scutil("show Setup:/Network/Service/\(serviceID)/DNS\n") ?? ""
        if output.contains("No such key") || output.trimmingCharacters(in: .whitespaces).isEmpty {
            return ([], nil, [], false)
        }
        var arrays: [String: [String]] = [:]
        var scalars: [(String, String)] = []
        var order: [String] = []
        var current: String?
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "}" { current = nil; continue }
            if line.hasSuffix("{"), let name = line.split(separator: ":").first {
                let key = name.trimmingCharacters(in: .whitespaces)
                if !key.isEmpty, key != "<dictionary>" {
                    current = key
                    order.append(key)
                }
                continue
            }
            // "0 : 1.2.3.4" — элемент массива. maxSplits 1, чтобы не порезать IPv6.
            guard let value = line.split(separator: ":", maxSplits: 1).last else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if let name = current {
                arrays[name, default: []].append(trimmed)
            } else if let key = line.split(separator: ":", maxSplits: 1).first {
                // Одиночное значение верхнего уровня: "ServerPort : 53".
                let name = key.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, name != "<dictionary>" {
                    scalars.append((name, trimmed))
                    order.append(name)
                }
            }
        }

        // Наши два ключа записываются заново; всё остальное несём как есть.
        var preserved: [Preserved] = []
        for key in order where key != "ServerAddresses" && key != "SearchDomains" {
            if let values = arrays[key] {
                preserved.append(Preserved(key: key, values: values, isArray: true))
            } else if let value = scalars.first(where: { $0.0 == key })?.1 {
                preserved.append(Preserved(key: key, values: [value], isArray: false))
            }
        }
        return (arrays["ServerAddresses"] ?? [], arrays["SearchDomains"], preserved, true)
    }

    /// `d.init` / `d.add` / `set` — стандартная последовательность записи в
    /// пространство Setup. `*` означает «массив из последующих аргументов».
    /// Единственное место, где что-то записывается в scutil, — и единственное, где
    /// проверяются значения.
    ///
    /// Проверяются и адреса, восстанавливаемые из резерва: они пришли от configd, но
    /// путь до записи один, и делать исключение — значит держать в голове, какой из
    /// вызовов «доверенный». Отфильтрованное всё равно не было бы валидным
    /// `ServerAddresses`.
    private func setDNS(serviceID: String, servers: [String], searchDomains: [String]?,
                        preserved: [Preserved] = []) async -> Bool {
        let addresses = servers.filter(Self.isValidAddress)
        let domains = (searchDomains ?? []).filter(Self.isValidSearchDomain)
        // Прочие ключи пришли от configd, но записываются тем же DSL — значит
        // проверяются наравне со всем остальным. Исключений «доверенных» вызовов
        // здесь нет: держать в голове, какой путь безопасен, уже однажды стоило
        // повышения привилегий.
        let others = preserved.filter { entry in
            Self.isValidDictionaryKey(entry.key)
                && !entry.values.isEmpty
                && entry.values.allSatisfy(Self.isValidDictionaryValue)
        }

        // Пустой словарь — это не отсутствие записи: configd продолжает считать его
        // override'ом. Раз писать нечего, ключ надо снимать.
        guard !addresses.isEmpty || !domains.isEmpty || !others.isEmpty else {
            return await removeDNS(serviceID: serviceID)
        }

        var script = "d.init\n"
        if !addresses.isEmpty {
            script += "d.add ServerAddresses * \(addresses.joined(separator: " "))\n"
        }
        if !domains.isEmpty {
            script += "d.add SearchDomains * \(domains.joined(separator: " "))\n"
        }
        for entry in others {
            script += entry.isArray
                ? "d.add \(entry.key) * \(entry.values.joined(separator: " "))\n"
                : "d.add \(entry.key) \(entry.values[0])\n"
        }
        script += "set Setup:/Network/Service/\(serviceID)/DNS\nquit\n"
        guard await scutil(script) != nil else { return false }
        return await verify(serviceID: serviceID, servers: addresses, domains: domains)
    }

    private func removeDNS(serviceID: String) async -> Bool {
        guard await scutil("remove Setup:/Network/Service/\(serviceID)/DNS\nquit\n") != nil else {
            return false
        }
        let entry = await readEntry(serviceID: serviceID)
        guard !entry.present else {
            log.error("scutil reported success but the key is still there: \(serviceID)")
            return false
        }
        return true
    }

    /// Прочитать записанное обратно.
    ///
    /// Единственная надёжная проверка записи. `scutil` печатает «Permission denied»
    /// на stdout и завершается с кодом **0** — снято запуском живой утилиты
    /// 2026-09-12, см. CLAUDE.md. По коду возврата отказ невидим, а последствие
    /// тяжёлое: неудачное восстановление считалось удачным, резерв удалялся,
    /// override оставался в системе до перезагрузки, и следующая подмена
    /// запоминала как «исходный» уже наш VPN-резолвер.
    private func verify(serviceID: String, servers: [String], domains: [String]) async -> Bool {
        let entry = await readEntry(serviceID: serviceID)
        guard entry.servers == servers else {
            log.error("scutil reported success but the servers differ: "
                      + "expected \(servers), got \(entry.servers)")
            return false
        }
        guard (entry.domains ?? []) == domains else {
            log.error("scutil reported success but the search domains differ")
            return false
        }
        return true
    }

    /// Возвращает вывод, либо nil при отказе или таймауте.
    private func scutil(_ input: String) async -> String? {
        let outcome = await runner.run(Self.scutil, arguments: [], input: input,
                                       timeout: Self.commandTimeout)
        if outcome.timedOut {
            log.error("scutil timed out")
            return nil
        }
        guard outcome.status == 0 else {
            log.error("scutil exited with \(outcome.status): \(outcome.output.prefix(200))")
            return nil
        }
        return outcome.output
    }

    /// Без сброса кеша старые ответы от DNS провайдера торчат в резолвере, и сайты
    /// не открываются до естественного истечения TTL.
    private func flushCache() async {
        _ = await runner.run("/usr/bin/dscacheutil", arguments: ["-flushcache"],
                             input: nil, timeout: .seconds(5))
        _ = await runner.run("/usr/bin/killall", arguments: ["-HUP", "mDNSResponder"],
                             input: nil, timeout: .seconds(5))
    }

    // MARK: - Резервная копия

    private func saveBackup(_ backup: Backup) throws {
        let dir = (backupPath as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: dir) {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let data = try JSONEncoder().encode(backup)
        try data.write(to: URL(fileURLWithPath: backupPath), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupPath)
    }

    private func readBackup() -> Backup? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: backupPath)) else { return nil }
        return try? JSONDecoder().decode(Backup.self, from: data)
    }
}
