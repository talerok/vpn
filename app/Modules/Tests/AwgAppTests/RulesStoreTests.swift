import XCTest
import AwgDomain
@testable import AwgPresentation

/// Правка правил в редакторе: добавление любого вида, смена вида, порядок.
@MainActor
final class RulesStoreTests: XCTestCase {

    private var repository: FakeRulesRepository!
    private var store: RulesStore!

    override func setUp() async throws {
        repository = FakeRulesRepository()
        store = RulesStore(repository: repository,
                           validator: FakeRulesValidator(),
                           catalog: NoPresets())
    }

    private struct NoPresets: PresetCatalog {
        func presets() -> [RulesPreset] { [] }
    }

    // MARK: - Добавление

    func testEveryKindOfRuleCanBeAdded() {
        // Раньше «+» заводил только «domain ends with», и сменить вид было негде:
        // правило по набору или по порту из редактора было не создать вовсе.
        for kind in RuleKind.allCases { store.addRule(kind) }

        XCTAssertEqual(store.rules.rules.compactMap { $0.matchers.first.map(RuleKind.init) },
                       RuleKind.allCases)
    }

    // MARK: - Смена вида

    func testChangingBetweenDomainKindsKeepsTheDomains() {
        // Вид чаще всего меняют, заметив, что «ends with» не то, — а сами домены верны.
        store.addRule(.domainSuffix)
        store.rules.rules[0].matchers[0] = .domainSuffix(["google.com", "youtube.com"])

        store.setKind(.domainExact, ofRuleAt: 0)

        XCTAssertEqual(store.rules.rules[0].matchers, [.domainExact(["google.com", "youtube.com"])])
    }

    func testDomainsDoNotTurnIntoRuleSetTags() {
        // Тег набора из домена не получается; лучше пустой выбор, чем ссылка в никуда.
        store.addRule(.domainSuffix)
        store.rules.rules[0].matchers[0] = .domainSuffix([".ru"])

        store.setKind(.ruleSet, ofRuleAt: 0)

        XCTAssertEqual(store.rules.rules[0].matchers, [.ruleSet([])])
    }

    func testTheDecisionSurvivesAChangeOfKind() {
        store.addRule(.domainSuffix)
        store.rules.rules[0].decision = .reject

        store.setKind(.port, ofRuleAt: 0)

        XCTAssertEqual(store.rules.rules[0].decision, .reject)
    }

    // MARK: - Порядок

    func testRulesMoveUpAndDown() {
        // Срабатывает первое совпавшее правило: порядок — это смысл, а не вид.
        store.addRule(.domainSuffix)
        store.addRule(.ruleSet)
        store.addRule(.port)

        store.moveRule(at: 2, by: -1)
        XCTAssertEqual(kinds(), [.domainSuffix, .port, .ruleSet])

        store.moveRule(at: 0, by: 1)
        XCTAssertEqual(kinds(), [.port, .domainSuffix, .ruleSet])
    }

    func testTheFirstRuleCannotMoveUpAndTheLastCannotMoveDown() {
        store.addRule(.domainSuffix)
        store.addRule(.port)

        XCTAssertFalse(store.canMoveRule(at: 0, by: -1))
        XCTAssertFalse(store.canMoveRule(at: 1, by: 1))
        store.moveRule(at: 0, by: -1)
        XCTAssertEqual(kinds(), [.domainSuffix, .port], "за край список не уезжает")
    }

    private func kinds() -> [RuleKind] {
        store.rules.rules.compactMap { $0.matchers.first.map(RuleKind.init) }
    }
}
