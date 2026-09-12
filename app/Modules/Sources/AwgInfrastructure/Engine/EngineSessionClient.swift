import Foundation
import Darwin
import AwgDomain
import AwgProtocol

/// Реализация `EngineSession` поверх сокета движка.
///
/// Одно долгоживущее соединение: по нему уходят команды и приходят снимки. Раньше
/// режимов было два — короткий запрос-ответ и отдельная подписка, — и состояние
/// приходилось собирать из двух источников с разной судьбой.
///
/// Клиент переподключается сам. Движок может перезапуститься (обновление, kickstart,
/// падение), и приложение обязано это пережить, не требуя от пользователя ничего.
public actor EngineSessionClient: EngineSession {

    private let socketPath: String
    private let reconnectDelay: Duration
    /// Предел ожидания ответа.
    ///
    /// Команды движка быстрые: они только принимают желаемое состояние, применение
    /// идёт асинхронно. Поэтому молчание дольше этого — не долгая работа, а зависший
    /// демон, и признать это надо явно: без предела интерфейс остаётся с заблокированной
    /// кнопкой навсегда и без единого объяснения.
    private let requestTimeout: Duration

    private var fd: Int32?
    /// Номер соединения. Растёт на каждое подключение.
    ///
    /// Номер дескриптора удостоверением быть не может: POSIX выдаёт наименьший
    /// свободный, и следующий `connect` почти всегда получает тот же самый.
    /// Читатель прошлого соединения, проснувшийся после закрытия, доезжал до
    /// обработки уже тогда, когда номер принадлежал новому, — и рвал здоровую
    /// связь с сообщением «движок не отвечает».
    private var connectionID: UInt64 = 0
    private var reader: Task<Void, Never>?
    private var reconnector: Task<Void, Never>?
    private var inbound = Data()

    /// Ожидающие ответа команды: по одному соединению идут и ответы, и события.
    private var pending: [UUID: CheckedContinuation<Result<EngineProtocol.CommandResult, EngineError>, Never>] = [:]
    private var subscribers: [UUID: AsyncStream<EngineSnapshot?>.Continuation] = [:]
    private var logSubscribers: [UUID: AsyncStream<[String]>.Continuation] = [:]
    /// Подписчики, отписавшиеся раньше, чем успели зарегистрироваться.
    ///
    /// Регистрация и отписка идут двумя независимыми задачами, и порядок между
    /// ними ничем не задан. Если отписка выполнится первой, она не найдёт
    /// подписчика, а следом регистрация внесёт уже мёртвого: список никогда не
    /// опустеет, цикл переподключения будет ходить на сокет до конца процесса, а
    /// снимки — литься в завершённый поток.
    private var cancelledSubscriptions: Set<UUID> = []
    private var latest: EngineSnapshot?

    public init(socketPath: String = EngineProtocol.Names.socket,
                reconnectDelay: Duration = .seconds(2),
                requestTimeout: Duration = .seconds(15)) {
        self.socketPath = socketPath
        self.reconnectDelay = reconnectDelay
        self.requestTimeout = requestTimeout
    }

    // MARK: - EngineSession

    /// Дешёвая проверка без блокирующего ввода-вывода: сокет создаёт launchd, и его
    /// наличие означает, что демон установлен.
    public nonisolated var isReachable: Bool {
        FileManager.default.fileExists(atPath: socketPath)
    }

    public func snapshot() async throws(EngineError) -> EngineSnapshot {
        let result = try await send(.query)
        switch result {
        case .accepted(let snapshot): return snapshot
        case .failed(let fault):      throw .rejected(fault)
        }
    }

    @discardableResult
    public func setDesired(_ desired: DesiredTunnelState) async throws(EngineError) -> EngineSnapshot {
        let result = try await send(.setDesired(desired))
        switch result {
        case .accepted(let snapshot): return snapshot
        case .failed(let fault):      throw .rejected(fault)
        }
    }

    @discardableResult
    public func claim(_ spec: TunnelSpec) async throws(EngineError) -> EngineSnapshot {
        let result = try await send(.claim(spec))
        switch result {
        case .accepted(let snapshot): return snapshot
        case .failed(let fault):      throw .rejected(fault)
        }
    }

    public nonisolated func logLines() -> AsyncStream<[String]> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.subscribeLog(id: id, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unsubscribeLog(id: id) }
            }
        }
    }

    private func subscribeLog(id: UUID, continuation: AsyncStream<[String]>.Continuation) {
        logSubscribers[id] = continuation
    }

    private func unsubscribeLog(id: UUID) {
        logSubscribers.removeValue(forKey: id)
    }

    public nonisolated func snapshots() -> AsyncStream<EngineSnapshot?> {
        AsyncStream { continuation in
            let id = UUID()
            Task { await self.subscribe(id: id, continuation: continuation) }
            continuation.onTermination = { _ in
                Task { await self.unsubscribe(id: id) }
            }
        }
    }

    // MARK: - Подписка

    private func subscribe(id: UUID, continuation: AsyncStream<EngineSnapshot?>.Continuation) {
        guard cancelledSubscriptions.remove(id) == nil else { return }
        subscribers[id] = continuation
        if let latest { continuation.yield(latest) }
        // Соединение поднимается под первого же подписчика и дальше поддерживается
        // само. Неудача — не конец: движка может ещё не быть (его ставят при первом
        // запуске приложения), и подписка обязана это пережить. Раньше однократная
        // проверка в таком случае молча выключала всю автоматику до перезапуска.
        Task { await self.connectOrRetry() }
    }

    private func unsubscribe(id: UUID) {
        if subscribers.removeValue(forKey: id) == nil {
            // Отписка обогнала регистрацию — помечаем, чтобы та не внесла мёртвого.
            cancelledSubscriptions.insert(id)
        }
        if subscribers.isEmpty {
            reconnector?.cancel()
            reconnector = nil
        }
    }

    // MARK: - Отправка

    private func connectOrRetry() async {
        do {
            try await ensureConnected()
        } catch {
            // Молчать нельзя. Раньше первая неудача уходила только в цикл
            // переподключения, и подписчик, ни разу не получивший ничего, вечно
            // показывал «подключаемся к движку»: правду — что движка нет вовсе —
            // знала только вкладка настроек.
            for continuation in subscribers.values { continuation.yield(nil) }
            scheduleReconnect()
        }
    }

    private func send(_ command: EngineProtocol.Command) async throws(EngineError) -> EngineProtocol.CommandResult {
        guard isReachable else { throw .notInstalled }
        try await ensureConnected()
        guard let fd else { throw .unreachable(detail: "not connected") }

        let message = EngineProtocol.ClientMessage(command: command)
        var payload: Data
        do {
            payload = try EngineProtocol.Codec.encoder().encode(message)
        } catch {
            throw .malformedResponse(detail: "cannot encode the request: \(error)")
        }
        payload.append(EngineProtocol.messageDelimiter)

        do {
            try SocketIO.writeAll(payload, to: fd)
        } catch {
            disconnect(reason: error.detail)
            throw .unreachable(detail: error.detail)
        }

        // Сторож ставится ДО ожидания и снимается сразу после: регистрация
        // продолжения происходит в том же обороте актора, поэтому опередить её
        // сторож не может.
        let watchdog = expireTask(for: message.id)
        let outcome = await withCheckedContinuation { continuation in
            pending[message.id] = continuation
        }
        watchdog.cancel()
        switch outcome {
        case .success(let result): return result
        case .failure(let error):  throw error
        }
    }

    private func expireTask(for id: UUID) -> Task<Void, Never> {
        let limit = requestTimeout
        return Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            await self?.expire(id)
        }
    }

    private func expire(_ id: UUID) {
        guard pending[id] != nil else { return }
        // Рвём соединение целиком: демон, не ответивший на дешёвую команду, не
        // ответит и на следующую, а цикл переподключения поднимет связь заново.
        disconnect(reason: "the engine did not answer in time")
    }

    // MARK: - Соединение

    private func ensureConnected() async throws(EngineError) {
        guard fd == nil else { return }
        guard isReachable else { throw .notInstalled }
        do {
            let descriptor = try UnixSocket.connect(to: socketPath, timeout: 5)
            connectionID += 1
            fd = descriptor
            inbound.removeAll()
            startReader(on: descriptor, connection: connectionID)
        } catch {
            throw .unreachable(detail: error.detail)
        }
    }

    private func startReader(on descriptor: Int32, connection: UInt64) {
        reader?.cancel()
        reader = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let chunk = SocketIO.read(from: descriptor) else { break }
                await self?.received(chunk, from: connection)
            }
            await self?.readerFinished(connection)
        }
    }

    private func received(_ chunk: Data, from connection: UInt64) {
        guard connectionID == connection, fd != nil else { return }
        inbound.append(chunk)
        guard inbound.count <= EngineProtocol.maxMessageBytes else {
            disconnect(reason: "engine sent an oversized message")
            return
        }
        while let newline = inbound.firstIndex(of: EngineProtocol.messageDelimiter) {
            let line = Data(inbound[inbound.startIndex..<newline])
            inbound.removeSubrange(inbound.startIndex...newline)
            guard !line.isEmpty else { continue }
            handle(line)
        }
    }

    private func handle(_ line: Data) {
        let decoder = EngineProtocol.Codec.decoder()
        guard let message = try? decoder.decode(EngineProtocol.ServerMessage.self, from: line) else {
            // Сообщение чужой версии по нынешней схеме не разберётся. Версию поэтому
            // читаем отдельно — так же, как это делает движок для запросов.
            //
            // Проверено на живом демоне протокола v3: он отвечает своей формой
            // сообщения с полем protocolVersion, и без этой ветки пользователь при
            // обновлении получал «непонятный ответ» вместо «нужна другая версия»,
            // то есть подсказку, ведущую не туда.
            let probed = try? decoder.decode(VersionProbe.self, from: line)
            if let engineVersion = probed?.protocolVersion, engineVersion != EngineProtocol.version {
                failPending(with: .rejected(.protocolMismatch(engine: engineVersion,
                                                              client: EngineProtocol.version)))
            } else {
                failPending(with: .malformedResponse(detail: "unrecognised message from the engine"))
            }
            // Событие, которое мы не смогли разобрать, не должно исчезать молча:
            // подписчик иначе застывает навсегда при живом соединении. Рвём связь —
            // цикл переподключения либо восстановит её, либо покажет отказ.
            disconnect(reason: "the engine speaks a different protocol")
            return
        }
        switch message {
        case .reply(let id, let result):
            if case .accepted(let snapshot) = result { store(snapshot) }
            pending.removeValue(forKey: id)?.resume(returning: .success(result))
        case .event(let snapshot):
            store(snapshot)
        case .log(let lines):
            for continuation in logSubscribers.values { continuation.yield(lines) }
        }
    }

    /// Версия читается отдельно от тела: у сообщений разных версий разная форма.
    private struct VersionProbe: Decodable {
        let protocolVersion: Int
    }

    private func store(_ snapshot: EngineSnapshot) {
        latest = snapshot
        for continuation in subscribers.values { continuation.yield(snapshot) }
    }

    private func readerFinished(_ connection: UInt64) {
        // Только своё соединение: читатель прошлого мог проснуться после того, как
        // новое уже поднялось.
        guard connectionID == connection, fd != nil else { return }
        disconnect(reason: "the engine closed the connection")
    }

    private func disconnect(reason: String) {
        if let fd { close(fd) }
        fd = nil
        reader?.cancel()
        reader = nil
        inbound.removeAll()
        failPending(with: .unreachable(detail: reason))
        // Поток не обрываем — движок мог просто перезапуститься, — но о потере
        // связи сообщаем: состояние туннеля с этого момента неизвестно, и выдавать
        // последний снимок за действительность нельзя.
        for continuation in subscribers.values { continuation.yield(nil) }
        latest = nil
        scheduleReconnect()
    }

    private func failPending(with error: EngineError) {
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values {
            continuation.resume(returning: .failure(error))
        }
    }

    private func scheduleReconnect() {
        guard !subscribers.isEmpty, reconnector == nil else { return }
        let delay = reconnectDelay
        reconnector = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                if await self.reconnectOnce() { return }
            }
        }
    }

    /// Возвращает true, если связь восстановлена.
    private func reconnectOnce() async -> Bool {
        guard !subscribers.isEmpty else {
            reconnector = nil
            return true
        }
        do {
            try await ensureConnected()
        } catch {
            return false
        }
        reconnector = nil
        // Первым делом спрашиваем состояние: пока связи не было, оно могло
        // измениться, а событие об этом до нас не дошло. Результат раздаёт
        // подписчикам сам разбор ответа (`handle`), поэтому здесь его не трогаем:
        // повторная раздача давала подписчику один и тот же снимок дважды, а
        // подписчик на каждое значение шлёт движку команду.
        _ = try? await snapshot()
        return true
    }
}
