import SwiftUI
import AwgDomain

/// Редактор правил маршрутизации.
///
/// Списком, а не текстовым полем: правила — значение, и набрать в них опечатку в
/// имени поля больше нельзя. Порядок правил значим, поэтому он виден и меняется
/// перетаскиванием, как в списке, а не редактированием индексов.
public struct RulesEditorView: View {

    @EnvironmentObject var rules: RulesStore
    @EnvironmentObject var tunnel: TunnelStore
    @EnvironmentObject var profiles: ProfileStore
    @State private var applyError: String?

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            toolbar

            if !rules.migrationNotes.isEmpty { migrationBanner }

            List {
                Section("Rules") {
                    ForEach(Array(rules.rules.rules.enumerated()), id: \.element.id) { index, _ in
                        RuleRow(rule: $rules.rules.rules[index], tags: rules.availableTags) {
                            rules.remove(ruleAt: index)
                        }
                    }
                    .onMove { source, destination in
                        guard let from = source.first else { return }
                        rules.move(rule: from, to: destination)
                    }
                    Button("Add rule", systemImage: "plus") { rules.addRule() }
                        .buttonStyle(.borderless)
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

    private var migrationBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Rules were converted to the new format", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption.bold())
            ForEach(rules.migrationNotes, id: \.self) { note in
                Text("• \(note)").font(.caption)
            }
            Text("The previous file was kept next to it with a .legacy extension.").font(.caption2)
            Button("Got it") { rules.migrationNotes = [] }.buttonStyle(.borderless)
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
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(rule.matchers.enumerated()), id: \.offset) { index, _ in
                    MatcherRow(matcher: $rule.matchers[index], tags: tags)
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

    var body: some View {
        HStack {
            Text(kindTitle).font(.caption).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
            switch matcher {
            case .privateAddress:
                Text("private network addresses").font(.caption)
            case .ruleSet(let selected):
                // Только уже объявленные наборы: ссылка в никуда — самая частая
                // ошибка старого текстового формата, и backend узнавал о ней
                // отказом при старте туннеля.
                Menu(selected.isEmpty ? "choose rule sets" : selected.joined(separator: ", ")) {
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
                TextField("comma separated", text: Binding(
                    get: { matcher.values.joined(separator: ", ") },
                    set: { matcher = Self.rebuild(matcher, from: $0) }))
                .textFieldStyle(.roundedBorder)
            }
        }
    }

    private var kindTitle: String {
        switch matcher {
        case .privateAddress: "private addresses"
        case .domainSuffix:   "domain ends with"
        case .domainKeyword:  "domain contains"
        case .domainExact:    "domain is"
        case .ruleSet:        "rule set"
        case .port:           "port"
        }
    }

    private static func rebuild(_ matcher: RoutingRules.Matcher, from text: String) -> RoutingRules.Matcher {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        switch matcher {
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
