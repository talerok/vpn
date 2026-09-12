import Foundation
import AppKit
import CryptoKit
import AwgDomain
import AwgProtocol

/// Установка и удаление привилегированного движка.
///
/// Один системный запрос пароля на операцию, дальше приложение работает молча.
/// Всё, что раньше было раскидано по литералам в bash-скрипте, берётся из
/// `EngineProtocol.Names`: рассинхрон путей между приложением и демоном давал
/// молчаливый отказ, ради этого словарь и заведён — а прошлый установщик его
/// как раз и не использовал.
public struct SystemEngineInstaller: EngineLifecycle {

    private let preferences: Preferences

    public init(preferences: Preferences) {
        self.preferences = preferences
    }

    public var isInstalled: Bool {
        FileManager.default.fileExists(atPath: EngineProtocol.Names.socket)
    }

    /// Установленное отличается от того, что лежит в бандле.
    ///
    /// Демон не обновляется вместе с приложением: без подписи Developer ID
    /// `SMAppService` недоступен, а launchd-задание живёт своей жизнью. Значит,
    /// расхождение надо замечать самим — иначе после обновления .app остаётся
    /// старый демон, который не понимает новых команд, и приложение ведёт себя так,
    /// будто исправления не было.
    public func needsUpgrade() async -> Bool {
        guard isInstalled else { return false }
        return await Task.detached(priority: .utility) {
            for (bundled, installed) in Self.binaryPairs {
                guard let source = bundled() else { continue }
                let target = URL(fileURLWithPath: installed)
                switch Self.compare(source, target) {
                case .same:      continue
                case .different: return true
                case .unknown:   continue   // прочитать не вышло — не дёргаем пользователя
                }
            }
            return false
        }.value
    }

    private enum Comparison { case same, different, unknown }

    /// Сначала размер, и только при совпадении — содержимое.
    ///
    /// Бинарь backend'а весит десятки мегабайт, а сравнение вызывается при каждом
    /// открытии настроек. Размер отличается почти всегда, когда отличается сборка,
    /// поэтому чтение целиком — редкий случай, а не обычный.
    private static func compare(_ left: URL, _ right: URL) -> Comparison {
        guard let leftSize = size(of: left) else { return .unknown }
        guard let rightSize = size(of: right) else { return .different }
        guard leftSize == rightSize else { return .different }
        guard let leftDigest = digest(of: left), let rightDigest = digest(of: right) else {
            return .unknown
        }
        return leftDigest == rightDigest ? .same : .different
    }

    private static func size(of url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    // MARK: - Установка

    public func install() async throws(EngineInstallError) {
        guard let engineSource = Self.bundledEngine else {
            throw .missingBundledResource(name: "Contents/Library/LaunchServices/"
                                          + EngineProtocol.Names.engineBinary)
        }
        guard let backendSource = Self.bundledBackend else {
            throw .missingBundledResource(name: "Contents/Resources/"
                                          + EngineProtocol.Names.backendBinary)
        }
        guard let templateURL = Self.bundledPlistTemplate else {
            throw .missingBundledResource(name: "dev.awgroute.engine.plist.template")
        }

        let plistURL: URL
        do {
            plistURL = try Self.renderPlist(from: templateURL)
        } catch {
            throw .privilegedCommandFailed(detail: "cannot prepare the launchd job: \(error)")
        }
        defer { try? FileManager.default.removeItem(at: plistURL) }

        try await runPrivileged(Self.installScript(engine: engineSource,
                                                   backend: backendSource,
                                                   plist: plistURL))

        // launchd создаёт сокет ещё до запуска демона (активация по сокету), но
        // небольшой запас на задержку не помешает.
        guard await Self.waitForSocket() else { throw .engineDidNotStart }
        preferences.setEngineInstallDeclined(false)
    }

    public func uninstall() async throws(EngineInstallError) {
        try await runPrivileged(Self.uninstallScript)
    }

    /// `launchctl kickstart -k`, а не bootout: выгруженный демон не вернётся сам —
    /// `KeepAlive` поднимает его только после падения, а чистый выход перезапуском
    /// не считается.
    ///
    /// Поведение самого `kickstart` на живой системе не проверялось: сделать это
    /// можно только установив демон (фаза 6).
    public func restart() async throws(EngineInstallError) {
        try await runPrivileged("""
        set -eu
        launchctl kickstart -k system/\(EngineProtocol.Names.daemonLabel)
        """)
    }

    // MARK: - Скрипты

    /// Один блок на всю операцию: цель — атомарная установка за один пароль.
    private static func installScript(engine: URL, backend: URL, plist: URL) -> String {
        typealias Names = EngineProtocol.Names
        typealias Legacy = EngineProtocol.Names.Legacy
        return """
        set -eu

        # Наследие v1: демон назывался helper и жил под другим ярлыком. Если его не
        # снести, в системе окажутся два демона, каждый со своим сокетом, и оба будут
        # пытаться управлять backend'ом.
        launchctl bootout system/\(Legacy.helperLabel) 2>/dev/null || true
        rm -f \(quote(Legacy.helperPlist)) \(quote(Legacy.helperBinary)) \(quote(Legacy.helperSocket))
        rm -rf \(quote(Legacy.helperStateDir))

        launchctl bootout system/\(Names.daemonLabel) 2>/dev/null || true
        rm -f \(quote(Names.socket))
        # Наследие прошлых версий: launchd создавал дубль лога с правами 0644,
        # читаемый любым пользователем машины. Из plist поле убрано, но уже
        # созданный файл остаётся — проверено на живой установке.
        rm -f /var/log/awgroute-engine.stderr

        # Backend прошлой сборки останавливаем сами.
        #
        # Движок, который им управлял, только что выгружен, а новый его не подхватит:
        # путь к бинарю изменился, и проверка «это точно наш процесс» его отвергнет.
        # Иначе после обновления в системе остаётся туннель, которым не управляет
        # никто, — и подменённый им системный DNS снимать тоже некому.
        # Имя процесса сверяем: pid мог быть переиспользован системой.
        legacy_pid=$(cat \(quote(EngineProtocol.Paths.pidFile)) 2>/dev/null || true)
        if [ -n "$legacy_pid" ] && ps -p "$legacy_pid" -o comm= 2>/dev/null | grep -q 'amnezia-box'; then
          kill "$legacy_pid" 2>/dev/null || true
        fi
        rm -f \(quote(EngineProtocol.Paths.pidFile))

        mkdir -p \(quote(Names.installDir))
        # Сначала unlink, потом копирование. Перезапись работающего исполняемого файла
        # даёт ETXTBSY, и обновление падало бы ровно тогда, когда туннель поднят.
        # Работающий процесс при этом продолжает жить на прежнем inode.
        rm -f \(quote(Names.installedEngine)) \(quote(Names.installedBackend))
        cp \(quote(engine.path)) \(quote(Names.installedEngine))
        # Backend переезжает в root-only каталог рядом с движком.
        #
        # Раньше движок запускал его прямо из бандла приложения. Этот путь доступен
        # на запись администратору, а если приложение лежит в ~/Applications — и
        # обычному пользователю: подменив файл, можно было заставить root выполнить
        # что угодно. Заодно расходились версии — приложение проверяло конфиг своей
        # копией, движок запускал другую.
        cp \(quote(backend.path)) \(quote(Names.installedBackend))
        chown root:wheel \(quote(Names.installedEngine)) \(quote(Names.installedBackend))
        chmod 755 \(quote(Names.installedEngine)) \(quote(Names.installedBackend))

        cp \(quote(plist.path)) \(quote(Names.launchDaemonPlist))
        chown root:wheel \(quote(Names.launchDaemonPlist))
        chmod 644 \(quote(Names.launchDaemonPlist))
        launchctl bootstrap system \(quote(Names.launchDaemonPlist))
        """
    }

    /// Удаление снимает и демон, и всё его состояние.
    ///
    /// Прошлая версия оставляла каталог состояния, pid-файл, лог и резервную копию
    /// DNS — то есть «удалила», но следы работы root-процесса на диске сохранила.
    private static var uninstallScript: String {
        typealias Names = EngineProtocol.Names
        typealias Paths = EngineProtocol.Paths
        return """
        set -eu
        launchctl bootout system/\(Names.daemonLabel) 2>/dev/null || true
        rm -f \(quote(Names.launchDaemonPlist)) \(quote(Names.installedEngine)) \
              \(quote(Names.installedBackend)) \(quote(Names.socket)) \(quote(Paths.pidFile))
        rm -rf \(quote(Paths.stateDir))
        rm -f \(quote(Paths.log)) \(quote(Paths.log)).1
        # Наследие: дубль лога, который launchd создавал с правами 0644.
        rm -f /var/log/awgroute-engine.stderr
        """
    }

    private func runPrivileged(_ script: String) async throws(EngineInstallError) {
        do {
            try await AdminShell.run(script)
        } catch AdminShell.Failure.cancelled {
            throw .cancelledByUser
        } catch AdminShell.Failure.scriptFailed(let message) {
            throw .privilegedCommandFailed(detail: message)
        } catch {
            throw .privilegedCommandFailed(detail: "\(error)")
        }
    }

    /// Кавычки POSIX shell. Безопасно для путей с пробелами; единственное, чего
    /// нельзя внутри, — литеральная одинарная кавычка, её экранируем.
    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Ресурсы бандла

    static var bundledEngine: URL? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchServices/\(EngineProtocol.Names.engineBinary)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static var bundledBackend: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let url = resources.appendingPathComponent(EngineProtocol.Names.backendBinary)
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static var bundledPlistTemplate: URL? {
        Bundle.main.url(forResource: "dev.awgroute.engine.plist", withExtension: "template")
    }

    private static var binaryPairs: [(() -> URL?, String)] {
        [(  { bundledEngine  }, EngineProtocol.Names.installedEngine),
         (  { bundledBackend }, EngineProtocol.Names.installedBackend)]
    }

    /// Владелец подставляется в задание launchd при установке: демон один на машину,
    /// а сеанс — пользовательский, и движок обязан знать, чьи команды принимать.
    private static func renderPlist(from template: URL) throws -> URL {
        let text = try String(contentsOf: template, encoding: .utf8)
            .replacingOccurrences(of: "{{OWNER_UID}}", with: "\(getuid())")
            .replacingOccurrences(of: "{{OWNER_USER}}", with: NSUserName())
            .replacingOccurrences(of: "{{DAEMON_LABEL}}", with: EngineProtocol.Names.daemonLabel)
            .replacingOccurrences(of: "{{ENGINE_PATH}}", with: EngineProtocol.Names.installedEngine)
            .replacingOccurrences(of: "{{SOCKET_PATH}}", with: EngineProtocol.Names.socket)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(EngineProtocol.Names.daemonLabel).\(UUID().uuidString).plist")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Считаем потоком: держать в памяти два образа по несколько десятков мегабайт
    /// незачем.
    private static func digest(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func waitForSocket() async -> Bool {
        for _ in 0..<50 {
            if FileManager.default.fileExists(atPath: EngineProtocol.Names.socket) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}
