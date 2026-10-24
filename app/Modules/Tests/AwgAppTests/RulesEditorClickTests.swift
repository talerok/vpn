import XCTest
import AppKit
import SwiftUI
import AwgDomain
@testable import AwgPresentation

/// Клик по полю правила ставит в него каретку.
///
/// Раньше у списка правил был `.onMove`: строка целиком становилась
/// перетаскиваемой, и список забирал нажатие внутри неё: клик по полю отдавал
/// фокус списку, и набранное в поле не попадало. Стор при этом исправен, и
/// тесты стора этого не видят — поэтому здесь настоящий редактор в настоящем
/// окне.
@MainActor
final class RulesEditorClickTests: XCTestCase {

    func testClickingARuleFieldPutsTheCaretAtTheClick() throws {
        let repository = FakeRulesRepository()
        repository.rules = RoutingRules(rules: [
            .init(matchers: [.domainSuffix(["a.com"])], decision: .direct),
            .init(matchers: [.domainSuffix(["b.com"])], decision: .vpn),
        ])
        let rules = RulesStore(repository: repository, validator: FakeRulesValidator(), catalog: NoPresets())
        let window = try host(RulesEditorView().environmentObject(rules))

        for text in ["a.com", "b.com"] {
            let field = try XCTUnwrap(editableField(showing: text, in: window.contentView!),
                                      "в редакторе нет поля «\(text)»")
            click(nearTheEndOf: field, in: window)
            type("Z", in: window)
        }

        XCTAssertEqual(rules.rules.rules.map(\.matchers),
                       [[.domainSuffix(["a.comZ"])], [.domainSuffix(["b.comZ"])]])
    }

    // MARK: - Окно и события

    private struct NoPresets: PresetCatalog {
        func presets() -> [RulesPreset] { [] }
    }

    private struct NoProfiles: ProfileRepository {
        func load() throws -> ProfileLoad { ProfileLoad(profiles: []) }
        func save(_ profile: Profile) throws {}
        func delete(id: UUID) throws {}
    }

    private struct NoParser: ConfigParsing {
        func parse(_ text: String) throws -> ParsedConfig { throw CocoaError(.featureUnsupported) }
    }

    private func host(_ editor: some View) throws -> NSWindow {
        let secrets = FakeSecrets()
        let rules = FakeRulesRepository()
        let tunnel = TunnelStore(
            session: FakeEngineSession(),
            buildSpec: BuildTunnelSpec(materialize: MaterializeProfile(secrets: secrets),
                                       rules: rules, validator: FakeRulesValidator()))
        let profiles = ProfileStore(
            repository: NoProfiles(),
            importProfile: ImportProfile(parser: NoParser(), repository: NoProfiles(), secrets: secrets),
            deleteProfile: DeleteProfile(repository: NoProfiles(), secrets: secrets),
            preferences: FakePreferences())

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: editor
            .environmentObject(tunnel)
            .environmentObject(profiles))
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        addTeardownBlock { @MainActor in window.close() }
        settle()
        guard window.isKeyWindow else {
            throw XCTSkip("окно не стало ключевым — клики в нём не те, что у пользователя")
        }
        return window
    }

    private func editableField(showing text: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable, field.stringValue == text { return field }
        return view.subviews.lazy.compactMap { self.editableField(showing: text, in: $0) }.first
    }

    /// У правого края, а не в середине: каретка должна встать за текстом, в
    /// какую бы ширину ни растянулось поле.
    private func click(nearTheEndOf field: NSTextField, in window: NSWindow) {
        window.makeFirstResponder(nil)
        let point = field.convert(NSPoint(x: field.bounds.maxX - 6, y: field.bounds.midY), to: nil)
        // Через очередь приложения, как приходит настоящий клик. Прямой
        // `window.sendEvent` список обходит: при `.onMove` поле получало фокус,
        // и тест был зелёным на сломанном редакторе.
        NSApp.postEvent(mouse(.leftMouseDown, at: point, in: window), atStart: false)
        NSApp.postEvent(mouse(.leftMouseUp, at: point, in: window), atStart: false)
        settle()
    }

    private func type(_ text: String, in window: NSWindow) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text,
                charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0)!)
        }
        settle()
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// Разбор очереди событий, как в `NSApp.run`. `RunLoop.main.run` её не
    /// разбирает, и приложение теста не становилось активным: окно оставалось
    /// неключевым.
    private func settle() {
        let deadline = Date().addingTimeInterval(0.3)
        while let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
    }
}
