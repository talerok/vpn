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

        let plist: String
        do {
            plist = try Self.renderPlist(from: templateURL)
        } catch {
            throw .privilegedCommandFailed(detail: "cannot prepare the launchd job: \(error)")
        }

        try await runPrivileged(Self.installScript(engine: engineSource,
                                                   backend: backendSource,
                                                   plist: plist))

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
    ///
    /// Порядок здесь — не стиль, а единственная защита от полуустановленной
    /// системы. Раньше скрипт с `set -eu` начинался с `bootout`, и любой отказ
    /// дальше (нет места под 46 МБ backend'а, launchd отверг задание) оставлял
    /// машину без движка — но с подменёнными ключами scutil, то есть без
    /// резолвинга вообще, до следующего удачного старта.
    ///
    /// Теперь всё новое готовится в стороне, и работающее трогается только после
    /// того, как готово всё. Подмена — переименованием: оно атомарно и не даёт
    /// ETXTBSY на работающем исполняемом файле. Прежнее задание сохраняется, и при
    /// отказе `bootstrap` возвращается назад.
    static func installScript(engine: URL, backend: URL, plist: String) -> String {
        typealias Names = EngineProtocol.Names
        typealias Legacy = EngineProtocol.Names.Legacy
        let stage = Names.installDir + "/.awgroute-staging"
        return """
        set -eu

        # ── 1. Готовим новое, не трогая работающее ──────────────────────────────
        mkdir -p \(quote(Names.installDir))
        rm -rf \(quote(stage))
        mkdir -p \(quote(stage))
        trap 'rm -rf \(quote(stage))' EXIT

        cp \(quote(engine.path)) \(quote(stage))/engine
        # Backend переезжает в root-only каталог рядом с движком: путь бандла
        # доступен на запись администратору, а в ~/Applications — и пользователю.
        cp \(quote(backend.path)) \(quote(stage))/backend
        # Задание вкладывается прямо сюда. Через файл во временном каталоге оно
        # ехало с окном, в котором его подменяет любой процесс владельца, — то есть
        # произвольный root-job. Разделитель закавычен: подстановок не происходит.
        cat > \(quote(stage))/plist <<'AWGROUTE_LAUNCHD_JOB'
        \(plist)
        AWGROUTE_LAUNCHD_JOB

        chown root:wheel \(quote(stage))/engine \(quote(stage))/backend \(quote(stage))/plist
        chmod 755 \(quote(stage))/engine \(quote(stage))/backend
        chmod 644 \(quote(stage))/plist

        # ── 2. Только теперь останавливаем работающее ───────────────────────────
        if [ -f \(quote(Names.launchDaemonPlist)) ]; then
          cp -p \(quote(Names.launchDaemonPlist)) \(quote(stage))/plist.previous
        fi

        # Наследие v1: демон назывался helper и жил под другим ярлыком. Не снести —
        # в системе окажутся два демона, каждый со своим сокетом, и оба будут
        # управлять backend'ом.
        launchctl bootout system/\(Legacy.helperLabel) 2>/dev/null || true
        rm -f \(quote(Legacy.helperPlist)) \(quote(Legacy.helperBinary)) \(quote(Legacy.helperSocket))
        rm -rf \(quote(Legacy.helperStateDir))

        launchctl bootout system/\(Names.daemonLabel) 2>/dev/null || true
        rm -f \(quote(Names.socket))
        # Наследие прошлых версий: launchd создавал дубль лога с правами 0644,
        # читаемый любым пользователем машины. Из plist поле убрано, но уже
        # созданный файл остаётся — проверено на живой установке.
        rm -f /var/log/awgroute-engine.stderr

        # Backend прошлой сборки останавливаем сами и ДОЖИДАЕМСЯ смерти.
        #
        # Движок, который им управлял, только что выгружен, а новый его не
        # подхватит: путь к бинарю изменился, и проверка «это точно наш процесс»
        # его отвергнет. Без ожидания и с безусловным удалением pid-файла в системе
        # оставался туннель, которым не управляет никто: ни остановить, ни снять
        # подменённый им DNS. Имя процесса сверяем — pid мог быть переиспользован.
        legacy_pid=$(cat \(quote(EngineProtocol.Paths.pidFile)) 2>/dev/null || true)
        if [ -n "$legacy_pid" ] && ps -p "$legacy_pid" -o comm= 2>/dev/null | grep -q 'amnezia-box'; then
          kill "$legacy_pid" 2>/dev/null || true
          for _ in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$legacy_pid" 2>/dev/null || break
            sleep 0.5
          done
          if kill -0 "$legacy_pid" 2>/dev/null; then
            kill -9 "$legacy_pid" 2>/dev/null || true
            sleep 0.5
          fi
        fi
        # Файл убираем, только когда процесса действительно нет: иначе ссылка на
        # живой backend теряется навсегда.
        if [ -z "$legacy_pid" ] || ! kill -0 "$legacy_pid" 2>/dev/null; then
          rm -f \(quote(EngineProtocol.Paths.pidFile))
        fi

        # ── 3. Подмена и запуск ─────────────────────────────────────────────────
        # Переименование, а не «удалить и скопировать»: атомарно, и работающий
        # процесс продолжает жить на прежнем inode вместо ETXTBSY.
        mv -f \(quote(stage))/engine \(quote(Names.installedEngine))
        mv -f \(quote(stage))/backend \(quote(Names.installedBackend))
        mv -f \(quote(stage))/plist \(quote(Names.launchDaemonPlist))

        if ! launchctl bootstrap system \(quote(Names.launchDaemonPlist)); then
          # Откат: возвращаем прежнее задание, чтобы машина не осталась без движка
          # и с подменённым DNS.
          if [ -f \(quote(stage))/plist.previous ]; then
            mv -f \(quote(stage))/plist.previous \(quote(Names.launchDaemonPlist))
            launchctl bootstrap system \(quote(Names.launchDaemonPlist)) || true
          fi
          exit 1
        fi
        """
    }

    /// Удаление снимает и демон, и всё его состояние.
    ///
    /// Прошлая версия оставляла каталог состояния, pid-файл, лог и резервную копию
    /// DNS — то есть «удалила», но следы работы root-процесса на диске сохранила.
    static var uninstallScript: String {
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
    /// Возвращает ТЕКСТ задания, а не файл.
    ///
    /// Раньше отрендеренный plist писался в `$TMPDIR`, откуда root его копировал.
    /// Между записью и копированием файл подменяется любым процессом владельца —
    /// то есть произвольное задание launchd от root. Текст, вложенный в скрипт
    /// закавыченным heredoc'ом, такого промежутка не имеет вовсе.
    static func renderPlist(from template: URL) throws -> String {
        try String(contentsOf: template, encoding: .utf8)
            .replacingOccurrences(of: "{{OWNER_UID}}", with: "\(getuid())")
            .replacingOccurrences(of: "{{OWNER_USER}}", with: NSUserName())
            .replacingOccurrences(of: "{{DAEMON_LABEL}}", with: EngineProtocol.Names.daemonLabel)
            .replacingOccurrences(of: "{{ENGINE_PATH}}", with: EngineProtocol.Names.installedEngine)
            .replacingOccurrences(of: "{{SOCKET_PATH}}", with: EngineProtocol.Names.socket)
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
