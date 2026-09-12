import Foundation
import AwgDomain

/// Реализация `ConfigParsing`. Живёт здесь, а не в инфраструктуре приложения:
/// разбор `.conf` — чистая функция без платформенных зависимостей, и она нужна
/// обеим сторонам.
public struct AwgConfigFileParser: ConfigParsing {
    public init() {}

    public func parse(_ text: String) throws -> ParsedConfig {
        try AwgConfigParser.parse(text)
    }
}

/// Реализация `RulesValidating` поверх `RulesSanitizer`.
///
/// Тот же код, что применяет движок перед запуском. Редактор благодаря этому
/// показывает ровно ту ошибку, из-за которой применение будет отвергнуто, — а не
/// «похожую».
public struct SanitizingRulesValidator: RulesValidating {
    public init() {}

    public func validate(_ rules: RoutingRules) -> RulesValidation {
        do {
            try rules.validate()
            return .ok
        } catch {
            return .rejected(error)
        }
    }
}
