import Foundation
import AwgDomain

/// Хвост лога backend'а плюс ротация.
///
/// Причину падения здесь больше не ищут: её сообщает движок в снимке состояния —
/// он видит и лог, и код выхода процесса, а приложение видело только лог.
///
/// Ротация одна на все случаи — переименованием. `truncate` на месте не меняет inode,
/// поэтому tailer его не замечал, и панель логов замирала навсегда.
public final class FileLogSource: LogSource, @unchecked Sendable {

    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Поток новых строк.
    ///
    /// Ротацией приложение больше не занимается, и это не упрощение.
    /// Файл в этот момент уже открыт процессом backend'а: переименование его
    /// дескриптора не касается, backend продолжает писать в переименованный файл,
    /// нового не появляется — и панель логов остаётся пустой всю сессию туннеля,
    /// хотя лог пишется. Ротировать может только владелец дескриптора, то есть
    /// движок, и он делает это перед запуском backend'а.
    public func follow() -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .utility) { [fileURL] in
                await LogTailer.tail(file: fileURL) { continuation.yield($0) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Хвост файла разово — чтобы показать историю прошлой сессии, не подписываясь.
    public func recentTail(maxBytes: Int = 64 * 1024) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let tail = UInt64(min(Int(size), maxBytes))
        try? handle.seek(toOffset: size - tail)
        guard let data = try? handle.read(upToCount: Int(tail)) else { return [] }
        var lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        // Первая строка почти наверняка обрезана посередине.
        if size > tail, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    public func recentTail() -> [String] { recentTail(maxBytes: 64 * 1024) }

}
