import Foundation
import AwgDomain

/// Редактируемые правила роутинга.
///
/// Раньше здесь лежал текст — сырой JSON sing-box, — и стор умел его форматировать,
/// разбирать и показывать ошибки разбора. Теперь правила это значение: разбирать
/// нечего, форматировать нечего, а неправильными они бывают только по существу
/// (ссылка на несуществующий набор, адрес не по https).
///
/// Проверяет ровно тот код, который применит движок: расхождение «редактор принял,
/// движок отверг» было бы худшим из вариантов — сохранилось, но не работает.
@MainActor
public final class RulesStore: ObservableObject {

    @Published public var rules: RoutingRules {
        didSet { validation = validator.validate(rules) }
    }
    @Published public private(set) var validation: RulesValidation
    /// Что потерялось при переводе файла со старого формата. Показывается один раз
    /// и снимается пользователем: молча выбросить чужие правила нельзя.
    @Published public var migrationNotes: [String] = []

    private let repository: RulesRepository
    private let validator: RulesValidating
    private let catalog: PresetCatalog

    public init(repository: RulesRepository, validator: RulesValidating, catalog: PresetCatalog) {
        self.repository = repository
        self.validator = validator
        self.catalog = catalog
        let loaded = repository.load()
        self.rules = loaded.rules
        self.validation = validator.validate(loaded.rules)
        self.migrationNotes = loaded.migrationNotes
    }

    public var isDirty: Bool { rules != repository.load().rules }

    public func save() throws(RulesSaveError) {
        if case .rejected(let reason) = validation { throw .rejected(reason) }
        do { try repository.save(rules) }
        catch { throw .cannotWrite(detail: "\(error)") }
    }

    public func revert() { rules = repository.load().rules }

    // MARK: - Правка

    public func addRule() {
        rules.rules.append(.init(matchers: [.domainSuffix([])], decision: .direct))
    }

    public func remove(ruleAt index: Int) {
        guard rules.rules.indices.contains(index) else { return }
        rules.rules.remove(at: index)
    }

    /// Порядок правил — это их смысл: срабатывает первое совпавшее.
    public func move(rule from: Int, to: Int) {
        guard rules.rules.indices.contains(from), to >= 0, to <= rules.rules.count else { return }
        let rule = rules.rules.remove(at: from)
        rules.rules.insert(rule, at: to > from ? to - 1 : to)
    }

    public func addRuleSet() {
        rules.ruleSets.append(.init(tag: "", url: ""))
    }

    public func remove(ruleSetAt index: Int) {
        guard rules.ruleSets.indices.contains(index) else { return }
        rules.ruleSets.remove(at: index)
    }

    /// Теги наборов — то, на что ссылаются правила: список для выпадашки.
    public var availableTags: [String] { rules.ruleSets.map(\.tag).filter { !$0.isEmpty } }

    // MARK: - Пресеты

    public lazy var presets: [RulesPreset] = catalog.presets()

    public func load(preset: RulesPreset) { rules = preset.rules }
}

public enum RulesSaveError: Error, Equatable, Sendable {
    case rejected(SpecRejection)
    case cannotWrite(detail: String)
}
