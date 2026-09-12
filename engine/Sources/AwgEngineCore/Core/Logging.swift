import Foundation
import Darwin
import os

enum LogLevel: String, Sendable {
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
}

/// Куда движок пишет о себе. Порт, потому что в тестах нужен тихий логгер,
/// а в бою — файл, который переживёт перезапуск демона.
protocol Logging: Sendable {
    func write(_ level: LogLevel, _ message: String)
}

extension Logging {
    func info(_ message: String)  { write(.info, message) }
    func warn(_ message: String)  { write(.warn, message) }
    func error(_ message: String) { write(.error, message) }
}

/// Файл с ротацией по размеру плюс `os_log`.
///
/// `os_log` добавлен не для дублирования: он попадает в системный лог, который
/// собирается вместе с остальной диагностикой macOS и переживает удаление демона.
/// Файл нужен там, где системный лог неудобен, — в отчёте пользователя.
final class FileLogger: Logging, @unchecked Sendable {

    private let path: String
    private let maxBytes: UInt64
    private let queue = DispatchQueue(label: "dev.awgroute.engine.log")
    private let osLog = os.Logger(subsystem: "dev.awgroute.engine", category: "engine")
    private let timestamps: ISO8601DateFormatter
    private var handle: FileHandle?

    init(path: String, maxBytes: UInt64 = 5 * 1024 * 1024) {
        self.path = path
        self.maxBytes = maxBytes
        self.timestamps = ISO8601DateFormatter()
        queue.sync { openHandle() }
    }

    func write(_ level: LogLevel, _ message: String) {
        switch level {
        case .info:  osLog.info("\(message, privacy: .public)")
        case .warn:  osLog.warning("\(message, privacy: .public)")
        case .error: osLog.error("\(message, privacy: .public)")
        }
        // Синхронно, а не в фоне. Строк здесь единицы в минуту — это переходы
        // состояния, — зато сообщение о том, почему демон не смог стартовать,
        // успевает уйти до `exit`. Асинхронная запись его теряла: единственное
        // объяснение отказа не доезжало никуда.
        queue.sync {
            let line = "\(timestamps.string(from: Date())) \(level.rawValue) \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            // Бросающий вариант: `write(_:)` кидает NSException, которое Swift не
            // ловит, и любая запись в лог при заполненном диске роняла бы root-демон.
            try? FileHandle.standardError.write(contentsOf: data)
            try? handle?.write(contentsOf: data)
            rotateIfNeeded()
        }
    }

    private func openHandle() {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil,
                                           attributes: [.posixPermissions: 0o600])
        }
        handle = FileHandle(forWritingAtPath: path)
        _ = try? handle?.seekToEnd()
    }

    private func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64, size > maxBytes else { return }
        try? handle?.close()
        let rotated = path + ".1"
        try? FileManager.default.removeItem(atPath: rotated)
        try? FileManager.default.moveItem(atPath: path, toPath: rotated)
        openHandle()
    }
}

/// Логгер, который ничего не делает. Для тестов.
struct SilentLogger: Logging {
    func write(_ level: LogLevel, _ message: String) {}
}

/// `String(cString:)` для массива CChar объявлен устаревшим: обрезаем по нулевому
/// байту сами.
func pathString(fromCString buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}
