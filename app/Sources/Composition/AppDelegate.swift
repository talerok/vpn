import AppKit

/// Единственная обязанность: не дать запуститься второму экземпляру.
///
/// Раньше делегат ещё и гасил туннель при выходе, и связывал телеметрию с
/// состоянием. Первое было прямым противоречием: смысл демона в том, чтобы туннель
/// переживал приложение, — а выход из окна гасил его синхронной командой мимо всех
/// слоёв, с таймаутом короче, чем движку нужно на остановку. Второе — политика,
/// которой место не в делегате.
///
/// Закрытие приложения теперь не меняет желаемое состояние. Отключение — это
/// отдельное решение пользователя, и принимает он его кнопкой.
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// Проверяем ДО полного запуска, чтобы не создать второй NSStatusItem.
    func applicationWillFinishLaunching(_ notification: Notification) {
        let me = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.awgroute.app"
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == bundleID && $0.processIdentifier != me
        }
        guard let existing = others.first else { return }
        if #available(macOS 14.0, *) { existing.activate() } else { existing.activate(options: []) }
        NSApp.terminate(nil)
    }

    /// Живём в menu bar: закрытое окно — не повод выходить.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for window in sender.windows where window.canBecomeKey {
                window.makeKeyAndOrderFront(nil)
                return true
            }
        }
        return true
    }
}
