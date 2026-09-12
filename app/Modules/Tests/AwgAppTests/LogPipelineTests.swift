import XCTest
import AwgDomain
@testable import AwgPresentation

/// Строки backend'а доезжают до панели.
///
/// Раньше здесь проверялся файловый хвостовик со всей его механикой: слежение за
/// инодом, усечение, ротация, фаза туннеля как признак «пора цепляться». Всё это
/// удалено вместе с самой затеей читать чужой файл — строки печатает процесс,
/// которым владеет демон, и он же их раздаёт. Осталось то, за что панель отвечает:
/// показать пришедшее и не расти без предела.
final class LogPipelineTests: XCTestCase {

    @MainActor
    func testLinesFromTheEngineReachThePanel() async throws {
        let (stream, cont) = AsyncStream<[String]>.makeStream()
        let vm = LogViewModel(lines: { stream })

        cont.yield(["INFO started", "INFO handshake"])
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(vm.lines, ["INFO started", "INFO handshake"])
    }

    @MainActor
    func testThePanelDoesNotGrowWithoutBound() async throws {
        // Панель живёт всё время работы приложения, а backend на активном трафике
        // печатает непрерывно.
        let (stream, cont) = AsyncStream<[String]>.makeStream()
        let vm = LogViewModel(lines: { stream })

        cont.yield((0..<6_000).map { "line \($0)" })
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(vm.lines.count, 5_000)
        XCTAssertEqual(vm.lines.last, "line 5999", "выбрасывать надо старое, а не новое")
    }

    @MainActor
    func testClearEmptiesThePanelButNotTheStream() async throws {
        let (stream, cont) = AsyncStream<[String]>.makeStream()
        let vm = LogViewModel(lines: { stream })

        cont.yield(["старое"])
        try await Task.sleep(for: .milliseconds(100))
        vm.clear()
        cont.yield(["новое"])
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(vm.lines, ["новое"])
    }
}
