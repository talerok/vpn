import Foundation
import AwgDomain

/// Вид условия правила — то, что пользователь выбирает в меню.
///
/// Отдельно от `RoutingRules.Matcher`, потому что матчер несёт значения, а меню
/// выбирает только вид. Живёт в презентации: на диск и на провод не едет.
public enum RuleKind: String, CaseIterable, Identifiable, Sendable {
    case privateAddress
    case ipCIDR
    case domainSuffix
    case domainKeyword
    case domainExact
    case ruleSet
    case port

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .privateAddress: "private addresses"
        case .ipCIDR:         "IP or subnet"
        case .domainSuffix:   "domain ends with"
        case .domainKeyword:  "domain contains"
        case .domainExact:    "domain is"
        case .ruleSet:        "rule set"
        case .port:           "port"
        }
    }

    public init(_ matcher: RoutingRules.Matcher) {
        switch matcher {
        case .privateAddress: self = .privateAddress
        case .ipCIDR:         self = .ipCIDR
        case .domainSuffix:   self = .domainSuffix
        case .domainKeyword:  self = .domainKeyword
        case .domainExact:    self = .domainExact
        case .ruleSet:        self = .ruleSet
        case .port:           self = .port
        }
    }

    /// Пустое условие этого вида — для нового правила.
    public var empty: RoutingRules.Matcher { convert(.domainSuffix([])) }

    /// Условие этого вида из прежнего, с тем, что из прежних значений осмысленно.
    ///
    /// Домены между тремя доменными видами переносятся как есть: чаще всего вид
    /// меняют, заметив, что «ends with» не то, а сами домены верны. Номера портов
    /// берутся из значений, которые и так числа. Теги наборов и адреса из доменов
    /// не получаются — там начинаем с пустого выбора, а не с мусора.
    public func convert(_ matcher: RoutingRules.Matcher) -> RoutingRules.Matcher {
        let values = matcher.values
        let domains: [String] = switch matcher {
        case .domainSuffix, .domainKeyword, .domainExact: values
        default: []
        }
        switch self {
        case .privateAddress: return .privateAddress
        case .ipCIDR:
            if case .ipCIDR(let cidrs) = matcher { return .ipCIDR(cidrs) }
            return .ipCIDR([])
        case .domainSuffix:   return .domainSuffix(domains)
        case .domainKeyword:  return .domainKeyword(domains)
        case .domainExact:    return .domainExact(domains)
        case .ruleSet:
            if case .ruleSet(let tags) = matcher { return .ruleSet(tags) }
            return .ruleSet([])
        case .port:
            return .port(values.compactMap(Int.init))
        }
    }
}
