import Foundation
import Darwin
import AwgDomain

/// Жизненный цикл процесса amnezia-box.
///
/// Актор: состояние (pid, статус выхода) меняется из цикла сверки, из сторожа и из
/// обработчиков соединений одновременно. Раньше это была очередь с `queue.sync`,
/// и остановка, занимающая до пяти секунд, держала её целиком — запрос состояния в
/// это время упирался в собственный таймаут.
actor BackendProcess: BackendRunning {

    private let binary: String
    private let pidFile: String
    private let logPath: String
    private let ownerUID: uid_t
    private let terminationGrace: Duration
    private let runner: CommandRunning
    private let log: Logging

    private var currentPID: Int32?
    private var lastExitStatus: Int32?

    init(binary: String,
         pidFile: String,
         logPath: String,
         ownerUID: uid_t,
         terminationGrace: Duration,
         runner: CommandRunning,
         log: Logging) {
        self.binary = binary
        self.pidFile = pidFile
        self.logPath = logPath
        self.ownerUID = ownerUID
        self.terminationGrace = terminationGrace
        self.runner = runner
        self.log = log
    }

    // MARK: - Состояние

    func adoptExisting() async {
        guard let pid = readPidFile() else { return }
        guard isAlive(pid), nameMatches(pid) else {
            try? FileManager.default.removeItem(atPath: pidFile)
            log.info("stale PID file ignored: \(pid)")
            return
        }
        currentPID = pid
        log.info("adopted existing backend pid=\(pid)")
    }

    func poll() async -> BackendState {
        guard let pid = currentPID else {
            if let status = lastExitStatus { return .exited(status: status) }
            return .notStarted
        }
        if isAlive(pid), nameMatches(pid) { return .running(pid: pid) }
        currentPID = nil
        try? FileManager.default.removeItem(atPath: pidFile)
        return .exited(status: lastExitStatus)
    }

    // MARK: - Проверка и версия

    func check(configPath: String) async -> String? {
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            return "backend binary is missing at \(binary)"
        }
        let outcome = await runner.run(binary,
                                       arguments: ["check", "-c", configPath],
                                       input: nil,
                                       timeout: .seconds(20))
        if outcome.timedOut { return "backend did not finish validating the configuration" }
        guard outcome.status != 0 else { return nil }
        return Self.explain(outcome.output)
    }

    func version() async -> String? {
        guard FileManager.default.isExecutableFile(atPath: binary) else { return nil }
        let outcome = await runner.run(binary, arguments: ["version"], input: nil, timeout: .seconds(5))
        guard outcome.status == 0 else { return nil }
        return outcome.output
            .split(separator: "\n").first
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Из вывода нужна одна строка — та, что объясняет отказ.
    static func explain(_ output: String) -> String {
        let cleaned = output.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "",
                                                  options: .regularExpression)
        let lines = cleaned.split(separator: "\n")
        let line = (lines.first { $0.contains("FATAL") } ?? lines.last)
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? "configuration rejected"
        return line.count > 300 ? String(line.prefix(300)) + "…" : line
    }

    /// Последняя строка FATAL из лога backend'а.
    ///
    /// Открывается ровно с теми же предосторожностями, что и запись, и по той же
    /// причине: путь лежит в домашнем каталоге пользователя. `FileHandle` по пути
    /// шёл бы по симлинку и блокировался на именованном канале — а блокировка
    /// здесь синхронная и внутри актора, то есть демон навсегда теряет управление
    /// туннелем: ни остановить, ни спросить состояние.
    func lastFatalLine() async -> String? {
        let directory = (logPath as NSString).deletingLastPathComponent
        let name = (logPath as NSString).lastPathComponent
        guard let directoryFD = Self.openOwnerDirectory(directory, ownerUID: ownerUID, log: log) else {
            return nil
        }
        defer { close(directoryFD) }

        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              info.st_uid == ownerUID else {
            log.warn("refusing to read the backend log: not a plain file owned by the owner")
            return nil
        }

        let size = UInt64(info.st_size)
        let window = min(size, 64 * 1024)
        guard window > 0 else { return nil }
        lseek(fd, off_t(size - window), SEEK_SET)
        var buffer = [UInt8](repeating: 0, count: Int(window))
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count > 0 else { return nil }
        let text = String(decoding: buffer[0..<count], as: UTF8.self)
        for line in text.split(separator: "\n").reversed() where line.contains("FATAL") {
            return Self.explain(String(line))
        }
        return nil
    }

    // MARK: - Запуск и остановка

    func start(configPath: String) async throws(EngineFault) -> Int32 {
        if let pid = currentPID, isAlive(pid) {
            // Имя проверяем и здесь: после перезапуска движка ребёнка мог пожать
            // launchd, pid освободиться и достаться постороннему процессу. Иначе
            // следующий `stop` послал бы SIGKILL чужому процессу от root.
            if nameMatches(pid) {
                throw .engineInternal(detail: "backend already running as pid \(pid)")
            }
            log.warn("pid \(pid) is no longer amnezia-box — dropping stale reference")
            currentPID = nil
        }
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            throw .backendMissing(path: binary)
        }
        guard FileManager.default.fileExists(atPath: configPath) else {
            throw .engineInternal(detail: "config disappeared before start: \(configPath)")
        }

        rotateLogIfNeeded()
        let logFD = openLogFile()
        defer { if let logFD { close(logFD) } }

        let pid: Int32
        do {
            pid = try spawnDetached(arguments: [binary, "run", "-c", configPath], logFD: logFD)
        } catch let failure as SpawnFailure {
            throw .backendSpawnFailed(code: failure.code,
                                      detail: String(cString: strerror(failure.code)))
        } catch {
            throw .engineInternal(detail: "\(error)")
        }

        currentPID = pid
        lastExitStatus = nil
        try? "\(pid)".write(toFile: pidFile, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pidFile)
        log.info("backend started pid=\(pid)")
        return pid
    }

    func stop() async {
        guard let pid = currentPID else { return }
        guard isAlive(pid) else {
            forget(pid)
            return
        }
        log.info("stopping backend pid=\(pid)")
        kill(pid, SIGTERM)

        if await waitForExit(pid, within: terminationGrace) {
            forget(pid)
            return
        }
        log.warn("backend did not exit on TERM — sending KILL")
        kill(pid, SIGKILL)
        if await waitForExit(pid, within: .seconds(1)) {
            forget(pid)
            return
        }
        // Процесс пережил SIGKILL — например, залип в непрерываемом вводе-выводе на
        // utun. Забывать его нельзя: следующий запуск поднял бы второй amnezia-box,
        // они подрались бы за интерфейс, а остановить первый было бы уже нечем.
        log.error("backend pid=\(pid) survived SIGKILL — keeping the reference")
    }

    private func waitForExit(_ pid: Int32, within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: limit)
        while ContinuousClock.now < deadline {
            if !isAlive(pid) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !isAlive(pid)
    }

    private func forget(_ pid: Int32) {
        // Мог измениться, пока мы ждали: остановку и сверку никто не сериализует
        // между собой, и это правильно — сторож не должен ждать пять секунд.
        guard currentPID == pid else { return }
        currentPID = nil
        try? FileManager.default.removeItem(atPath: pidFile)
    }

    // MARK: - Работа с процессом

    /// Жив ли процесс — с учётом зомби.
    ///
    /// `kill(pid, 0)` для незапожатого ребёнка возвращает 0: запись в таблице
    /// процессов ещё есть. Из-за этого упавший amnezia-box вечно числился рабочим —
    /// состояние отдавалось как running, DNS-override не снимался, а остановка
    /// каждый раз ждала пять секунд и писала в лог «did not exit on TERM».
    private func isAlive(_ pid: Int32) -> Bool {
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            lastExitStatus = Self.exitStatus(from: status)
            log.info("reaped backend pid=\(pid) status=\(lastExitStatus.map(String.init) ?? "?")")
            return false
        }
        // ECHILD — процесс не наш ребёнок (мы его подхватили после перезапуска),
        // тогда полагаемся на kill(0).
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func exitStatus(from raw: Int32) -> Int32 {
        // WIFEXITED/WEXITSTATUS недоступны в Swift как макросы.
        (raw & 0x7f) == 0 ? (raw >> 8) & 0xff : -(raw & 0x7f)
    }

    /// Тот ли это процесс. Защита от переиспользования pid системой.
    private func nameMatches(_ pid: Int32) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return (pathString(fromCString: buffer) as NSString).lastPathComponent
            == (binary as NSString).lastPathComponent
    }

    private func readPidFile() -> Int32? {
        guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Ротация лога — здесь и только здесь.
    ///
    /// Единственный момент, когда файл никем не открыт: backend ещё не запущен.
    /// Приложение ротировать не может — переименование не касается уже открытого
    /// чужого дескриптора, и backend продолжил бы писать в переименованный файл.
    func rotateLogIfNeeded(maxBytes: UInt64 = 5 * 1024 * 1024) {
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: logPath),
              let size = attributes[.size] as? UInt64, size > maxBytes else { return }
        let rotated = logPath + ".1"
        try? manager.removeItem(atPath: rotated)
        try? manager.moveItem(atPath: logPath, toPath: rotated)
        log.info("rotated the backend log at \(size) bytes")
    }

    /// Открывает лог backend'а и возвращает fd, готовый стать его stdout.
    ///
    /// Путь ведёт в домашний каталог пользователя, а мы root. Здесь была дыра, и
    /// стоит объяснить её целиком, потому что защита выглядит достаточной, но ею
    /// не является.
    ///
    /// `O_NOFOLLOW` отсекает симлинки — и только их. Жёсткая ссылка симлинком не
    /// является: macOS позволяет непривилегированному пользователю создать жёсткую
    /// ссылку на чужой root-файл на том же томе. Пользователь клал такую ссылку на
    /// место своего лога, просил поднять туннель, и `fchown(fd, ownerUID, ...)`
    /// отдавал ему во владение, например, plist самого демона — то есть выполнение
    /// кода от root. Заодно в этот файл лился stdout backend'а.
    ///
    /// Поэтому правило теперь простое: **владельца меняем только у файла, который
    /// создали сами**. Существующий файл принимается, лишь если он обычный, у него
    /// ровно одна ссылка и он уже принадлежит владельцу.
    ///
    /// Каталог открывается отдельно и один раз, а файл — `openat` относительно него:
    /// так между проверкой каталога и открытием файла нельзя подменить путь.
    private func openLogFile() -> Int32? {
        let directory = (logPath as NSString).deletingLastPathComponent
        let name = (logPath as NSString).lastPathComponent
        guard let directoryFD = Self.openOwnerDirectory(directory, ownerUID: ownerUID, log: log) else {
            return nil
        }
        defer { close(directoryFD) }
        return Self.openOwnedLog(name: name, in: directoryFD, ownerUID: ownerUID, log: log)
    }

    /// Каталог лога: путь проходится по одному компоненту, каждый проверяется по
    /// дескриптору, и только последний может быть создан.
    ///
    /// Открытия целиком по пути недостаточно, и это не теория. `O_NOFOLLOW`
    /// проверяет ровно последний компонент — промежуточные ядро разворачивает
    /// молча, а промежуточные здесь пользовательские: `~/Library/Logs`
    /// принадлежит пользователю. Заменив его симлинком на `/Library/LaunchDaemons`,
    /// пользователь получал `ENOENT` на открытии, следом наш `mkdir` создавал
    /// каталог ВНУТРИ root-only дерева, а `fchown` отдавал этот каталог ему.
    ///
    /// Поэтому: `openat` на каждый компонент с `O_NOFOLLOW`, владелец каждого —
    /// root или владелец, и `mkdirat` относительно проверенного родителя.
    ///
    /// Единственное послабление — симлинк, принадлежащий root: создать такой в
    /// root-овом каталоге может только root, и без него не открыть даже `/tmp`
    /// (на macOS это ссылка на `/private/tmp`).
    static func openOwnerDirectory(_ path: String, ownerUID: uid_t, log: Logging) -> Int32? {
        let components = path.split(separator: "/").map(String.init)
        guard path.hasPrefix("/"), !components.isEmpty else {
            log.warn("refusing a relative log directory: \(path)")
            return nil
        }

        var parent = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return nil }

        for (index, component) in components.enumerated() {
            guard component != "." && component != ".." else {
                log.warn("refusing a log directory with a relative component: \(path)")
                close(parent)
                return nil
            }
            let isLast = index == components.count - 1
            var next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)

            if next < 0 {
                // Разбираемся по типу файла, а не по коду ошибки: на симлинк
                // `O_DIRECTORY|O_NOFOLLOW` отвечает ENOTDIR, а не ELOOP —
                // снято запуском на macOS 25.4, 2026-09-12.
                var entry = stat()
                if fstatat(parent, component, &entry, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard (entry.st_mode & S_IFMT) == S_IFLNK, entry.st_uid == 0 else {
                        log.warn("refusing to walk \(component) of the log directory")
                        close(parent)
                        return nil
                    }
                    // Симлинк, положенный root'ом: в root-овом каталоге больше
                    // некому. Без этого не открыть даже `/tmp` — на macOS это
                    // ссылка на `/private/tmp`.
                    next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                } else if errno == ENOENT, isLast {
                    // Создаём только последний компонент и только относительно уже
                    // проверенного родителя: между `mkdir` по пути и открытием путь
                    // подменяется, относительно дескриптора — нет.
                    guard mkdirat(parent, component, 0o700) == 0 || errno == EEXIST else {
                        log.warn("cannot create the log directory \(path): \(String(cString: strerror(errno)))")
                        close(parent)
                        return nil
                    }
                    next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if next >= 0 { fchown(next, ownerUID, 20) }
                }
            }

            close(parent)
            guard next >= 0 else {
                log.warn("cannot open \(component) of the log directory safely (errno=\(errno))")
                return nil
            }

            var info = stat()
            guard fstat(next, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == 0 || info.st_uid == ownerUID else {
                log.warn("refusing a log directory component owned by a third party: \(component)")
                close(next)
                return nil
            }
            parent = next
        }
        return parent
    }

    /// Файл лога внутри уже проверенного каталога.
    ///
    /// Сначала пробуем создать с `O_EXCL`: удача означает, что файл наш, ссылка
    /// ровно одна и владельца можно назначать безопасно. Если файл уже есть —
    /// открываем и принимаем, только когда он обычный, единственный по ссылкам и
    /// уже принадлежит владельцу. Ни при каких условиях не меняем владельца у
    /// файла, который создали не мы.
    static func openOwnedLog(name: String, in directoryFD: Int32,
                             ownerUID: uid_t, log: Logging) -> Int32? {
        let common = O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC
        let created = openat(directoryFD, name, common | O_CREAT | O_EXCL, 0o600)
        if created >= 0 {
            fchown(created, ownerUID, 20)
            fchmod(created, 0o600)
            return created
        }
        guard errno == EEXIST else {
            log.warn("cannot create the backend log (errno=\(errno)); output goes to /dev/null")
            return nil
        }

        // O_NONBLOCK обязателен, и это не про производительность.
        //
        // Открытие именованного канала на запись БЛОКИРУЕТСЯ, пока не появится
        // читатель. Путь пользовательский: достаточно `mkfifo` на месте лога, и
        // демон встаёт внутри активации целиком — вместе с актором, то есть
        // перестаёт отвечать вообще на всё, включая команду «выключить туннель».
        // С O_NONBLOCK такой канал даёт ENXIO сразу.
        let existing = openat(directoryFD, name, common | O_NONBLOCK)
        guard existing >= 0 else {
            // ELOOP — на месте лога симлинк, ENXIO — канал без читателя.
            log.warn("cannot open the backend log safely (errno=\(errno)); output goes to /dev/null")
            return nil
        }
        var info = stat()
        guard fstat(existing, &info) == 0 else {
            close(existing)
            return nil
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            log.warn("the backend log is not a regular file, refusing")
            close(existing)
            return nil
        }
        guard info.st_nlink == 1 else {
            // Жёсткая ссылка. Симлинком она не является, поэтому O_NOFOLLOW её
            // пропускает, — и именно так root-файл подставлялся под fchown.
            log.error("the backend log has \(info.st_nlink) links — refusing to touch it")
            close(existing)
            return nil
        }
        guard info.st_uid == ownerUID else {
            log.error("the backend log belongs to uid \(info.st_uid), not to the owner — refusing")
            close(existing)
            return nil
        }
        // Убедились, что это обычный файл: неблокирующий режим больше не нужен и
        // backend'у не нужен подавно.
        let flags = fcntl(existing, F_GETFL)
        if flags >= 0 { _ = fcntl(existing, F_SETFL, flags & ~O_NONBLOCK) }
        return existing
    }

    private struct SpawnFailure: Error { let code: Int32 }

    private func spawnDetached(arguments: [String], logFD: Int32?) throws -> Int32 {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        // POSIX_SPAWN_SETSID (0x0400) отвязывает ребёнка от управляющего терминала:
        // без него backend получает SIGHUP, когда launchd перезапускает движок.
        //
        // POSIX_SPAWN_CLOEXEC_DEFAULT (0x4000) закрывает у ребёнка ВСЕ дескрипторы,
        // кроме перечисленных явно. Без него amnezia-box наследовал клиентский и
        // слушающий сокеты — клиент не получал EOF после ответа и висел до таймаута.
        let setsid: Int16 = 0x0400
        let cloexecDefault: Int16 = 0x4000
        posix_spawnattr_setflags(&attr, setsid | cloexecDefault)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        if let logFD {
            // Именно fd, а не путь: addopen по пути пошёл бы по симлинку уже в
            // контексте ребёнка.
            posix_spawn_file_actions_adddup2(&actions, logFD, 1)
        } else {
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        defer { argv.compactMap { $0 }.forEach { free($0) } }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, binary, &actions, &attr, argv, environ)
        guard result == 0 else { throw SpawnFailure(code: result) }
        return pid
    }
}
