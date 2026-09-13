import Foundation
import Darwin
import AwgDomain
import AwgProtocol

/// Сборка движка и его запуск.
///
/// Единственное место, где конкретные адаптеры встречаются с портами. Всё остальное
/// видит только протоколы — поэтому цикл сверки, машина системного DNS и разбор
/// протокола проверяются тестами без root, без сети и без настоящего backend'а.
///
/// Демон владеет процессом backend'а, системным DNS и ЖЕЛАЕМЫМ состоянием туннеля.
/// Приложение — его клиент, а не наоборот: желаемое состояние живёт здесь, поэтому
/// поднять туннель обратно после сна есть кому даже когда окна нет.
public enum EngineBootstrap {

    public static func run() -> Never {
        let log = FileLogger(path: EngineProtocol.Paths.log)

        guard let owner = resolveOwner(log: log) else { exit(1) }
        let configuration = EngineConfiguration.production(ownerUID: owner.uid,
                                                           ownerUser: owner.user,
                                                           ownerHome: owner.home)

        log.info("starting \(EngineProtocol.Names.engineBinary) pid=\(getpid()) "
                 + "owner=\(owner.user)(\(owner.uid)) protocol=v\(EngineProtocol.version)")

        let runner = ProcessRunner()
        let server = SocketServer(ownerUID: owner.uid, log: log)
        let reconciler = TunnelReconciler(
            config: configuration,
            backend: BackendProcess(binary: configuration.backendBinary,
                                    pidFile: configuration.pidFile,
                                    logPath: configuration.backendLog,
                                    ownerUID: configuration.ownerUID,
                                    terminationGrace: configuration.terminationGrace,
                                    runner: runner,
                                    log: log,
                                    onLog: { [weak server] in server?.publish(log: $0) }),
            dns: SystemDNS(backupPath: configuration.dnsBackup, runner: runner, log: log),
            vault: EphemeralConfigVault(path: configuration.activeConfig),
            log: log
        )

        let listener: Int32
        do {
            listener = try SocketServer.activatedSocket()
        } catch {
            log.error("cannot obtain the launchd socket: \(error)")
            exit(2)
        }

        Task {
            await reconciler.attach(sink: server)
            // Подхват идёт ДО приёма команд.
            //
            // Раньше сокет открывался первым, а подхват шёл в отдельной задаче с
            // тремя ожиданиями внутри. Приложение успевало прислать своё желаемое
            // состояние в этот зазор: команда «выключить» уходила в пустоту, потом
            // подхват объявлял живой туннель подхваченным, и снять его было уже
            // нельзя ничем — сверка защищает подхваченный туннель от остановки.
            // Соединения, пришедшие раньше, ждут в очереди launchd и ничего не теряют.
            await reconciler.adopt()

            // Медленный хвост подхвата — уже при открытом сокете. См. комментарий
            // к `adopt()`: раньше он стоял здесь же и держал сокет молчащим до
            // тридцати пяти секунд.
            Task { await reconciler.finishAdopting() }

            server.start(listenFD: listener) { command in
                switch command {
                case .query:
                    return .accepted(await reconciler.snapshot())
                case .setDesired(let desired):
                    switch await reconciler.setDesired(desired) {
                    case .success(let snapshot): return .accepted(snapshot)
                    case .failure(let fault):    return .failed(fault)
                    }
                case .claim(let spec):
                    switch await reconciler.claim(spec) {
                    case .success(let snapshot): return .accepted(snapshot)
                    case .failure(let fault):    return .failed(fault)
                    }
                }
            }
        }

        // Сторож: backend может умереть сам, и узнать об этом можно только спросив.
        // Расхождение уезжает клиентам событием — приложение ничего не опрашивает.
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: configuration.watchdogInterval)
                await reconciler.tick()
            }
        }

        // Наблюдатели держатся замыканиями задач: они живут столько же, сколько демон.
        let network = SystemNetworkObserver()
        let power = SystemPowerObserver()

        Task {
            for await satisfied in network.pathUpdates() {
                await reconciler.networkChanged(satisfied: satisfied)
            }
        }

        Task {
            for await event in power.events() {
                switch event {
                case .willSleep(let acknowledge):
                    // Система ждёт подтверждения — туннель снимаем спокойно,
                    // а не за отпущенные приложению три секунды.
                    await reconciler.suspend()
                    acknowledge()
                case .didWake:
                    await reconciler.resume()
                }
            }
        }

        // launchd присылает SIGTERM при выгрузке. Backend при этом НЕ трогаем: он
        // переживёт перезапуск движка, а `adopt()` подхватит его обратно. Полную
        // остановку заказывает тот, кто её хочет, — командой `setDesired(.down)`.
        signal(SIGTERM, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termination.setEventHandler {
            log.info("received SIGTERM, exiting")
            exit(0)
        }
        termination.resume()

        dispatchMain()
    }

    // MARK: - Владелец

    struct Owner {
        var uid: uid_t
        var user: String
        var home: String
    }

    /// Владелец приходит через окружение из plist, который заполняет установщик.
    /// Имя попадает в пути, поэтому проверяется, а не берётся на веру.
    static func resolveOwner(log: Logging) -> Owner? {
        let environment = ProcessInfo.processInfo.environment
        guard let uidText = environment[EngineProtocol.Environment.ownerUID],
              let uid = uid_t(uidText),
              let user = environment[EngineProtocol.Environment.ownerUser],
              isValidUserName(user)
        else {
            log.error("missing or invalid \(EngineProtocol.Environment.ownerUID)"
                      + " / \(EngineProtocol.Environment.ownerUser)")
            return nil
        }
        return Owner(uid: uid, user: user, home: homeDirectory(for: uid) ?? "/Users/\(user)")
    }

    static func isValidUserName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
    }

    /// Домашний каталог берём из passwd: склейка `/Users/<имя>` врёт для сетевых и
    /// переименованных учёток, и лог backend'а уезжал в несуществующий путь.
    static func homeDirectory(for uid: uid_t) -> String? {
        guard let entry = getpwuid(uid), let dir = entry.pointee.pw_dir else { return nil }
        let path = String(cString: dir)
        return path.isEmpty ? nil : path
    }
}
