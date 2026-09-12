import Foundation
import AwgDomain

/// Панель вывода backend'а.
///
/// Строки приходят от демона по тому же соединению, что и состояние. Раньше
/// приложение читало файл журнала само, и вокруг этого выросла целая механика:
/// слежение за инодом, обработка усечения, отслеживание фазы туннеля, чтобы знать,
/// когда прицепиться и когда отцепиться, отсрочка перед отцеплением, чтобы поймать
/// прощальный залп. Она порождала свои дефекты — после ротации терялись как раз
/// стартовые строки, ради которых панель и открывают, а потеря связи с демоном
/// выглядела как остановка туннеля.
///
/// Печатает эти строки процесс, которым владеет демон. Он их и раздаёт.
@MainActor
public final class LogViewModel: ObservableObject {

    @Published public private(set) var lines: [String] = []

    private var subscription: Task<Void, Never>?
    private static let maxLines = 5_000

    public init(lines source: @escaping @Sendable () -> AsyncStream<[String]>) {
        subscription = Task { [weak self] in
            for await chunk in source() {
                guard let self else { return }
                self.append(chunk)
            }
        }
    }

    deinit { subscription?.cancel() }

    public func clear() { lines.removeAll(keepingCapacity: false) }

    private func append(_ chunk: [String]) {
        lines.append(contentsOf: chunk)
        if lines.count > Self.maxLines {
            lines.removeFirst(lines.count - Self.maxLines)
        }
    }
}
