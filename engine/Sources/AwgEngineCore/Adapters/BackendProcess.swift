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
    /// Куда отдавать строки backend'а по мере их появления.
    private let onLog: @Sendable ([String]) -> Void
    private var lastFatal: String?
    private var drain: Task<Void, Never>?
    /// Незавершённый хвост последней строки между чтениями трубы.
    private var pendingLine = Data()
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
         log: Logging,
         onLog: @escaping @Sendable ([String]) -> Void = { _ in }) {
        self.binary = binary
        self.pidFile = pidFile
        self.logPath = logPath
        self.ownerUID = ownerUID
        self.terminationGrace = terminationGrace
        self.runner = runner
        self.log = log
        self.onLog = onLog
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
        // Хвост читаем с текущего конца: всё, что было до перезапуска демона, уже
        // в файле, а подписчикам нужны новые строки.
        var info = stat()
        startTailing(from: stat(logPath, &info) == 0 ? UInt64(info.st_size) : 0)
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

    /// Последняя строка FATAL, увиденная в выводе backend'а.
    ///
    /// Из памяти, а не из файла. Читать файл ради этого демон больше не может и не
    /// должен: вывод приходит трубой, и всё, что backend напечатал, проходит через
    /// нас. Чтение по пути раньше было второй дверью в тот же дом — по симлинку,
    /// блокирующе, с зависанием актора на именованном канале.
    func lastFatalLine() async -> String? { lastFatal }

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
        // Backend пишет прямо в файл, а демон этот файл читает. Не трубой — и это
        // снято опытом, а не рассуждением. Читающий конец трубы живёт в демоне;
        // демон перезапускается (обновление, kickstart, падение), и следующая
        // строка лога уходит в оборванную трубу. Go-процесс при записи в fd 1/2 в
        // такую трубу убивается SIGPIPE (снято 2026-09-13: код выхода 141), то есть
        // туннель умирал ровно в том случае, ради которого подхват существует.
        // Стенд это воспроизводит. Открытый файл перезапуска демона не замечает.
        //
        // Каталог принадлежит root целиком, поэтому ни открытие, ни чтение здесь не
        // нуждаются в обороне от подставленных путей: подставить их некому.
        let logFD = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        defer { if logFD >= 0 { close(logFD) } }
        var info = stat()
        let startOffset = (logFD >= 0 && fstat(logFD, &info) == 0) ? UInt64(info.st_size) : 0

        let pid: Int32
        do {
            pid = try spawnDetached(arguments: [binary, "run", "-c", configPath],
                                    logFD: logFD >= 0 ? logFD : nil)
        } catch let failure as SpawnFailure {
            throw .backendSpawnFailed(code: failure.code,
                                      detail: String(cString: strerror(failure.code)))
        } catch {
            throw .engineInternal(detail: "\(error)")
        }

        startTailing(from: startOffset)
        currentPID = pid
        lastExitStatus = nil
        // Незаписанный pid-файл — не мелочь, о которой можно промолчать. После
        // перезапуска демона подхват читает именно его: не найдя, демон считает
        // backend мёртвым, снимает DNS-override при живом туннеле, а следующее
        // подключение поднимает второй amnezia-box, дерущийся за utun. Ссылки на
        // первый при этом не остаётся ни у кого — остановить его нечем.
        //
        // Поэтому: не записалось — процесс останавливаем сами и сообщаем отказ.
        // Туннель, которым нельзя управлять, хуже отсутствующего туннеля.
        do {
            try "\(pid)".write(toFile: pidFile, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                  ofItemAtPath: pidFile)
        } catch {
            log.error("cannot record the backend pid — stopping it: \(error)")
            kill(pid, SIGKILL)
            _ = await waitForExit(pid, within: .seconds(2))
            currentPID = nil
            drain?.cancel()
            throw .engineInternal(detail: "cannot record the backend pid: \(error)")
        }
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

    /// Чтение журнала backend'а: новые строки раздаются подписчикам, последняя
    /// FATAL запоминается.
    ///
    /// Опрос раз в 200 мс, пока процесс отслеживается, и ещё один проход после —
    /// чтобы прощальные строки остановленного backend'а тоже доехали. Дольше
    /// простаивающий демон не просыпается.
    private func startTailing(from offset: UInt64) {
        drain?.cancel()
        pendingLine.removeAll()
        let path = logPath
        let sink = onLog
        drain = Task.detached(priority: .utility) { [weak self] in
            var position = offset
            var fd: Int32 = -1
            defer { if fd >= 0 { close(fd) } }
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            var finalPass = false
            while !Task.isCancelled {
                if fd < 0 { fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
                if fd >= 0 {
                    let n = buffer.withUnsafeMutableBytes {
                        pread(fd, $0.baseAddress, $0.count, off_t(position))
                    }
                    if n > 0 {
                        position += UInt64(n)
                        let lines = await self?.split(Data(buffer[0..<n])) ?? []
                        if !lines.isEmpty { sink(lines) }
                        continue
                    }
                }
                if await self?.isTracking() != true {
                    if finalPass { break }
                    finalPass = true
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func isTracking() -> Bool { currentPID != nil }

    /// Нарезка на строки с сохранением незавершённого хвоста между чтениями.
    func split(_ chunk: Data) -> [String] {
        pendingLine.append(chunk)
        guard pendingLine.count <= 1024 * 1024 else {
            // Backend, печатающий строку без перевода, не должен съесть память
            // демона: демон единолично владеет туннелем.
            pendingLine.removeAll()
            return []
        }
        var lines: [String] = []
        while let newline = pendingLine.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: pendingLine[pendingLine.startIndex..<newline], as: UTF8.self)
            pendingLine.removeSubrange(pendingLine.startIndex...newline)
            guard !line.isEmpty else { continue }
            if line.contains("FATAL") { lastFatal = line }
            lines.append(line)
        }
        return lines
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
