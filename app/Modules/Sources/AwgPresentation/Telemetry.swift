import Foundation
import AwgDomain

/// Текущий внешний IP, аптайм соединения, скорость RX/TX.
@MainActor
public final class Telemetry: ObservableObject {

    @Published public private(set) var externalIP: String? = nil
    @Published public private(set) var uptime: TimeInterval = 0
    @Published public private(set) var upBps: UInt64 = 0
    @Published public private(set) var downBps: UInt64 = 0

    private var connectedAt: Date? = nil
    private var trafficTask: Task<Void, Never>? = nil
    private var ipTask: Task<Void, Never>? = nil
    private var uptimeTimer: Task<Void, Never>? = nil
    private let source: TelemetrySource
    private var link: TunnelStore.TelemetryLink?

    private var lifecycleTask: Task<Void, Never>?

    /// Телеметрия включается и выключается сама, по потоку точек подключения.
    ///
    /// Раньше её включала отдельная проводка в делегате приложения, подписанная на
    /// состояние туннеля: «когда» и «чем» жили в разных местах, и секрет — в третьем.
    public init(source: TelemetrySource,
                links: @escaping @Sendable () -> AsyncStream<TunnelStore.TelemetryLink?>) {
        self.source = source
        lifecycleTask = Task { [weak self] in
            for await link in links() {
                guard let self else { return }
                if let link { self.start(link) } else { self.stop() }
            }
        }
    }

    deinit { lifecycleTask?.cancel() }

    private func start(_ link: TunnelStore.TelemetryLink) {
        guard self.link != link else { return }
        self.link = link
        // Отсчёт от момента, который сообщил движок, а не от того, когда мы
        // об этом узнали.
        connectedAt = link.since
        uptime = 0
        externalIP = nil
        startUptimeTimer()
        startTrafficStream()
        // Авто-обновление: ждём пока туннель полностью поднимется + DNS прогреется.
        refreshExternalIP(initialDelay: 4)
    }

    private func stop() {
        trafficTask?.cancel(); trafficTask = nil
        ipTask?.cancel(); ipTask = nil
        uptimeTimer?.cancel(); uptimeTimer = nil
        link = nil
        connectedAt = nil
        upBps = 0; downBps = 0
        externalIP = nil
        uptime = 0
    }

    private func startUptimeTimer() {
        uptimeTimer?.cancel()
        let start = connectedAt ?? Date()
        uptimeTimer = Task { [weak self] in
            // 1 Hz: UI отображает уптайм с точностью до секунды,
            // частить SwiftUI re-render'ами нет смысла.
            while !Task.isCancelled {
                self?.uptime = Date().timeIntervalSince(start)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
    private func startTrafficStream() {
        trafficTask?.cancel()
        guard let link else { return }
        let stream = source.traffic(endpoint: link.endpoint)
        trafficTask = Task { [weak self] in
            for await sample in stream {
                self?.upBps = sample.up
                self?.downBps = sample.down
            }
        }
    }

    /// `initialDelay` > 0 — для автозапуска после connect (даём DNS прогреться).
    /// Кнопка Refresh в UI вызывает без задержки.
    /// `initialDelay` > 0 — для автозапуска после connect: даём DNS прогреться.
    public func refreshExternalIP(initialDelay: TimeInterval = 0) {
        ipTask?.cancel()
        ipTask = Task { [weak self] in
            if initialDelay > 0 { try? await Task.sleep(for: .seconds(initialDelay)) }
            guard let ip = await self?.source.externalIP() else { return }
            self?.externalIP = ip
        }
    }

    static func formatBytesPerSec(_ bps: UInt64) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var v = Double(bps), i = 0
        while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
        return String(format: "%.1f %@", v, units[i])
    }
    static func formatUptime(_ t: TimeInterval) -> String {
        let s = Int(t)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%d:%02d", m, sec)
    }
}
