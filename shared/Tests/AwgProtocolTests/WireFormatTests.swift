import XCTest
import AwgDomain
@testable import AwgProtocol

/// Эталон провода.
///
/// Тела сообщений описаны типами домена, а версия протокола — константой в другом
/// модуле. Ничто не связывает изменение типа с изменением версии: добавили поле в
/// сущность — форма сообщения поехала молча, а установленный демон продолжает
/// принимать его как совместимое и просто игнорирует новое.
///
/// Эталон закрывает именно это. Он не запрещает менять форму — он требует делать
/// это осознанно: тест краснеет, и приходится решить, нужен ли бамп версии.
final class WireFormatTests: XCTestCase {

    private let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let epoch = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private let moment = Date(timeIntervalSince1970: 1_700_000_000)

    private func json(_ value: some Encodable) throws -> String {
        String(decoding: try EngineProtocol.Codec.encoder().encode(value), as: UTF8.self)
    }

    func testClientMessageShapeIsPinned() throws {
        var message = EngineProtocol.ClientMessage(id: id, command: .query)
        message.protocolVersion = 4
        XCTAssertEqual(try json(message), """
        {"command":{"query":{}},"id":"11111111-2222-3333-4444-555555555555","protocolVersion":4}
        """.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testSnapshotShapeIsPinned() throws {
        let snapshot = EngineSnapshot(
            epoch: epoch,
            generation: 7,
            desired: .up(profileID: id, profileName: "office"),
            phase: .up(pid: 4242, since: moment),
            telemetry: TelemetryEndpoint(address: "127.0.0.1:9090", secret: "s"),
            engine: EngineInfo(pid: 1, startedAt: moment, protocolVersion: 4,
                               backendVersion: "amnezia-box 1.14.0"))

        XCTAssertEqual(try json(EngineProtocol.ServerMessage.event(snapshot)), """
        {"event":{"_0":{"desired":{"up":{"profileID":"11111111-2222-3333-4444-555555555555",\
        "profileName":"office"}},"engine":{"backendVersion":"amnezia-box 1.14.0",\
        "pid":1,"protocolVersion":4,"startedAt":"2023-11-14T22:13:20Z"},"epoch":\
        "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","generation":7,"phase":{"up":\
        {"pid":4242,"since":"2023-11-14T22:13:20Z"}},"telemetry":\
        {"address":"127.0.0.1:9090","secret":"s"}}}}
        """.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func testVersionIsStampedOnEveryClientMessage() {
        XCTAssertEqual(EngineProtocol.ClientMessage(command: .query).protocolVersion,
                       EngineProtocol.version)
    }
}
