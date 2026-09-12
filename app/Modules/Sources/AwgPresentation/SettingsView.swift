import SwiftUI
import AwgDomain

public struct SettingsView: View {

    @EnvironmentObject var engine: EngineStore

    public init() {}

    public var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(indicatorColor)
                            .frame(width: 8, height: 8)
                        Text(EngineText.label(engine.health))
                    }
                }

                if let detail = EngineText.detail(engine.health) {
                    LabeledContent("Details") {
                        Text(detail)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }

                HStack {
                    if engine.isInstalled {
                        Button("Restart engine") { Task { await engine.restart() } }
                            .disabled(engine.isBusy)
                            .help("Restart the daemon through launchd. The tunnel survives: "
                                  + "the engine picks it back up.")

                        Button("Remove engine", role: .destructive) {
                            Task { await engine.uninstall() }
                        }
                        .disabled(engine.isBusy)
                    } else {
                        Button("Install engine…") { Task { await engine.install() } }
                            .disabled(engine.isBusy)
                    }

                    if engine.isBusy {
                        ProgressView().controlSize(.small).padding(.leading, 4)
                    }
                }

                if let error = engine.lastError {
                    Text(EngineText.describe(error))
                        .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            } header: {
                Text("Engine")
            } footer: {
                Text("""
                The engine is a privileged daemon that owns the backend process, the \
                system DNS override and the desired state of the tunnel. It runs \
                independently of this app, reconnects after sleep and network changes, \
                and picks the tunnel back up after its own restart.

                Installing asks for an administrator password once. Removing it takes \
                the daemon away completely: the tunnel stops and does not come back on \
                its own.
                """)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 280)
        .task { await engine.refresh() }
    }

    private var indicatorColor: Color {
        switch engine.health {
        case .running:      .green
        case .outdated:     .orange
        case .notInstalled: .secondary
        default:            .red
        }
    }
}
