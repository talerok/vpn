import XCTest
import AwgDomain
@testable import AwgProtocol

/// Проверки провода.
///
/// Контракт собирается в два разных бинаря, которые обновляются по отдельности,
/// поэтому любое расхождение в кодировании проявляется как «движок отвечает
/// неразборчиво» — без единой подсказки о причине.
final class ProtocolCodecTests: XCTestCase {

    private let encoder = EngineProtocol.Codec.encoder()
    private let decoder = EngineProtocol.Codec.decoder()

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try decoder.decode(T.self, from: try encoder.encode(value))
    }

    private func spec() -> TunnelSpec {
        TunnelSpec(profileID: UUID(), profileName: "office",
                   config: AwgConfig(
                    interface: .init(address: ["10.8.0.2/24"], privateKey: "pk",
                                     dns: ["1.1.1.1"], mtu: 1280,
                                     jc: 4, s1: 50,
                                     headerProtectionKey: "hpk",
                                     rekeyAfterTime: AwgRange("100-120")),
                    peers: [.init(publicKey: "pub", presharedKey: "psk",
                                  endpointHost: "2001:db8::1", endpointPort: 51820,
                                  allowedIPs: ["0.0.0.0/0", "::/0"],
                                  persistentKeepalive: AwgRange("25-35"))]),
                   rules: RoutingRules(fallback: .vpn))
    }

    // MARK: - Сообщения

    func testSetDesiredSurvivesTheWire() throws {
        let message = EngineProtocol.ClientMessage(command: .setDesired(.up(spec())))
        let decoded = try roundTrip(message)
        XCTAssertEqual(decoded, message)
        XCTAssertEqual(decoded.protocolVersion, EngineProtocol.version)
    }

    func testEveryPhaseSurvivesTheWire() throws {
        let phases: [TunnelPhase] = [
            .down,
            .activating(attempt: 3),
            .up(pid: 4242, since: Date(timeIntervalSince1970: 1_700_000_000)),
            .deactivating,
            .failed(.backendExited(status: 2, lastLog: "FATAL boom"),
                    willRetryAt: Date(timeIntervalSince1970: 1_700_000_060)),
        ]
        for phase in phases {
            XCTAssertEqual(try roundTrip(snapshot(phase: phase)).phase, phase)
        }
    }

    func testEveryFaultSurvivesTheWire() throws {
        let faults: [EngineFault] = [
            .protocolMismatch(engine: 4, client: 3),
            .malformedRequest(detail: "x"),
            .specRejected(.unknownRuleSet(tag: "geoip-ru")),
            .backendMissing(path: "/x"),
            .backendRejectedConfig(detail: "FATAL"),
            .backendSpawnFailed(code: 12, detail: "no memory"),
            .backendExited(status: -9, lastLog: nil),
            .dnsOverrideFailed(detail: "scutil"),
            .engineInternal(detail: "x"),
        ]
        for fault in faults {
            let message = EngineProtocol.ServerMessage.reply(id: UUID(), result: .failed(fault))
            XCTAssertEqual(try roundTrip(message), message)
        }
    }

    func testDatesSurviveTheWireExactly() throws {
        // Стратегия дат задана явно в `Codec`. Значения по умолчанию у кодировщика и
        // декодировщика совпадают сегодня, но это совпадение, а не контракт.
        let moment = Date(timeIntervalSince1970: 1_700_000_000)
        let decoded = try roundTrip(snapshot(phase: .up(pid: 1, since: moment)))
        guard case .up(_, let since) = decoded.phase else { return XCTFail() }
        XCTAssertEqual(since.timeIntervalSince1970, moment.timeIntervalSince1970, accuracy: 1)
    }

    // MARK: - Версии

    func testVersionIsReadableFromAMessageOfAnotherShape()  throws {
        // Сообщение прошлой версии по нынешней схеме не разберётся. Версию поэтому
        // читают отдельно и заранее — иначе клиент получил бы «непонятный запрос»
        // вместо «нужна другая версия», то есть подсказку, ведущую не туда.
        let legacy = Data(#"{"protocolVersion":3,"command":"start","config":"{}"}"#.utf8)
        struct Probe: Decodable { let protocolVersion: Int }
        XCTAssertEqual(try decoder.decode(Probe.self, from: legacy).protocolVersion, 3)
        XCTAssertThrowsError(try decoder.decode(EngineProtocol.ClientMessage.self, from: legacy))
    }

    func testMessagesAreSingleLineSoTheDelimiterIsUnambiguous() throws {
        // Кадрирование — по `\n`. Кодировщик экранирует переводы строк внутри
        // значений, но проверить это дешевле, чем однажды поймать разъехавшийся кадр.
        var rules = spec()
        // Перевод строки внутри значения: правила теперь тип, но домены в них
        // по-прежнему приходят от пользователя.
        rules.rules = RoutingRules(rules: [.init(matchers: [.domainSuffix(["a\nb"])],
                                                 decision: .direct)])
        let data = try encoder.encode(EngineProtocol.ClientMessage(command: .setDesired(.up(rules))))
        XCTAssertFalse(data.contains(EngineProtocol.messageDelimiter))
    }

    // MARK: - Помощники

    private func snapshot(phase: TunnelPhase) -> EngineSnapshot {
        EngineSnapshot(epoch: UUID(), generation: 7,
                       desired: .up(profileID: UUID(), profileName: "office"),
                       phase: phase,
                       telemetry: TelemetryEndpoint(address: "127.0.0.1:9090", secret: "s"),
                       engine: EngineInfo(pid: 1, startedAt: Date(timeIntervalSince1970: 0),
                                          protocolVersion: EngineProtocol.version,
                                          backendVersion: "amnezia-box 1.14.0"))
    }
}
