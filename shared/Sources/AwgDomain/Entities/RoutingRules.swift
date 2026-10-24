import Foundation

/// Правила маршрутизации в том виде, в каком их задаёт пользователь.
///
/// Раньше здесь лежал сырой JSON sing-box, и это было главным источником сложности
/// во всём проекте: конфиг исполняет root, значит принятый от пользователя объект
/// приходилось процеживать — белые списки, чёрные списки, предел глубины, предел
/// размера, сверка регистра. Пятьсот строк охраны и постоянное обязательство
/// поспевать за схемой чужого разборщика, которая меняется каждый релиз.
///
/// Замер по настоящим файлам (профиль пользователя и все четыре пресета, 2026-09-12)
/// показал, что из всей поверхности sing-box в них встречаются четыре матчера и
/// четыре действия, а наборы правил отличаются только тегом и адресом. Поэтому здесь
/// тип, а не текст: `sing-box`-конфиг рендерим мы сами, и выразить в этом типе путь
/// в файловой системе или адрес управляющего API попросту нечем.
public struct RoutingRules: Equatable, Sendable, Codable {

    public var rules: [Rule]
    public var ruleSets: [RuleSet]
    /// Куда идёт всё, что не совпало ни с одним правилом.
    public var fallback: Decision

    public init(rules: [Rule] = [], ruleSets: [RuleSet] = [], fallback: Decision = .vpn) {
        self.rules = rules
        self.ruleSets = ruleSets
        self.fallback = fallback
    }

    public static let empty = RoutingRules()

    // MARK: - Пределы
    //
    // Не про безопасность: путь в этом типе не выразим, и охранять нечего. Про
    // вменяемость интерфейса и про размер сообщения на сокете.

    public static let maxRules = 200
    public static let maxRuleSets = 32
    public static let maxValuesPerMatcher = 1024

    // MARK: - Проверка

    /// Единственное, что здесь может быть неправильно, — ссылки и синтаксис.
    public func validate() throws(SpecRejection) {
        guard rules.count <= Self.maxRules else {
            throw .tooManyRules(count: rules.count, limit: Self.maxRules)
        }
        guard ruleSets.count <= Self.maxRuleSets else {
            throw .tooManyRuleSets(count: ruleSets.count, limit: Self.maxRuleSets)
        }

        var tags = Set<String>()
        for set in ruleSets {
            guard RuleSet.isValidTag(set.tag) else { throw .invalidRuleSetTag(tag: set.tag) }
            guard tags.insert(set.tag).inserted else { throw .duplicateRuleSetTag(tag: set.tag) }
            // Только https: по http содержимое набора правил подменяет кто угодно
            // по дороге, а решает оно, какой трафик пойдёт мимо туннеля.
            guard let url = URL(string: set.url), url.scheme == "https", url.host?.isEmpty == false
            else { throw .invalidRuleSetURL(tag: set.tag, url: set.url) }
        }

        for (index, rule) in rules.enumerated() {
            guard !rule.matchers.isEmpty else { throw .ruleWithoutMatchers(index: index) }
            for matcher in rule.matchers {
                let values = matcher.values
                guard values.count <= Self.maxValuesPerMatcher else {
                    throw .tooManyValues(index: index, count: values.count,
                                         limit: Self.maxValuesPerMatcher)
                }
                for value in values {
                    // Значение уезжает в JSON, а не в командную строку, так что
                    // «инъекции» здесь нет. Но управляющий символ в домене — это
                    // всегда опечатка, и лучше сказать о ней сразу.
                    guard !value.isEmpty, value.unicodeScalars.allSatisfy({ !$0.properties.isDefaultIgnorableCodePoint && $0.value >= 0x20 })
                    else { throw .invalidValue(index: index, value: value) }
                }
                // Непринятый `ip_cidr` — FATAL backend'а при старте туннеля, то есть
                // отказ всех правил разом. Здесь он виден в редакторе.
                if case .ipCIDR(let cidrs) = matcher {
                    for cidr in cidrs where !IPCIDR.isValid(cidr) {
                        throw .invalidValue(index: index, value: cidr)
                    }
                }
                if case .ruleSet(let referenced) = matcher {
                    for tag in referenced where !tags.contains(tag) {
                        throw .unknownRuleSet(tag: tag)
                    }
                }
            }
        }
    }

    // MARK: - Правило

    public struct Rule: Equatable, Sendable, Codable, Identifiable {
        /// Только для списка в редакторе. На диск и на провод не едет: файл правил
        /// пишут и руками тоже, и требовать в нём UUID было бы издевательством.
        public var id: UUID
        /// Условия соединяются по И — как в самом sing-box.
        public var matchers: [Matcher]
        public var decision: Decision

        public init(id: UUID = UUID(), matchers: [Matcher], decision: Decision) {
            self.id = id
            self.matchers = matchers
            self.decision = decision
        }

        private enum CodingKeys: String, CodingKey { case matchers, decision }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.id = UUID()
            self.matchers = try c.decode([Matcher].self, forKey: .matchers)
            self.decision = try c.decode(Decision.self, forKey: .decision)
        }
    }

    /// Что сделать с совпавшим трафиком.
    public enum Decision: String, Equatable, Sendable, Codable, CaseIterable {
        /// Через туннель.
        case vpn
        /// Мимо туннеля, напрямую.
        case direct
        /// Не пропускать вовсе.
        case reject
    }

    /// Условие срабатывания.
    ///
    /// Список закрыт намеренно. Добавить сюда матчер — осознанное действие с тестом
    /// и прогоном через настоящий backend, а не следствие того, что пользователь
    /// вписал незнакомое поле в JSON.
    public enum Matcher: Equatable, Sendable, Hashable {
        /// Адреса частных сетей: `10/8`, `192.168/16`, `fc00::/7` и прочие.
        case privateAddress
        /// Адреса и подсети: `150.171.109.0/24`, `2001:db8::/32`, `1.2.3.4`.
        case ipCIDR([String])
        case domainSuffix([String])
        case domainKeyword([String])
        case domainExact([String])
        case ruleSet([String])
        case port([Int])

        public var values: [String] {
            switch self {
            case .privateAddress: []
            case .ipCIDR(let v), .domainSuffix(let v), .domainKeyword(let v), .domainExact(let v),
                 .ruleSet(let v): v
            case .port(let v): v.map(String.init)
            }
        }
    }

    /// Внешний набор правил (geoip/geosite).
    ///
    /// Три поля вместо десятка опций sing-box. Всё остальное — `type: remote`,
    /// `http_client.domain_resolver: local`, формат по расширению адреса —
    /// постоянно во всех настоящих файлах и потому проставляется рендерером.
    /// В частности, `local` у резолвера не украшение: без него скачивание набора
    /// идёт через DNS туннеля, которого в момент старта ещё нет.
    public struct RuleSet: Equatable, Sendable, Codable, Identifiable {
        /// См. `Rule.id`: на диск не едет.
        public var id: UUID
        public var tag: String
        public var url: String
        /// Как часто перекачивать. Ноль — не обновлять.
        public var updateIntervalDays: Int

        public init(id: UUID = UUID(), tag: String, url: String, updateIntervalDays: Int = 7) {
            self.id = id
            self.tag = tag
            self.url = url
            self.updateIntervalDays = updateIntervalDays
        }

        private enum CodingKeys: String, CodingKey { case tag, url, updateIntervalDays }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.id = UUID()
            self.tag = try c.decode(String.self, forKey: .tag)
            self.url = try c.decode(String.self, forKey: .url)
            self.updateIntervalDays = try c.decodeIfPresent(Int.self, forKey: .updateIntervalDays) ?? 7
        }

        public static func isValidTag(_ tag: String) -> Bool {
            !tag.isEmpty && tag.count <= 64
                && tag.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }
}

// MARK: - Представление на диске и на проводе

/// Матчер пишется как `{"kind": "...", "values": [...]}`.
///
/// Синтезированный Codable дал бы `{"domainSuffix":{"_0":[...]}}` — форму, которую
/// нельзя ни прочитать глазами в файле, ни объяснить в документации протокола.
extension RoutingRules.Matcher: Codable {

    private enum CodingKeys: String, CodingKey { case kind, values }

    private enum Kind: String, Codable {
        case privateAddress, ipCIDR, domainSuffix, domainKeyword, domainExact, ruleSet, port
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .privateAddress:
            try container.encode(Kind.privateAddress, forKey: .kind)
        case .ipCIDR(let v):
            try container.encode(Kind.ipCIDR, forKey: .kind)
            try container.encode(v, forKey: .values)
        case .domainSuffix(let v):
            try container.encode(Kind.domainSuffix, forKey: .kind)
            try container.encode(v, forKey: .values)
        case .domainKeyword(let v):
            try container.encode(Kind.domainKeyword, forKey: .kind)
            try container.encode(v, forKey: .values)
        case .domainExact(let v):
            try container.encode(Kind.domainExact, forKey: .kind)
            try container.encode(v, forKey: .values)
        case .ruleSet(let v):
            try container.encode(Kind.ruleSet, forKey: .kind)
            try container.encode(v, forKey: .values)
        case .port(let v):
            try container.encode(Kind.port, forKey: .kind)
            try container.encode(v, forKey: .values)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .privateAddress: self = .privateAddress
        case .ipCIDR:         self = .ipCIDR(try container.decode([String].self, forKey: .values))
        case .domainSuffix:   self = .domainSuffix(try container.decode([String].self, forKey: .values))
        case .domainKeyword:  self = .domainKeyword(try container.decode([String].self, forKey: .values))
        case .domainExact:    self = .domainExact(try container.decode([String].self, forKey: .values))
        case .ruleSet:        self = .ruleSet(try container.decode([String].self, forKey: .values))
        case .port:           self = .port(try container.decode([Int].self, forKey: .values))
        }
    }
}
