import SwiftUI
import UniformTypeIdentifiers
import AwgDomain

/// Редактор правил маршрутизации.
///
/// Списком, а не текстовым полем: правила — значение, и набрать в них опечатку в
/// имени поля больше нельзя. Порядок правил значим, поэтому у каждой строки есть
/// ручка, и порядок меняется перетаскиванием за неё.
public struct RulesEditorView: View {

    @EnvironmentObject var rules: RulesStore
    @EnvironmentObject var tunnel: TunnelStore
    @EnvironmentObject var profiles: ProfileStore
    @State private var applyError: String?

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            toolbar

            if let reason = rules.unreadable { unreadableBanner(reason) }

            List {
                Section("Rules") {
                    ForEach(Array(rules.rules.rules.enumerated()), id: \.element.id) { index, _ in
                        RuleRow(rule: $rules.rules.rules[index],
                                tags: rules.availableTags,
                                onKind: { rules.setKind($0, ofRuleAt: index) },
                                onDelete: { rules.remove(ruleAt: index) })
                    }
                    // Не `.onMove`: он делает перетаскиваемой всю строку, и список
                    // забирает себе нажатие внутри неё: клик по полю правила
                    // отдавал фокус списку, и набранное в поле не попадало
                    // (macOS 26.4, тест RulesEditorClickTests).
                    // Источник перетаскивания — только ручка, список — приёмник.
                    .onInsert(of: [.text]) { offset, providers in
                        let store = rules
                        _ = providers.first?.loadObject(ofClass: NSString.self) { object, _ in
                            guard let id = (object as? String).flatMap(UUID.init(uuidString:)) else { return }
                            Task { @MainActor in store.moveRule(id: id, toOffset: offset) }
                        }
                    }
                    Menu {
                        ForEach(RuleKind.allCases) { kind in
                            Button(kind.title) { rules.addRule(kind) }
                        }
                    } label: {
                        Label("Add rule", systemImage: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                Section("Everything else") {
                    Picker("All other traffic", selection: $rules.rules.fallback) {
                        ForEach(RoutingRules.Decision.allCases, id: \.self) {
                            Text(Self.title(of: $0)).tag($0)
                        }
                    }
                }

                Section("Rule sets") {
                    ForEach(Array(rules.rules.ruleSets.enumerated()), id: \.element.id) { index, _ in
                        RuleSetRow(set: $rules.rules.ruleSets[index]) {
                            rules.remove(ruleSetAt: index)
                        }
                    }
                    Button("Add rule set", systemImage: "plus") { rules.addRuleSet() }
                        .buttonStyle(.borderless)
                }
            }
        }
        .padding()
        .alert("Apply failed",
               isPresented: Binding(get: { applyError != nil }, set: { if !$0 { applyError = nil } }),
               presenting: applyError) { _ in
            Button("OK") { applyError = nil }
        } message: { message in Text(message) }
    }

    private var toolbar: some View {
        HStack {
            Menu {
                ForEach(rules.presets) { preset in
                    Button(preset.name) { rules.load(preset: preset) }
                }
            } label: {
                Label("Insert template", systemImage: "doc.text")
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: 200)

            Button("Revert") { rules.revert() }

            Spacer()
            statusLabel
            Button("Apply") { Task { await apply() } }
                .keyboardShortcut("s", modifiers: [.command])
                .controlSize(.large)
                .disabled(!rules.validation.isValid)
        }
    }

    private func unreadableBanner(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("rules.json could not be read", systemImage: "exclamationmark.triangle")
                .font(.caption.bold())
            Text(reason).font(.caption)
            Text("The file is left as it is. Apply replaces it with the rules shown here; "
                 + "Revert reads it again after you fix it.").font(.caption2)
        }
        .padding(8)
        .background(Color.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch rules.validation {
        case .ok:
            Label("Valid", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.caption)
        case .rejected(let reason):
            Label(EngineText.describe(reason), systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red).font(.caption).lineLimit(1)
                .help(EngineText.describe(reason))
        }
    }

    static func title(of decision: RoutingRules.Decision) -> String {
        switch decision {
        case .vpn:    "through the VPN"
        case .direct: "direct"
        case .reject: "block"
        }
    }

    private func apply() async {
        do {
            try rules.save()
        } catch {
            applyError = EngineText.describe(error)
            return
        }
        // Переприменяем, только если туннель заказан: движок сам увидит, что
        // поколение изменилось, и перезапустит его без «моргания» резолвера.
        guard tunnel.desired.isUp, let profile = profiles.activeProfile else { return }
        await tunnel.reapply(profile: profile)
        if let failure = tunnel.lastFailure { applyError = EngineText.describe(failure) }
    }
}

// MARK: - Строка правила

private struct RuleRow: View {

    @Binding var rule: RoutingRules.Rule
    let tags: [String]
    let onKind: (RuleKind) -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center) {
            // Ручка — чтобы было видно, что порядок меняется перетаскиванием:
            // срабатывает первое совпавшее правило. Тащится только она; в
            // данных — идентификатор правила, приём в `.onInsert` списка.
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .help("Drag to reorder — rules are checked top to bottom")
                .onDrag { NSItemProvider(object: rule.id.uuidString as NSString) }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(rule.matchers.enumerated()), id: \.offset) { index, _ in
                    MatcherRow(matcher: $rule.matchers[index], tags: tags, onKind: onKind)
                }
            }
            Spacer()
            Picker("", selection: $rule.decision) {
                ForEach(RoutingRules.Decision.allCases, id: \.self) {
                    Text(RulesEditorView.title(of: $0)).tag($0)
                }
            }
            .labelsHidden()
            .frame(width: 140)
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
    }
}

private struct MatcherRow: View {

    @Binding var matcher: RoutingRules.Matcher
    let tags: [String]
    let onKind: (RuleKind) -> Void

    var body: some View {
        HStack {
            // Вид меняется здесь же. Раньше это была неизменяемая подпись, и
            // ошибившись с видом, правило приходилось удалять и заводить заново.
            Menu(RuleKind(matcher).title) {
                ForEach(RuleKind.allCases) { kind in
                    Button(kind.title) { onKind(kind) }
                }
            }
            .menuStyle(.borderlessButton)
            .frame(width: 150, alignment: .leading)

            switch matcher {
            case .privateAddress:
                Text("10.0.0.0/8, 192.168.0.0/16, fc00::/7 and the like")
                    .font(.caption).foregroundStyle(.secondary)
            case .ruleSet(let selected):
                // Только уже объявленные наборы: ссылка в никуда — самая частая
                // ошибка старого текстового формата, и backend узнавал о ней
                // отказом при старте туннеля.
                Menu(selected.isEmpty ? "choose rule sets" : selected.joined(separator: ", ")) {
                    if tags.isEmpty {
                        Text("Add a rule set below first")
                    }
                    ForEach(tags, id: \.self) { tag in
                        Toggle(tag, isOn: Binding(
                            get: { selected.contains(tag) },
                            set: { on in
                                var next = selected
                                if on { next.append(tag) } else { next.removeAll { $0 == tag } }
                                matcher = .ruleSet(next)
                            }))
                    }
                }
            default:
                TextField(placeholder, text: Binding(
                    get: { matcher.values.joined(separator: ", ") },
                    set: { matcher = Self.rebuild(matcher, from: $0) }))
                .textFieldStyle(.roundedBorder)
            }
        }
    }

    private var placeholder: String {
        switch matcher {
        case .port: "443, 8443"
        case .ipCIDR: "150.171.109.0/24, 2001:db8::/32"
        case .domainKeyword: "google, youtube"
        default: "example.com, .ru"
        }
    }

    private static func rebuild(_ matcher: RoutingRules.Matcher, from text: String) -> RoutingRules.Matcher {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        switch matcher {
        case .ipCIDR:        return .ipCIDR(parts)
        case .domainSuffix:  return .domainSuffix(parts)
        case .domainKeyword: return .domainKeyword(parts)
        case .domainExact:   return .domainExact(parts)
        case .ruleSet:       return .ruleSet(parts)
        case .port:          return .port(parts.compactMap(Int.init))
        case .privateAddress: return .privateAddress
        }
    }
}

private struct RuleSetRow: View {

    @Binding var set: RoutingRules.RuleSet
    let onDelete: () -> Void

    var body: some View {
        HStack {
            TextField("tag", text: $set.tag).frame(width: 140)
            TextField("https://…", text: $set.url)
            Stepper("\(set.updateIntervalDays) d", value: $set.updateIntervalDays, in: 0...90)
                .frame(width: 110)
            Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
        .textFieldStyle(.roundedBorder)
    }
}
