import XCTest
@testable import AwgEngineCore

/// Разбор вывода backend'а.
///
/// Это то, что пользователь читает вместо «конфиг не принят»: единственная строка,
/// объясняющая отказ. Функция чистая, а цена ошибки в ней — бесполезное сообщение
/// в момент, когда человек и так не понимает, что происходит.
final class BackendOutputTests: XCTestCase {

    func testPicksTheFatalLineOutOfNoise() {
        let output = """
        INFO[0000] router: loaded rule-set
        INFO[0000] inbound/tun: started
        FATAL[0000] decode config: json: unknown field "geoip"
        INFO[0000] shutting down
        """
        XCTAssertEqual(BackendProcess.explain(output),
                       #"FATAL[0000] decode config: json: unknown field "geoip""#)
    }

    func testStripsANSIColours() {
        // Backend раскрашивает вывод, и в интерфейс уезжали управляющие
        // последовательности вперемешку с текстом.
        let coloured = "\u{1b}[31mFATAL\u{1b}[0m start service: bind: address already in use"
        XCTAssertEqual(BackendProcess.explain(coloured),
                       "FATAL start service: bind: address already in use")
    }

    func testFallsBackToTheLastLineWhenNothingIsFatal() {
        // Отказ без слова FATAL всё равно надо чем-то объяснить.
        XCTAssertEqual(BackendProcess.explain("first\nsomething went wrong"),
                       "something went wrong")
    }

    func testEmptyOutputStillSaysSomething() {
        XCTAssertEqual(BackendProcess.explain(""), "configuration rejected")
    }

    func testOverlongLineIsTruncated() {
        // Строка уезжает в интерфейс: мегабайтный дамп там не поместится.
        let long = "FATAL " + String(repeating: "x", count: 1000)
        let explained = BackendProcess.explain(long)
        XCTAssertLessThanOrEqual(explained.count, 301)
        XCTAssertTrue(explained.hasSuffix("…"))
    }
}
