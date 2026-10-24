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
    /// Почему файл правил не прочитался. Пока это так, в редакторе пустые правила,
    /// а сам файл не тронут — до первого сохранения.
    @Published public private(set) var unreadable: String?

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
        self.unreadable = loaded.unreadable
    }

    public var isDirty: Bool { rules != repository.load().rules }

    public func save() throws(RulesSaveError) {
        if case .rejected(let reason) = validation { throw .rejected(reason) }
        do { try repository.save(rules) }
        catch { throw .cannotWrite(detail: "\(error)") }
        unreadable = nil
    }

    public func revert() {
        let loaded = repository.load()
        rules = loaded.rules
        unreadable = loaded.unreadable
    }

    // MARK: - Правка

    /// Новое правило выбранного вида.
    ///
    /// Раньше вид был один — «domain ends with», — и сменить его было негде:
    /// правило по набору или по порту из редактора было не завести вовсе.
    public func addRule(_ kind: RuleKind) {
        rules.rules.append(.init(matchers: [kind.empty], decision: .direct))
    }

    /// Сменить вид условия правила, сохранив то, что из значений осмысленно.
    public func setKind(_ kind: RuleKind, ofRuleAt index: Int) {
        guard rules.rules.indices.contains(index), let first = rules.rules[index].matchers.first
        else { return }
        rules.rules[index].matchers[0] = kind.convert(first)
    }

    public func remove(ruleAt index: Int) {
        guard rules.rules.indices.contains(index) else { return }
        rules.rules.remove(at: index)
    }

    /// Порядок правил — это их смысл: срабатывает первое совпавшее. Правило
    /// «block» ниже «direct» для того же домена не сработает никогда.
    ///
    /// Семантика та же, что у перетаскивания в списке SwiftUI: `destination` —
    /// позиция в массиве ДО удаления перемещаемых строк.
    public func moveRules(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().filter { rules.rules.indices.contains($0) }
        guard !moving.isEmpty, destination >= 0, destination <= rules.rules.count else { return }
        let items = moving.map { rules.rules[$0] }
        for index in moving.reversed() { rules.rules.remove(at: index) }
        let removedAbove = moving.filter { $0 < destination }.count
        rules.rules.insert(contentsOf: items, at: destination - removedAbove)
    }

    /// Перетаскивание за ручку: правило приезжает идентификатором, а не номером
    /// строки. Данные перетаскивания читаются асинхронно, и номер к этому
    /// моменту мог уже указывать на другое правило. Идентификатор, которого в
    /// списке нет (на список бросили посторонний текст), ничего не двигает.
    public func moveRule(id: UUID, toOffset destination: Int) {
        guard let index = rules.rules.firstIndex(where: { $0.id == id }) else { return }
        moveRules(fromOffsets: [index], toOffset: destination)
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
