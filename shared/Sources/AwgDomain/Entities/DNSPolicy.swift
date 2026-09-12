import Foundation

/// Как из DNS-серверов профиля выбираются резолверы.
///
/// Чистые функции без зависимостей — поэтому проверяются напрямую, и поэтому же их
/// может звать движок, который и применяет результат. Раньше они жили в сценарии
/// приложения, которое считало список и передавало его демону; теперь считает тот,
/// кто применяет, а на проводе едет профиль.
public enum DNSPolicy {

    /// Удалённый DNS для туннеля: первый адрес вне CGNAT.
    ///
    /// CGNAT-адреса (100.64.0.0/10) — внутренние резолверы VPN-сервера, они часто
    /// тормозят на части доменов. RFC1918 не отсекаем: через туннель такой DNS рабочий.
    public static func remote(from profileDNS: [String]) -> String {
        profileDNS.first(where: isNonCGNATIPv4) ?? "1.1.1.1"
    }

    public static func isNonCGNATIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return !(parts[0] == 100 && (64...127).contains(parts[1]))
    }

    /// Системный DNS-override: достижимые резолверы первыми.
    ///
    /// Внутренний VPN-адрес, стоящий первым, недостижим до поднятия туннеля —
    /// каждый резолв на старте упирался в его таймаут.
    public static func systemOverride(profileDNS: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, seen.insert(t).inserted else { return }
            result.append(t)
        }
        for dns in profileDNS where isNonCGNATIPv4(dns) { add(dns) }
        for fallback in ["1.1.1.1", "8.8.8.8"] { add(fallback) }
        for dns in profileDNS where !isNonCGNATIPv4(dns) { add(dns) }
        return result
    }
}
