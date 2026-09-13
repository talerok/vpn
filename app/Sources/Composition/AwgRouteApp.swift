import SwiftUI
import AwgPresentation
import AwgComposition

@main
struct AwgRouteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @StateObject private var profiles: ProfileStore
    @StateObject private var rules: RulesStore
    @StateObject private var tunnel: TunnelStore
    @StateObject private var logs: LogViewModel
    @StateObject private var telemetry: Telemetry
    @StateObject private var engine: EngineStore
    @StateObject private var menuBar = MenuBarController()

    init() {
        let container = AppContainer()
        _profiles  = StateObject(wrappedValue: container.profiles)
        _rules     = StateObject(wrappedValue: container.rules)
        _tunnel    = StateObject(wrappedValue: container.tunnel)
        _logs      = StateObject(wrappedValue: container.logs)
        _telemetry = StateObject(wrappedValue: container.telemetry)
        _engine    = StateObject(wrappedValue: container.engine)
    }

    var body: some Scene {
        WindowGroup("AwgRoute") {
            ContentView()
                .environmentObject(profiles)
                .environmentObject(rules)
                .environmentObject(tunnel)
                .environmentObject(logs)
                .environmentObject(telemetry)
                .environmentObject(engine)
                .frame(minWidth: 820, minHeight: 560)
                .onAppear { menuBar.install(tunnel: tunnel, profiles: profiles) }
                .task {
                    // Установка идёт ПЕРВОЙ: без движка приложение не может ничего,
                    // а автоматика, которая раньше запускалась до неё, на первом
                    // запуске просто не включалась — и не включалась до перезапуска.
                    await engine.installIfNeededOnLaunch()
                    await tunnel.refresh()
                    // Если движок перезапускался, пока приложения не было, он держит
                    // туннель, но не знает, чей он. Возвращаем определённость командой
                    // `claim`: при несовпадении с выбранным профилем она не трогает
                    // работающий туннель, и решать остаётся человеку.
                    await tunnel.claimIfAdopted(profile: profiles.activeProfile)
                }
        }
        .windowResizability(.contentSize)
    }
}
