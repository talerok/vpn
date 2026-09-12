import AppKit
import SwiftUI
import Combine
import AwgDomain

/// Иконка в menu bar с цветовой индикацией и быстрым меню.
@MainActor
public final class MenuBarController: ObservableObject {
    public init() {}

    private var statusItem: NSStatusItem?
    private weak var tunnel: TunnelStore?
    private weak var profiles: ProfileStore?
    private var cancellables: Set<AnyCancellable> = []

    public func install(tunnel: TunnelStore, profiles: ProfileStore) {
        // Защита от повторной установки: WindowGroup.onAppear может выстрелить
        // несколько раз (например, при переключении Spaces или sleep/wake).
        // Без этого получится несколько NSStatusItem'ов (дублирующиеся иконки)
        // и накопление подписок Combine.
        if statusItem != nil {
            self.tunnel = tunnel
            self.profiles = profiles
            updateIcon()
            rebuildMenu()
            return
        }
        self.tunnel = tunnel
        self.profiles = profiles
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        rebuildMenu()
        updateIcon()

        tunnel.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon(); self?.rebuildMenu() }
            .store(in: &cancellables)
        profiles.$activeID
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildMenu() }
            .store(in: &cancellables)
    }

    private func updateIcon() {
        guard let item = statusItem, let tunnel else { return }
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let symbolName = "circle.fill"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AwgRoute status")?
            .withSymbolConfiguration(cfg)
        image?.isTemplate = false
        let tinted = image?.tinted(with: color(for: tunnel))
        item.button?.image = tinted
        item.button?.toolTip = "AwgRoute — \(title(for: tunnel))"
    }

    /// Цвет и подпись считаются от СВЯЗИ, а не только от фазы.
    ///
    /// Пока связи с движком нет, состояния туннеля мы не знаем. Раньше `nil`
    /// схлопывался в `.down`: демон перезапускался при обновлении, туннель
    /// продолжал работать, а иконка становилась серой и меню предлагало
    /// «Connect» — то есть статус-бар прямо врал о том, идёт трафик через VPN
    /// или нет. Неизвестность показываем неизвестностью.
    private func color(for tunnel: TunnelStore) -> NSColor {
        guard tunnel.isEngineAvailable else { return .systemGray.withAlphaComponent(0.4) }
        switch tunnel.phase {
        case .down:                       return .systemGray
        case .activating, .deactivating:  return .systemYellow
        case .up:                         return .systemGreen
        case .failed:                     return .systemRed
        }
    }

    private func title(for tunnel: TunnelStore) -> String {
        tunnel.isEngineAvailable ? EngineText.label(tunnel.phase) : EngineText.label(tunnel.link)
    }

    private func rebuildMenu() {
        guard let item = statusItem, let tunnel else { return }
        let menu = NSMenu()
        menu.addItem(.disabled("AwgRoute — \(title(for: tunnel))"))
        if let active = profiles?.activeProfile {
            menu.addItem(.disabled("Profile: \(active.name)"))
        } else {
            menu.addItem(.disabled("No active profile"))
        }
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: toggleTitle(),
                                action: #selector(toggleConnect),
                                keyEquivalent: "")
        toggle.target = self
        toggle.isEnabled = canToggle()
        menu.addItem(toggle)

        menu.addItem(.separator())
        let show = NSMenuItem(title: "Show Window", action: #selector(showWindow), keyEquivalent: "")
        show.target = self; menu.addItem(show)

        let quit = NSMenuItem(title: "Quit AwgRoute", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        item.menu = menu
    }

    /// Заголовок отражает ЖЕЛАЕМОЕ состояние, а не фактическое: пока движок
    /// переподключается после сбоя, «Disconnect» остаётся осмысленным действием,
    /// а «Connect» — нет.
    private func toggleTitle() -> String {
        guard let tunnel else { return "Connect" }
        return tunnel.desired.isUp ? "Disconnect" : "Connect"
    }

    /// Переходная фаза команду НЕ запрещает.
    ///
    /// Так записано в контракте фазы: команды принимает сверяющий цикл, а не
    /// транспорт, и фаза существует только для индикации. Запрет здесь оборачивался
    /// мёртвой кнопкой: при неподнимающемся профиле движок ходит по кругу
    /// «активация → отказ → активация», и отменить заказ можно было, только попав
    /// в короткое окно отказа.
    private func canToggle() -> Bool {
        guard let tunnel, tunnel.isEngineAvailable, !tunnel.isBusy else { return false }
        return tunnel.desired.isUp || profiles?.activeProfile != nil
    }

    @objc private func toggleConnect() {
        guard let tunnel, let profiles else { return }
        Task {
            if tunnel.desired.isUp { await tunnel.disconnect() }
            else { await tunnel.connect(profile: profiles.activeProfile) }
        }
    }

    @objc private func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        // Сначала пробуем поднять существующее окно — фильтруем служебные NSStatusBar/NSPanel.
        for w in NSApp.windows where w.canBecomeKey && w.isVisible {
            w.makeKeyAndOrderFront(nil)
            return
        }
        // Все окна закрыты (LSUIElement=false + пользователь нажал ⌘W).
        // Re-open через NSWorkspace — macOS обнаружит уже работающий процесс,
        // вызовет applicationShouldHandleReopen и SwiftUI пересоздаст WindowGroup.
        NSWorkspace.shared.open(Bundle.main.bundleURL)
    }
}

private extension NSMenuItem {
    static func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}

private extension NSImage {
    /// Перекрасить SF-символ в нужный цвет.
    func tinted(with color: NSColor) -> NSImage {
        let result = NSImage(size: size, flipped: false) { rect in
            self.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        result.isTemplate = false
        return result
    }
}
