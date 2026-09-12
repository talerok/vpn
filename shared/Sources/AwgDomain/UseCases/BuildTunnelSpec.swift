import Foundation

/// Собрать полное описание туннеля для движка.
///
/// Всё, что раньше делал `BuildTunnelConfig` — рендеринг конфига backend'а, выбор
/// DNS, генерация секрета Clash API, проверка через `amnezia-box check` — переехало
/// в движок. Здесь осталось единственное, что действительно принадлежит приложению:
/// достать секреты из Keychain и приложить сохранённые правила.
///
/// Это и есть граница доверия. Приложение больше не называет движку ни путей, ни
/// имён полей sing-box, ни готового JSON — только профиль и правила. Всё, что
/// исполняется от root, движок строит сам.
public struct BuildTunnelSpec: Sendable {
    private let materialize: MaterializeProfile
    private let rules: RulesRepository
    private let validator: RulesValidating

    public init(materialize: MaterializeProfile, rules: RulesRepository, validator: RulesValidating) {
        self.materialize = materialize
        self.rules = rules
        self.validator = validator
    }

    public func callAsFunction(profile: Profile) throws(SpecBuildError) -> TunnelSpec {
        let config = try materialize(profile)

        // Читаем СОХРАНЁННЫЕ правила, а не текст из редактора: несохранённые правки
        // — дело редактора, домену о них знать незачем.
        let userRules = rules.load().rules
        if case .rejected(let reason) = validator.validate(userRules) {
            // Битые правила раньше глотались через `try?`: пользователь подключался
            // вообще без своих правил и никак об этом не узнавал.
            throw .rulesRejected(reason)
        }

        return TunnelSpec(profileID: profile.id,
                          profileName: profile.name,
                          config: config,
                          rules: userRules)
    }
}

public enum SpecBuildError: Error, Equatable, Sendable {
    case privateKeyMissing(profileName: String)
    case presharedKeyMissing(profileName: String, peerIndex: Int)
    case secretStoreUnavailable(detail: String)
    case rulesRejected(SpecRejection)
}
