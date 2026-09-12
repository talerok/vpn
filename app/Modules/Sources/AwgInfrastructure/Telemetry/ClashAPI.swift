import Foundation
import AwgDomain

/// Клиент управляющего API, которое выставляет amnezia-box.
///
/// Адрес и секрет приходят параметром: их знает тот, кто собрал конфиг, то есть
/// движок, и он же сообщает их в снимке состояния. Раньше секрет заранее генерировало
/// приложение и держало в общем объекте — при неудачном применении конфига оно
/// оставалось с секретом, которого backend никогда не видел, и телеметрия молча
/// умирала до следующего переподключения.
public struct ClashAPI: TelemetrySource {

    private let reconnectDelay: Duration

    public init(reconnectDelay: Duration = .seconds(2)) {
        self.reconnectDelay = reconnectDelay
    }

    public func traffic(endpoint: TelemetryEndpoint) -> AsyncStream<TrafficSample> {
        AsyncStream { continuation in
            let delay = reconnectDelay
            let task = Task {
                while !Task.isCancelled {
                    await Self.streamTraffic(endpoint: endpoint) { continuation.yield($0) }
                    guard !Task.isCancelled else { break }
                    try? await Task.sleep(for: delay)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Внешний IP — признак того, что трафик действительно идёт через туннель.
    public func externalIP() async -> String? {
        for source in ["https://api.ipify.org", "https://ifconfig.me/ip"] {
            guard let url = URL(string: source) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let text = String(data: data, encoding: .utf8)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.count <= 45,
                  text.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == ":" })
            else { continue }
            return text
        }
        return nil
    }

    // MARK: - Private

    private static func streamTraffic(endpoint: TelemetryEndpoint,
                                      yield: @Sendable @escaping (TrafficSample) -> Void) async {
        guard var components = URLComponents(string: "http://\(endpoint.address)") else { return }
        components.scheme = "ws"
        components.path = "/traffic"
        guard let url = components.url else { return }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")

        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: request)
        task.resume()
        defer {
            task.cancel(with: .goingAway, reason: nil)
            // Без инвалидации сессия держит свою очередь и пул соединений. Цикл
            // переподключения создаёт её каждые две секунды: при недоступном
            // управляющем API это тридцать утёкших сессий в минуту.
            session.invalidateAndCancel()
        }

        while !Task.isCancelled {
            guard let message = try? await task.receive() else { return }
            let text: String
            switch message {
            case .string(let value): text = value
            case .data(let data):    text = String(decoding: data, as: UTF8.self)
            @unknown default:        continue
            }
            guard let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let up = (object["up"] as? NSNumber)?.uint64Value,
                  let down = (object["down"] as? NSNumber)?.uint64Value
            else { continue }
            yield(TrafficSample(up: up, down: down))
        }
    }
}
