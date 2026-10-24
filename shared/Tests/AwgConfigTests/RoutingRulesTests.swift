import XCTest
import AwgDomain
@testable import AwgConfig

/// Правила как значение: что в них ещё может быть неправильно.
///
/// Раньше здесь была модель угроз — пятьсот строк процеживания чужого JSON. Теперь
/// путь в файловой системе, адрес управляющего API и локальный набор правил в этом
/// типе не выразимы вовсе, и проверять осталось ссылки и синтаксис. Тесты описывают
/// именно этот остаток, а не безопасность.
final class RoutingRulesTests: XCTestCase {

    private enum Unexpected: Error { case accepted }

    /// Отказ, которого ждём. Принятые правила — падение, а не пропуск.
    private func rejection(_ rules: RoutingRules,
                           file: StaticString = #filePath,
                           line: UInt = #line) throws -> SpecRejection {
        do {
            try rules.validate()
        } catch {
            return error
        }
        XCTFail("правила приняты, а ожидался отказ", file: file, line: line)
        throw Unexpected.accepted
    }

    // MARK: - Ссылки

    func testRuleReferringToAMissingRuleSetIsRejected() throws {
        // Самая частая ошибка старого текстового формата: набор переименовали в
        // одном месте и забыли в другом. Backend сообщал о ней отказом при старте
        // туннеля, то есть в самый неудобный момент.
        XCTAssertEqual(
            try rejection(RoutingRules(
                rules: [.init(matchers: [.ruleSet(["geoip-ru"])], decision: .direct)])),
            .unknownRuleSet(tag: "geoip-ru"))
    }

    func testTwoRuleSetsWithTheSameNameAreRejected() throws {
        XCTAssertEqual(
            try rejection(RoutingRules(ruleSets: [
                .init(tag: "x", url: "https://a/1.srs"),
                .init(tag: "x", url: "https://a/2.srs"),
            ])),
            .duplicateRuleSetTag(tag: "x"))
    }

    // MARK: - Адрес набора

    func testPlaintextRuleSetAddressIsRejected() throws {
        // Набор решает, какой трафик пойдёт мимо туннеля. По http его подменяет
        // кто угодно по дороге.
        XCTAssertEqual(
            try rejection(RoutingRules(ruleSets: [.init(tag: "x", url: "http://a/1.srs")])),
            .invalidRuleSetURL(tag: "x", url: "http://a/1.srs"))
    }

    func testAFilePathInsteadOfAnAddressIsRejected() throws {
        // Единственный остаток старой модели угроз: `file:` не https, и дальше
        // разговора не будет. Раньше на это уходил отдельный чёрный список.
        XCTAssertEqual(
            try rejection(RoutingRules(ruleSets: [.init(tag: "x", url: "file:///etc/passwd")])),
            .invalidRuleSetURL(tag: "x", url: "file:///etc/passwd"))
    }

    func testRuleSetNameWithPunctuationIsRejected() throws {
        XCTAssertEqual(
            try rejection(RoutingRules(ruleSets: [.init(tag: "a b", url: "https://a/1.srs")])),
            .invalidRuleSetTag(tag: "a b"))
    }

    // MARK: - Правило

    func testRuleWithoutConditionsIsRejected() throws {
        // Правило без условий совпадает со всем и отменяет всё, что ниже.
        XCTAssertEqual(
            try rejection(RoutingRules(rules: [.init(matchers: [], decision: .direct)])),
            .ruleWithoutMatchers(index: 0))
    }

    func testControlCharacterInAValueIsRejected() throws {
        XCTAssertEqual(
            try rejection(RoutingRules(
                rules: [.init(matchers: [.domainSuffix(["a\nb"])], decision: .direct)])),
            .invalidValue(index: 0, value: "a\nb"))
    }

    func testLimitsAreEnforced() throws {
        let many = (0..<(RoutingRules.maxRules + 1)).map { _ in
            RoutingRules.Rule(matchers: [.privateAddress], decision: .direct)
        }
        XCTAssertEqual(try rejection(RoutingRules(rules: many)),
                       .tooManyRules(count: many.count, limit: RoutingRules.maxRules))
    }

    func testTypicalRulesAreAccepted() throws {
        XCTAssertNoThrow(try RoutingRules(
            rules: [
                .init(matchers: [.privateAddress], decision: .direct),
                .init(matchers: [.domainSuffix([".ru", ".su", ".рф"])], decision: .direct),
                .init(matchers: [.ruleSet(["geoip-ru"])], decision: .direct),
                .init(matchers: [.ipCIDR(["150.171.109.0/24", "2001:db8::/32", "1.2.3.4"])],
                      decision: .direct),
            ],
            ruleSets: [.init(tag: "geoip-ru",
                             url: "https://github.com/SagerNet/sing-geoip/raw/rule-set/geoip-ru.srs")]
        ).validate())
    }

    // MARK: - Адреса

    /// Что настоящий backend принял и отверг в `ip_cidr`. Как и когда снято —
    /// в полях самой фикстуры.
    private struct BackendVerdicts: Decodable {
        let captured: String
        let backend: String
        let accepted: [String]
        let rejected: [String]
    }

    private func backendVerdicts() throws -> BackendVerdicts {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ip_cidr_backend_verdicts",
                                                  withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(BackendVerdicts.self, from: Data(contentsOf: url))
    }

    private func rejection(ofAddress value: String) -> SpecRejection? {
        do {
            try RoutingRules(rules: [.init(matchers: [.ipCIDR([value])], decision: .direct)]).validate()
            return nil
        } catch {
            return error
        }
    }

    func testEveryAddressTheBackendRejectsIsRejectedHere() throws {
        // Непринятый `ip_cidr` — FATAL backend'а при старте туннеля, то есть
        // «редактор принял, движок отверг» и отказ всех правил разом.
        let verdicts = try backendVerdicts()
        for value in verdicts.rejected {
            XCTAssertEqual(rejection(ofAddress: value), .invalidValue(index: 0, value: value),
                           "\(verdicts.backend) отвергает «\(value)»")
        }
    }

    func testEveryAddressTheBackendAcceptsIsAcceptedHere() throws {
        // Зона (`fe80::1%en0`) не поддерживается намеренно — см. `IPCIDR`.
        let verdicts = try backendVerdicts()
        for value in verdicts.accepted where !value.contains("%") {
            XCTAssertNil(rejection(ofAddress: value), "\(verdicts.backend) принимает «\(value)»")
        }
    }

    func testAnAddressWithAZoneIsRejectedOnPurpose() throws {
        let zoned = try backendVerdicts().accepted.filter { $0.contains("%") }
        XCTAssertFalse(zoned.isEmpty, "в фикстуре нет адреса с зоной — проверять нечего")
        for value in zoned {
            XCTAssertEqual(rejection(ofAddress: value), .invalidValue(index: 0, value: value))
        }
    }

    // MARK: - Хранение

    func testFileFormatIsReadableAndCarriesNoIdentifiers() throws {
        // Файл правил правят и руками тоже. Синтезированный Codable дал бы
        // `{"domainSuffix":{"_0":[…]}}`, а `id` требовал бы вписывать UUID.
        let rules = RoutingRules(
            rules: [.init(matchers: [.domainSuffix([".ru"])], decision: .direct)],
            ruleSets: [.init(tag: "geoip-ru", url: "https://a/1.srs")])
        let text = String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)

        XCTAssertTrue(text.contains(#""kind":"domainSuffix""#), text)
        XCTAssertFalse(text.lowercased().contains(#""id""#), "идентификаторы списка на диск не едут")

        let back = try JSONDecoder().decode(RoutingRules.self, from: Data(text.utf8))
        XCTAssertEqual(back.rules.first?.matchers, rules.rules.first?.matchers)
        XCTAssertEqual(back.ruleSets.first?.tag, "geoip-ru")
        XCTAssertEqual(back.ruleSets.first?.updateIntervalDays, 7, "период по умолчанию")
    }

    func testAddressesAreWrittenLikeEveryOtherCondition() throws {
        let text = #"""
        {"rules":[{"matchers":[{"kind":"ipCIDR","values":["150.171.109.0/24"]}],"decision":"direct"}],
         "ruleSets":[],"fallback":"vpn"}
        """#
        let rules = try JSONDecoder().decode(RoutingRules.self, from: Data(text.utf8))
        XCTAssertEqual(rules.rules.first?.matchers, [.ipCIDR(["150.171.109.0/24"])])

        let back = String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)
        XCTAssertTrue(back.contains(#""kind":"ipCIDR""#), back)
    }
}
