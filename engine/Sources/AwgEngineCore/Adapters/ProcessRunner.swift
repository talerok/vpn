import Foundation

/// Запуск внешних команд с обязательным таймаутом.
///
/// Таймаут не опция: `configd` подвисает при переключении сетей — обычное дело, —
/// и `scutil` вместе с ним. Раньше это блокировало обработчик навсегда, и
/// пользователь не мог даже отключиться.
struct ProcessRunner: CommandRunning {

    private let queue = DispatchQueue(label: "dev.awgroute.engine.exec",
                                      qos: .userInitiated,
                                      attributes: .concurrent)

    func run(_ executable: String,
             arguments: [String],
             input: String?,
             timeout: Duration) async -> CommandOutcome {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: Self.execute(executable,
                                                            arguments: arguments,
                                                            input: input,
                                                            timeout: timeout))
            }
        }
    }

    private static func execute(_ executable: String,
                                arguments: [String],
                                input: String?,
                                timeout: Duration) -> CommandOutcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        let stdin = Pipe()
        if input != nil { process.standardInput = stdin }

        do {
            try process.run()
        } catch {
            return CommandOutcome(status: -1, output: "\(error)", timedOut: false)
        }

        if let input, let data = input.data(using: .utf8) {
            try? stdin.fileHandleForWriting.write(contentsOf: data)
        }
        if input != nil { try? stdin.fileHandleForWriting.close() }

        // Читаем в отдельном потоке: буфер канала конечен, и процесс, пишущий больше
        // него, встанет насмерть, пока мы ждём его завершения.
        let done = DispatchSemaphore(value: 0)
        let collected = Collector()
        DispatchQueue.global(qos: .userInitiated).async {
            collected.set(output.fileHandleForReading.readDataToEndOfFile())
            done.signal()
        }

        let deadline = DispatchTime.now() + .milliseconds(Int(timeout.inSeconds * 1000))
        if done.wait(timeout: deadline) == .timedOut {
            // SIGTERM зависший в ядре процесс не обрабатывает, а поток чтения
            // остаётся заблокированным навсегда, пока жив пишущий конец канала.
            // Раньше каждое зависание стоило потока и оставляло живой процесс;
            // команды DNS идут на каждом подключении и отключении.
            process.terminate()
            if done.wait(timeout: .now() + .seconds(1)) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + .seconds(2))
            }
            process.waitUntilExit()
            return CommandOutcome(status: -1, output: collected.text, timedOut: true)
        }
        process.waitUntilExit()
        return CommandOutcome(status: process.terminationStatus,
                              output: collected.text,
                              timedOut: false)
    }

    /// Крошечная коробка под результат чтения: он приходит из другого потока.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func set(_ value: Data) {
            lock.lock(); data = value; lock.unlock()
        }

        var text: String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

