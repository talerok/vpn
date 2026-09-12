import Foundation
import AwgDomain

/// Состояние самого демона для интерфейса.
///
/// Отдельно от `TunnelStore`: там состояние ТУННЕЛЯ, здесь — того, кто им управляет.
/// Раньше о движке было известно ровно одно — существует ли файл сокета, и отличить
/// «не установлен», «завис» и «версия не та» было нельзя.
@MainActor
public final class EngineStore: ObservableObject {

    @Published public private(set) var health: EngineHealth = .notInstalled
    @Published public private(set) var isBusy = false
    @Published public private(set) var lastError: EngineInstallError?

    private let session: EngineSession
    private let lifecycle: EngineLifecycle
    private let preferences: Preferences
    private var observation: Task<Void, Never>?
    /// Окно может появляться много раз за сеанс (Spaces, повторное открытие),
    /// а промпт пароля — ровно один.
    private var didRunLaunchCheck = false

    public init(session: EngineSession, lifecycle: EngineLifecycle, preferences: Preferences) {
        self.session = session
        self.lifecycle = lifecycle
        self.preferences = preferences
        // Подписка, а не только разовый опрос при появлении экрана. Раньше
        // здоровье писалось лишь из `refresh()`, и вкладка настроек могла
        // бесконечно показывать «Running, up 3h» у снесённого демона, противореча
        // вкладке туннеля, которая знала правду из живого потока.
        observation = Task { [weak self] in
            guard let stream = self?.session.snapshots() else { return }
            for await value in stream {
                guard let self else { return }
                if let value {
                    // «Есть обновление» не перебивается событием из потока.
                    // Отставший, но совместимый по протоколу демон продолжает слать
                    // события, и на первом же изменении фазы «Update available»
                    // превращалось в «Running» — а выйти из этого состояния нельзя:
                    // обновление делает только проверка при запуске, и она закрыта
                    // флагом на весь процесс. Пользователь, отменивший запрос
                    // пароля, оставался без подсказки навсегда.
                    if case .outdated = self.health {} else {
                        self.health = .running(value.engine)
                    }
                } else if case .running = self.health {
                    self.health = .unreachable(.unreachable(detail: "the connection was lost"))
                }
            }
        }
    }

    deinit { observation?.cancel() }

    public var isInstalled: Bool { health != .notInstalled }

    public func refresh() async {
        guard lifecycle.isInstalled else {
            health = .notInstalled
            return
        }
        // Сверяем бинарь ДО обращения к сокету.
        //
        // Отставший демон может вовсе не ответить: протокол v3 считал границей
        // запроса полузакрытый сокет, v4 — разделитель строк, поэтому старый демон
        // ждёт EOF, не дожидается и молча закрывает соединение. Проверено на живом
        // демоне v3 (2026-09-12): пятнадцать секунд ожидания и «движок не
        // отвечает» вместо внятного «нужно обновить». Сравнение бинарей отвечает
        // на тот же вопрос мгновенно и без сокета.
        if await lifecycle.needsUpgrade() {
            health = .outdated(nil)
            return
        }
        do {
            let snapshot = try await session.snapshot()
            health = .running(snapshot.engine)
        } catch .rejected(.protocolMismatch(let engine, let client)) {
            health = .incompatible(engineVersion: engine, appVersion: client)
        } catch {
            health = .unreachable(error)
        }
    }

    public func install() async {
        await perform(.install)
    }

    public func uninstall() async {
        await perform(.uninstall)
    }

    /// Снять туннель перед удалением демона.
    ///
    /// Живёт здесь, а не в экране настроек: удаление, оставившее root-процесс с
    /// подменённым системным DNS и без единого способа его снять, — свойство
    /// операции, а не конкретной кнопки. Следующий вызывающий об этом не вспомнит.
    private func stopTunnelBeforeRemoval() async {
        guard session.isReachable else { return }
        _ = try? await session.setDesired(.down)
    }

    /// Перезапуск, а не выгрузка: выгруженный демон `KeepAlive` обратно не поднимет,
    /// и приложение осталось бы без движка до переустановки.
    public func restart() async {
        await perform(.restart)
    }

    /// Автоматическая установка при запуске приложения. Два случая: движка нет и
    /// пользователь не отказывался — ставим; движок есть, но отстал от бандла —
    /// обновляем, иначе он не понимает новых команд, и приложение работает так,
    /// будто исправления не было.
    public func installIfNeededOnLaunch() async {
        guard !didRunLaunchCheck else { return }
        didRunLaunchCheck = true
        if lifecycle.isInstalled {
            guard await lifecycle.needsUpgrade() else { return await refresh() }
            await perform(.install)
            return
        }
        guard !preferences.engineInstallDeclined() else { return await refresh() }
        await perform(.install, recordDecline: true)
    }

    /// Операции перечислены, а не переданы замыканием: типизированные ошибки через
    /// непрозрачное замыкание не проходят, а терять их тип ради удобства не стоит.
    private enum Operation {
        case install, uninstall, restart
    }

    private func perform(_ operation: Operation, recordDecline: Bool = false) async {
        isBusy = true
        lastError = nil
        do {
            switch operation {
            case .install:
                try await lifecycle.install()
            case .uninstall:
                await stopTunnelBeforeRemoval()
                try await lifecycle.uninstall()
            case .restart:
                // Перезапуск туннель переживает: движок подхватит его обратно.
                try await lifecycle.restart()
            }
        } catch {
            lastError = error
            // Отказ от установки запоминаем, чтобы не предлагать её при каждом
            // запуске. Явное нажатие «Install» этот отказ снимает.
            if recordDecline, error == .cancelledByUser {
                preferences.setEngineInstallDeclined(true)
            }
        }
        await refresh()
        isBusy = false
    }
}

/// Что известно о движке. Производное от снимка и от состояния установки —
/// поэтому живёт здесь, а не в домене.
public enum EngineHealth: Equatable, Sendable {
    case notInstalled
    /// Сокет есть, но движок не отвечает: завис либо не поднялся.
    case unreachable(EngineError)
    case running(EngineInfo)
    /// Бинарь отличается от того, что в бандле приложения. Сведений о самом движке
    /// может не быть вовсе: отставший демон способен не ответить на запрос.
    case outdated(EngineInfo?)
    /// Отвечает, но говорит на другой версии протокола.
    case incompatible(engineVersion: Int, appVersion: Int)

    public var info: EngineInfo? {
        switch self {
        case .running(let info): info
        case .outdated(let info): info
        default: nil
        }
    }

    public var isHealthy: Bool {
        if case .running = self { return true }
        return false
    }
}
