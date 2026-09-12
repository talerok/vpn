import Foundation
import AwgDomain

/// Перевод старых правил — сырого JSON sing-box — в типизированные.
///
/// Нужен ровно один раз на пользователя: файл читается, переводится и тут же
/// перезаписывается в новой форме. Существует отдельным типом, а не строчкой в
/// репозитории, потому что перевод бывает неполным, и о потерянном надо сказать
/// вслух, а не молча выбросить.
///
/// Состав старых файлов снят с натуры (профиль пользователя и все четыре пресета,
/// 2026-09-12): четыре матчера, четыре действия, наборы правил отличаются только
/// тегом и адресом. Всё, что в эти рамки не укладывается, попадает в `warnings`.
public enum LegacyRulesImport {

    public struct Result: Equatable, Sendable {
        public var rules: RoutingRules
        /// Что не перенеслось. Пустой список — перевод полный.
        public var warnings: [String]
    }

    public static func callAsFunction(_ text: String) -> Result { convert(text) }

    public static func convert(_ text: String) -> Result {
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Result(rules: .empty, warnings: ["файл не разбирается как JSON — правила пусты"])
        }

        var warnings: [String] = []
        var sets: [RoutingRules.RuleSet] = []

        for (index, entry) in ((root["rule_set"] as? [[String: Any]]) ?? []).enumerated() {
            // Тип проверяется ПЕРВЫМ. У локального набора нет `url`, и проверка
            // полей раньше типа объясняла бы потерю словами «нет тега или адреса» —
            // то есть неправдой о самом важном случае перевода.
            let tag = entry["tag"] as? String
            guard (entry["type"] as? String) == "remote" else {
                // `type: local` читал файл с диска от имени root — то, ради чего и
                // существовал санитайзер. В новом типе такого просто нет.
                warnings.append("набор «\(tag ?? "#\(index)")»: локальные наборы больше не поддерживаются — пропущен")
                continue
            }
            guard let tag, let url = entry["url"] as? String else {
                warnings.append("набор правил #\(index): нет тега или адреса — пропущен")
                continue
            }
            var days = 7
            if let interval = entry["update_interval"] as? String {
                if interval.hasSuffix("d"), let n = Int(interval.dropLast()) {
                    days = n
                } else {
                    warnings.append("набор «\(tag)»: период обновления «\(interval)» округлён до 7 дней")
                }
            }
            sets.append(.init(tag: tag, url: url, updateIntervalDays: days))
        }

        var rules: [RoutingRules.Rule] = []
        for (index, entry) in ((root["rules"] as? [[String: Any]]) ?? []).enumerated() {
            // Служебная пара теперь проставляется рендерером всегда — раньше она
            // тоже дописывалась принудительно, так что поведение не меняется.
            let action = entry["action"] as? String
            if action == "sniff" { continue }
            if action == "hijack-dns" { continue }

            var matchers: [RoutingRules.Matcher] = []
            var unsupported: [String] = []
            for (key, value) in entry {
                switch key {
                case "ip_is_private":
                    if value as? Bool == true { matchers.append(.privateAddress) }
                case "domain_suffix":  if let v = strings(value) { matchers.append(.domainSuffix(v)) }
                case "domain_keyword": if let v = strings(value) { matchers.append(.domainKeyword(v)) }
                case "domain":         if let v = strings(value) { matchers.append(.domainExact(v)) }
                case "rule_set":       if let v = strings(value) { matchers.append(.ruleSet(v)) }
                case "port":           if let v = ports(value)   { matchers.append(.port(v)) }
                case "outbound", "action":
                    continue
                default:
                    unsupported.append(key)
                }
            }

            let decision: RoutingRules.Decision
            switch (entry["outbound"] as? String, action) {
            case (_, "reject"):        decision = .reject
            case ("direct", _):        decision = .direct
            case ("vpn", _), (nil, nil): decision = .vpn
            case (let outbound?, _):
                warnings.append("правило #\(index): выход «\(outbound)» неизвестен — заменён на VPN")
                decision = .vpn
            case (nil, let other?):
                warnings.append("правило #\(index): действие «\(other)» не поддерживается — пропущено")
                continue
            }

            if !unsupported.isEmpty {
                warnings.append("правило #\(index): условия \(unsupported.sorted().joined(separator: ", ")) не поддерживаются — отброшены")
            }
            guard !matchers.isEmpty else {
                warnings.append("правило #\(index): не осталось ни одного условия — пропущено")
                continue
            }
            rules.append(.init(matchers: matchers, decision: decision))
        }

        let fallback: RoutingRules.Decision
        switch root["final"] as? String {
        case "direct": fallback = .direct
        case "vpn", nil: fallback = .vpn
        case let other?:
            warnings.append("итоговый выход «\(other)» неизвестен — заменён на VPN")
            fallback = .vpn
        }

        // Ссылка на набор, которого нет, старым файлом допускалась и превращалась
        // в отказ backend'а при старте. Здесь она видна сразу.
        let known = Set(sets.map(\.tag))
        for (index, rule) in rules.enumerated() {
            for matcher in rule.matchers {
                if case .ruleSet(let referenced) = matcher {
                    for tag in referenced where !known.contains(tag) {
                        warnings.append("правило #\(index) ссылается на неизвестный набор «\(tag)»")
                    }
                }
            }
        }

        return Result(rules: RoutingRules(rules: rules, ruleSets: sets, fallback: fallback),
                      warnings: warnings)
    }

    private static func strings(_ value: Any) -> [String]? {
        if let one = value as? String { return [one] }
        if let many = value as? [String] { return many }
        return nil
    }

    private static func ports(_ value: Any) -> [Int]? {
        if let one = value as? Int { return [one] }
        if let many = value as? [Int] { return many }
        return nil
    }
}
