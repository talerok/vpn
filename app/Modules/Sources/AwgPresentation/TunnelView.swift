import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AwgDomain

/// Основная вкладка: профили (sidebar) + детали активного (detail).
/// Раньше это был ContentView, выделено в отдельный файл при добавлении TabView.
public struct TunnelView: View {
    @EnvironmentObject var tunnel: TunnelStore
    @EnvironmentObject var logs: LogViewModel
    @EnvironmentObject var profiles: ProfileStore
    @EnvironmentObject var telemetry: Telemetry
    @State private var importError: String?
    @State private var deleteError: String?
    @State private var importWarnings: [String] = []

    public var body: some View {
        NavigationSplitView {
            sidebar.frame(minWidth: 220)
        } detail: {
            detail
        }
        .alert("Import failed",
               isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } }),
               presenting: importError) { _ in
            Button("OK") { importError = nil }
        } message: { msg in Text(msg) }
        .alert("Delete failed",
               isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }),
               presenting: deleteError) { _ in
            Button("OK") { deleteError = nil }
        } message: { msg in Text(msg) }
        .alert("Imported with warnings",
               isPresented: Binding(get: { !importWarnings.isEmpty },
                                    set: { if !$0 { importWarnings = [] } })) {
            Button("OK") { importWarnings = [] }
        } message: {
            // Параметры, которых нет в схеме amnezia-box, парсер выбрасывает. Без этого
            // экрана профиль импортировался «успешно», а часть .conf молча терялась —
            // и потом было непонятно, почему туннель ведёт себя не так.
            Text(importWarnings.joined(separator: "\n\n"))
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { handleDrop(providers: $0) }
    }

    private var sidebar: some View {
        List(selection: Binding(
            get: { profiles.activeID },
            set: { id in
                guard let id, profiles.profiles.contains(where: { $0.id == id }) else { return }
                Task {
                    // Смена профиля при живом туннеле — это просто новое желаемое
                    // состояние. Движок сам увидит, что применённое поколение
                    // устарело, и перезапустит туннель; снимать его вручную,
                    // как раньше, не нужно и вредно — резолвер «моргал».
                    let wasRequested = tunnel.desired.isUp
                    profiles.activeID = id
                    if wasRequested { await tunnel.connect(profile: profiles.activeProfile) }
                }
            }
        )) {
            Section("Profiles") {
                if profiles.profiles.isEmpty {
                    Text("No profiles. Import a `.conf` file →")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(profiles.profiles) { p in
                        HStack {
                            Image(systemName: profiles.activeID == p.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(profiles.activeID == p.id ? .green : .secondary)
                            VStack(alignment: .leading) {
                                Text(p.name).font(.body)
                                if let firstAddr = p.config.interface.address.first {
                                    Text(firstAddr).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .tag(p.id)
                        .contextMenu {
                            Button(role: .destructive) {
                                Task {
                                    // Активный профиль удаляем только после остановки:
                                    // иначе туннель и DNS-override остаются, а вернуть
                                    // их в исходное некому — профиля уже нет.
                                    if profiles.activeID == p.id, tunnel.desired.isUp {
                                        await tunnel.disconnect()
                                    }
                                    do { try profiles.delete(p) }
                                    catch { deleteError = error.localizedDescription }
                                }
                            } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                }
            }

            // Профиль, который не прочитался, раньше просто исчезал из списка вместе
            // со ссылкой на свои секреты в Keychain — пользователь видел «профилей
            // нет» без единого объяснения.
            if !profiles.unreadable.isEmpty {
                Section("Unreadable") {
                    ForEach(profiles.unreadable, id: \.fileName) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Label(entry.fileName, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                            Text(entry.reason)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { importViaPanel() } label: { Label("Import", systemImage: "plus") }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let active = profiles.activeProfile {
            profileDetail(active)
        } else {
            VStack(spacing: 16) {
                // Туннель может работать и без выбранного профиля: движок пережил
                // перезапуск приложения и держит соединение, а профиль удалён или
                // приложение поставлено заново. Раньше состояние и кнопка жили
                // только внутри карточки профиля, и окно не показывало ни того, ни
                // другого — снять туннель можно было только из строки состояния.
                if tunnel.link == .connected, tunnel.desired.isUp || tunnel.phase.isUp {
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            statusBadge
                            Text(EngineText.label(tunnel.phase))
                        }
                        Text("A tunnel is running, but no profile is selected here.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Disconnect") { Task { await tunnel.disconnect() } }
                            .disabled(tunnel.isBusy)
                    }
                    .padding()
                    .background(Color(NSColor.controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Image(systemName: "tray").font(.system(size: 48)).foregroundStyle(.secondary)
                Text("Select a profile or import a `.conf` file.")
                    .font(.title3).foregroundStyle(.secondary)
                Button("Import .conf…") { importViaPanel() }

                if let failure = tunnel.lastFailure {
                    Text(EngineText.describe(failure))
                        .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func profileDetail(_ profile: Profile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(profile.name).font(.title)
                Spacer()
                statusBadge.padding(.trailing, 4)
                // Потеряв связь, мы не знаем состояния туннеля. Показывать
                // последний снимок как действительность — это «Connected (pid 812)»
                // рядом с «движок не установлен» на одном экране.
                Text(tunnel.link == .connected
                     ? EngineText.label(tunnel.phase)
                     : EngineText.label(tunnel.link))
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(connectLabel) {
                    Task {
                        if tunnel.desired.isUp { await tunnel.disconnect() }
                        else { await tunnel.connect(profile: profiles.activeProfile) }
                    }
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!canToggle)
                .controlSize(.large)

                if tunnel.link != .connected {
                    Text(EngineText.hint(tunnel.link))
                        .font(.caption).foregroundStyle(.red)
                }
            }
            .padding(.bottom, 4)

            if tunnel.isRunningSomeoneElse(than: profile.id) {
                foreignTunnelBanner
            } else if tunnel.isRunningUnclaimedTunnel {
                unclaimedTunnelBanner(profile)
            }

            if let failure = tunnel.lastFailure {
                Text(EngineText.describe(failure))
                    .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if tunnel.phase.isUp {
                telemetryStrip
            }

            GroupBox("Interface") {
                VStack(alignment: .leading, spacing: 4) {
                    field("Address", profile.config.interface.address.joined(separator: ", "))
                    field("Private key", profile.maskedPrivateKey ?? "stored in Keychain")
                    if !profile.config.interface.dns.isEmpty {
                        field("DNS", profile.config.interface.dns.joined(separator: ", "))
                    }
                    if let mtu = profile.config.interface.mtu { field("MTU", String(mtu)) }
                    if let jc = profile.config.interface.jc {
                        field("AWG", "Jc=\(jc), Jmin=\(profile.config.interface.jmin ?? 0), Jmax=\(profile.config.interface.jmax ?? 0)")
                    }
                }
            }

            ForEach(Array(profile.config.peers.enumerated()), id: \.offset) { _, peer in
                GroupBox("Peer") {
                    VStack(alignment: .leading, spacing: 4) {
                        field("Endpoint", "\(peer.endpointHost):\(peer.endpointPort)")
                        field("Public key", Profile.mask(peer.publicKey))
                        if peer.presharedKey != nil { field("Preshared key", "stored in Keychain") }
                        field("AllowedIPs", peer.allowedIPs.joined(separator: ", "))
                        if let ka = peer.persistentKeepalive { field("Keepalive", "\(ka)s") }
                    }
                }
            }

            Divider()
            HStack {
                Text("Logs").font(.headline)
                Spacer()
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(logs.lines.joined(separator: "\n"), forType: .string)
                } label: { Label("Copy", systemImage: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help("Copy all visible log lines")

                Button {
                    NSWorkspace.shared.open(logs.fileURL)
                } label: { Label("Open file", systemImage: "arrow.up.right.square") }
                .buttonStyle(.borderless)
                .help("Open ~/Library/Logs/AwgRoute/amnezia-box.log")

                Button {
                    logs.clear()
                } label: { Label("Clear", systemImage: "xmark.circle") }
                .buttonStyle(.borderless)
                .help("Clear visible log buffer")
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(logs.lines.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .id(idx)
                        }
                    }.padding(8)
                }
                .background(Color(NSColor.textBackgroundColor))
                .border(.separator)
                .onChangeCompat(of: logs.lines.count) { newValue in
                    if newValue > 0 { proxy.scrollTo(newValue - 1, anchor: .bottom) }
                }
            }
            .frame(minHeight: 160)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var telemetryStrip: some View {
        HStack(spacing: 24) {
            telemetryItem("External IP", telemetry.externalIP ?? "…")
            telemetryItem("Uptime",      Telemetry.formatUptime(telemetry.uptime))
            Spacer()
            Button {
                telemetry.refreshExternalIP()
            } label: { Image(systemName: "arrow.clockwise") }
            .buttonStyle(.borderless)
            .help("Refresh external IP")
        }
        .padding(8)
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func telemetryItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(.callout, design: .monospaced))
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: 90, alignment: .leading)
            Text(value).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
    }

    /// Кнопка отражает ЖЕЛАЕМОЕ состояние, а не фактическое.
    ///
    /// Пока движок переподключается после сбоя, туннель не поднят — но заказан, и
    /// осмысленное действие здесь «отключить», а не «подключить». Раньше кнопка
    /// смотрела на факт и в этот момент предлагала подключиться заново.
    /// Переходная фаза кнопку НЕ блокирует — так записано в контракте фазы:
    /// команды принимает сверяющий цикл, а не транспорт, фаза нужна для индикации.
    /// Блокировка здесь оборачивалась мёртвой кнопкой: при неподнимающемся профиле
    /// движок ходит «активация → отказ → активация», и отменить заказ удавалось,
    /// только попав в короткое окно отказа.
    private var canToggle: Bool {
        guard tunnel.isEngineAvailable, !tunnel.isBusy else { return false }
        return tunnel.desired.isUp || profiles.activeProfile != nil
    }

    /// Работает туннель ЧУЖОГО профиля.
    ///
    /// Без этого экран показывал карточку выбранного профиля вместе с зелёным
    /// «Connected»: достаточно было выбрать профиль, у которого не собирается
    /// спека, — заказ падал, движок держал прежний, а пользователь был уверен, что
    /// выходит через выбранный.
    private var foreignTunnelBanner: some View {
        let name = tunnel.desired.profileName ?? "another profile"
        return HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("The running tunnel belongs to “\(name)”, not to this profile.")
                .font(.caption)
            Spacer()
            if let running = tunnel.runningProfileID,
               profiles.profiles.contains(where: { $0.id == running }) {
                Button("Switch to it") { profiles.activeID = running }
                    .buttonStyle(.link)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    /// Движок держит туннель, но не знает, чей он.
    ///
    /// Приложение НЕ угадывает: попытка присвоить уже сделана командой `claim`,
    /// и раз мы здесь — она не совпала. Дальше решает человек, потому что
    /// молчаливый перезапуск отправил бы трафик в другую страну.
    private func unclaimedTunnelBanner(_ profile: Profile) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.secondary)
            Text("A tunnel is running, but it was not built from “\(profile.name)”.")
                .font(.caption)
            Spacer()
            Button("Reconnect using this profile") {
                Task { await tunnel.reapply(profile: profile) }
            }
            .buttonStyle(.link)
            .disabled(tunnel.isBusy)
            Button("Disconnect") { Task { await tunnel.disconnect() } }
                .buttonStyle(.link)
                .disabled(tunnel.isBusy)
        }
        .padding(8)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }

    private var connectLabel: String {
        tunnel.desired.isUp ? "Disconnect" : "Connect"
    }

    private var statusBadge: some View { Circle().fill(badgeColor).frame(width: 12, height: 12) }

    private var badgeColor: Color {
        guard tunnel.link == .connected else { return .secondary }
        switch tunnel.phase {
        case .down:                      return .gray
        case .activating, .deactivating: return .yellow
        case .up:                        return .green
        case .failed:                    return .red
        }
    }

    private func importViaPanel() {
        let panel = NSOpenPanel()
        // Любой файл — фильтрация по содержимому, а не по UTType: WireGuard .conf
        // не имеет canonical UTI, а `.text` его тоже не покрывает на macOS 13+.
        var types: [UTType] = [.data, .plainText]
        if let conf = UTType(filenameExtension: "conf") { types.append(conf) }
        panel.allowedContentTypes = types
        panel.allowsOtherFileTypes = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { doImport(url: url) }
    }
    private func doImport(url: URL) {
        do {
            let p = try profiles.importConf(at: url)
            if profiles.activeID == nil { profiles.activeID = p.id }
            importWarnings = profiles.lastImportWarnings.map(EngineText.describe)
        } catch {
            importError = "\(error)"
        }
    }
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for prov in providers {
            _ = prov.loadObject(ofClass: URL.self) { url, _ in
                guard let url = url else { return }
                Task { @MainActor in self.doImport(url: url) }
            }
            handled = true
        }
        return handled
    }
}

// MARK: - onChange backport
// macOS 13: onChange(of:perform:) — deprecated in macOS 14.
// macOS 14+: onChange(of:) { old, new in } — new two-parameter form.
private extension View {
    @ViewBuilder
    func onChangeCompat<V: Equatable>(of value: V, _ action: @escaping (V) -> Void) -> some View {
        if #available(macOS 14.0, *) {
            self.onChange(of: value) { _, new in action(new) }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}
