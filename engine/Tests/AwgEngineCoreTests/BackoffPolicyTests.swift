import XCTest
@testable import AwgEngineCore

final class BackoffPolicyTests: XCTestCase {

    func testFirstAttemptWaitsTheInitialDelay() {
        XCTAssertEqual(BackoffPolicy.default.delay(attempt: 1).inSeconds, 2, accuracy: 0.001)
    }

    func testDelayGrowsAndIsCapped() {
        let policy = BackoffPolicy.default
        XCTAssertEqual(policy.delay(attempt: 2).inSeconds, 4, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 3).inSeconds, 8, accuracy: 0.001)
        // Потолок нужен, чтобы демон продолжал пытаться бесконечно, но не чаще
        // разумного: пользователь, вернувшийся из самолёта, должен получить туннель
        // в течение минуты, а не через сутки экспоненты.
        XCTAssertEqual(policy.delay(attempt: 20).inSeconds, 60, accuracy: 0.001)
    }

    func testSubSecondDelaysSurvive() {
        // `Duration.components.seconds` отбрасывает дробную часть — на этом легко
        // получить нулевую паузу и цикл, крутящийся вхолостую.
        let policy = BackoffPolicy(initial: .milliseconds(50), multiplier: 2, maximum: .seconds(1))
        XCTAssertEqual(policy.delay(attempt: 1).inSeconds, 0.05, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 2).inSeconds, 0.1, accuracy: 0.001)
    }
}
