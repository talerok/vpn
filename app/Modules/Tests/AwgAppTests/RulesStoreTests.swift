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

    func testAnUnreadableFileIsShownUntilTheRulesAreSaved() throws {
        repository.unreadable = "rules.0.decision: Cannot initialize Decision"
        store = RulesStore(repository: repository, validator: FakeRulesValidator(), catalog: NoPresets())
        XCTAssertEqual(store.unreadable, "rules.0.decision: Cannot initialize Decision")

        try store.save()

        XCTAssertNil(store.unreadable)
    }

    func testDomainsDoNotTurnIntoAddresses() {
        // Домен в `ip_cidr` — FATAL backend'а при старте: пустое поле лучше.
        store.addRule(.domainSuffix)
        store.rules.rules[0].matchers[0] = .domainSuffix([".ru"])

        store.setKind(.ipCIDR, ofRuleAt: 0)

        XCTAssertEqual(store.rules.rules[0].matchers, [.ipCIDR([])])
    }

    func testTheDecisionSurvivesAChangeOfKind() {
        store.addRule(.domainSuffix)
        store.rules.rules[0].decision = .reject

        store.setKind(.port, ofRuleAt: 0)

        XCTAssertEqual(store.rules.rules[0].decision, .reject)
    }

    // MARK: - Порядок

    func testDraggingARuleUpPutsItAboveTheOthers() {
        // Срабатывает первое совпавшее правило: порядок — это смысл, а не вид.
        store.addRule(.domainSuffix)
        store.addRule(.ruleSet)
        store.addRule(.port)

        store.moveRules(fromOffsets: [2], toOffset: 0)

        XCTAssertEqual(kinds(), [.port, .domainSuffix, .ruleSet])
    }

    func testDraggingARuleOneRowDown() {
        // Позиция назначения считается ДО удаления строки — как у списка SwiftUI.
        // Без поправки правило вставало бы на одну позицию ниже, чем отпустили.
        // Перенос в самый конец этого не показывает: там оба варианта совпадают.
        store.addRule(.domainSuffix)
        store.addRule(.ruleSet)
        store.addRule(.port)

        store.moveRules(fromOffsets: [0], toOffset: 2)

        XCTAssertEqual(kinds(), [.ruleSet, .domainSuffix, .port])
    }

    func testDraggingARuleToTheEnd() {
        store.addRule(.domainSuffix)
        store.addRule(.ruleSet)
        store.addRule(.port)

        store.moveRules(fromOffsets: [0], toOffset: 3)

        XCTAssertEqual(kinds(), [.ruleSet, .port, .domainSuffix])
    }

    func testDroppingARuleWhereItWasChangesNothing() {
        store.addRule(.domainSuffix)
        store.addRule(.port)

        store.moveRules(fromOffsets: [0], toOffset: 1)

        XCTAssertEqual(kinds(), [.domainSuffix, .port])
    }

    func testARuleDraggedByItsHandleIsFoundByIdentifier() {
        store.addRule(.domainSuffix)
        store.addRule(.ruleSet)
        store.addRule(.port)

        store.moveRule(id: store.rules.rules[2].id, toOffset: 0)

        XCTAssertEqual(kinds(), [.port, .domainSuffix, .ruleSet])
    }

    func testForeignTextDroppedOnTheListMovesNothing() {
        store.addRule(.domainSuffix)
        store.addRule(.port)

        store.moveRule(id: UUID(), toOffset: 2)

        XCTAssertEqual(kinds(), [.domainSuffix, .port])
    }

    private func kinds() -> [RuleKind] {
        store.rules.rules.compactMap { $0.matchers.first.map(RuleKind.init) }
    }
}
