import Foundation
import AwgDomain

/// Внешний адрес и время работы соединения.
///
/// Счётчик скорости отсюда убран вместе с управляющим API backend'а: ради байтов
/// в секунду на loopback висел интерфейс, показывающий адреса назначения всего
/// трафика и позволяющий менять роутинг, а его токен ездил в снимке состояния.
@MainActor
public final class Telemetry: ObservableObject {

    @Published public private(set) var externalIP: String? = nil
    @Published public private(set) var uptime: TimeInterval = 0
    private var connectedAt: Date? = nil
    private var ipTask: Task<Void, Never>? = nil
    private var uptimeTimer: Task<Void, Never>? = nil
    private let source: PublicAddressSource
    private var connectedSince: Date?

    private var lifecycleTask: Task<Void, Never>?

    /// Телеметрия включается и выключается сама, по потоку точек подключения.
    ///
    /// Раньше её включала отдельная проводка в делегате приложения, подписанная на
    /// состояние туннеля: «когда» и «чем» жили в разных местах, и секрет — в третьем.
    public init(source: PublicAddressSource,
                links: @escaping @Sendable () -> AsyncStream<Date?>) {
        self.source = source
        lifecycleTask = Task { [weak self] in
            for await link in links() {
                guard let self else { return }
                if let link { self.start(link) } else { self.stop() }
            }
        }
    }

    deinit { lifecycleTask?.cancel() }

    private func start(_ since: Date) {
        guard connectedSince != since else { return }
        connectedSince = since
        // Отсчёт от момента, который сообщил движок, а не от того, когда мы
        // об этом узнали.
        connectedAt = since
        uptime = 0
        externalIP = nil
        startUptimeTimer()
        // Авто-обновление: ждём пока туннель полностью поднимется + DNS прогреется.
        refreshExternalIP(initialDelay: 4)
    }

    private func stop() {
        ipTask?.cancel(); ipTask = nil
        uptimeTimer?.cancel(); uptimeTimer = nil
        connectedSince = nil
        connectedAt = nil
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

    static func formatUptime(_ t: TimeInterval) -> String {
        let s = Int(t)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
        return String(format: "%d:%02d", m, sec)
    }
}
