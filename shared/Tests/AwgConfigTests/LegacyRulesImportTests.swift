import XCTest
import AwgDomain
@testable import AwgConfig

/// Перевод правил со старого формата.
///
/// Работает ровно один раз на пользователя, и переделать его потом будет нельзя:
/// исходный файл к тому моменту уже заменён. Поэтому проверяется дословно на том,
/// что лежит у людей на диске.
final class LegacyRulesImportTests: XCTestCase {

    func testTheRealUserFileSurvivesTheTranslationWithoutLosses() {
        // Дословная копия профиля пользователя на 2026-09-12. Если перевод этого
        // файла начнёт что-то терять, узнать об этом надо здесь, а не после того,
        // как трафик ушёл не туда.
        let result = LegacyRulesImport.convert("""
        {
          "rules": [
            { "ip_is_private": true, "outbound": "direct" },
            { "domain_suffix": [".ru", ".su", ".рф"], "outbound": "direct" },
            { "rule_set": ["geoip-ru"], "outbound": "direct" }
          ],
          "rule_set": [
            {
              "type": "remote",
              "tag": "geoip-ru",
              "format": "binary",
              "url": "https://github.com/SagerNet/sing-geoip/raw/rule-set/geoip-ru.srs",
              "http_client": { "domain_resolver": { "server": "local" } },
              "update_interval": "7d"
            }
          ],
          "final": "vpn"
        }
        """)

        XCTAssertEqual(result.warnings, [], "перевод обязан быть полным")
        XCTAssertEqual(result.rules.rules.map(\.matchers), [
            [.privateAddress],
            [.domainSuffix([".ru", ".su", ".рф"])],
            [.ruleSet(["geoip-ru"])],
        ])
        XCTAssertEqual(result.rules.rules.map(\.decision), [.direct, .direct, .direct])
        XCTAssertEqual(result.rules.fallback, .vpn)
        XCTAssertEqual(result.rules.ruleSets.map(\.tag), ["geoip-ru"])
        XCTAssertEqual(result.rules.ruleSets.first?.updateIntervalDays, 7)
        XCTAssertNoThrow(try result.rules.validate())
    }

    func testServiceRulesAreDroppedBecauseTheRendererAlwaysAddsThem() {
        // `sniff` и `hijack-dns` старый рендерер тоже дописывал принудительно, так
        // что их исчезновение из файла поведения не меняет.
        let result = LegacyRulesImport.convert("""
        {"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"}],"final":"vpn"}
        """)
        XCTAssertEqual(result.rules.rules.count, 0)
        XCTAssertEqual(result.warnings, [])
    }

    func testRejectActionBecomesADecision() {
        let result = LegacyRulesImport.convert("""
        {"rules":[{"rule_set":["ads"],"action":"reject"}],
         "rule_set":[{"type":"remote","tag":"ads","url":"https://a/ads.srs"}]}
        """)
        XCTAssertEqual(result.rules.rules.first?.decision, .reject)
        XCTAssertEqual(result.warnings, [])
    }

    // MARK: - Что не переносится, о том говорим вслух

    func testALocalRuleSetIsDroppedLoudly() {
        // Тот самый случай, ради которого существовал санитайзер: `type: local`
        // читал произвольный файл от имени root. Молча выбросить его нельзя —
        // пользователь должен понять, почему правило перестало работать.
        let result = LegacyRulesImport.convert("""
        {"rules":[{"rule_set":["mine"],"outbound":"direct"}],
         "rule_set":[{"type":"local","tag":"mine","path":"/tmp/mine.srs"}]}
        """)
        XCTAssertTrue(result.rules.ruleSets.isEmpty)
        XCTAssertTrue(result.warnings.contains { $0.contains("mine") && $0.contains("локальные") },
                      "о потере надо сказать: \(result.warnings)")
        // И оставшаяся ссылка в никуда тоже названа.
        XCTAssertTrue(result.warnings.contains { $0.contains("неизвестный набор") },
                      result.warnings.joined(separator: "; "))
    }

    func testAnUnsupportedConditionIsReportedRatherThanIgnored() {
        let result = LegacyRulesImport.convert("""
        {"rules":[{"domain_suffix":[".ru"],"process_name":["curl"],"outbound":"direct"}]}
        """)
        XCTAssertEqual(result.rules.rules.first?.matchers, [.domainSuffix([".ru"])])
        XCTAssertTrue(result.warnings.contains { $0.contains("process_name") },
                      result.warnings.joined(separator: "; "))
    }

    func testARuleThatLosesEveryConditionIsDroppedLoudly() {
        // Иначе оно превратилось бы в правило без условий, то есть в «всё сюда».
        let result = LegacyRulesImport.convert("""
        {"rules":[{"process_name":["curl"],"outbound":"direct"}]}
        """)
        XCTAssertTrue(result.rules.rules.isEmpty)
        XCTAssertEqual(result.warnings.count, 2, result.warnings.joined(separator: "; "))
    }

    func testGarbageGivesEmptyRulesAndSaysSo() {
        let result = LegacyRulesImport.convert("{ not json")
        XCTAssertEqual(result.rules, .empty)
        XCTAssertFalse(result.warnings.isEmpty)
    }

    func testAnUnknownOutboundBecomesTheTunnelAndIsReported() {
        // Молчаливая замена отправила бы трафик мимо туннеля.
        let result = LegacyRulesImport.convert("""
        {"rules":[{"domain_suffix":[".ru"],"outbound":"proxy-a"}]}
        """)
        XCTAssertEqual(result.rules.rules.first?.decision, .vpn)
        XCTAssertTrue(result.warnings.contains { $0.contains("proxy-a") })
    }
}
