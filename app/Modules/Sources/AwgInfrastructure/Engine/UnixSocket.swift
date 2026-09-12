import Foundation
import Darwin

/// Клиентский Unix-сокет: только байты и дескриптор, ни одного знания о том, что
/// по этому каналу ездит.
///
/// Дескриптором владеет вызывающий: соединение живёт дольше любой области видимости
/// и закрывается вместе с сеансом, а не с объектом.
enum UnixSocket {

    enum Failure: Error, Equatable {
        case cannotCreate(errno: Int32)
        case pathTooLong
        case cannotConnect(errno: Int32)
        case writeFailed(errno: Int32)

        var detail: String {
            switch self {
            case .cannotCreate(let e):  "socket() failed: \(String(cString: strerror(e)))"
            case .pathTooLong:          "socket path is too long"
            case .cannotConnect(let e): "connect() failed: \(String(cString: strerror(e)))"
            case .writeFailed(let e):   "write() failed: \(String(cString: strerror(e)))"
            }
        }
    }

    /// Подключается с таймаутом на установление связи. Таймаута на чтение нет
    /// намеренно: соединение долгоживущее, и молчание в нём — норма, а не сбой.
    static func connect(to path: String, timeout: TimeInterval) throws(Failure) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw .cannotCreate(errno: errno) }

        var limitValue = timeval(tv_sec: __darwin_time_t(timeout), tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limitValue, size)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let limit = MemoryLayout.size(ofValue: address.sun_path) - 1
        guard bytes.count <= limit else {
            close(fd)
            throw .pathTooLong
        }
        withUnsafeMutablePointer(to: &address.sun_path) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: limit + 1) { destination in
                for (i, byte) in bytes.enumerated() { destination[i] = CChar(bitPattern: byte) }
                destination[bytes.count] = 0
            }
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result >= 0 else {
            let code = errno
            close(fd)
            throw .cannotConnect(errno: code)
        }
        return fd
    }
}

enum SocketIO {

    static func writeAll(_ data: Data, to fd: Int32) throws(UnixSocket.Failure) {
        var failure: Int32?
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var sent = 0
            while sent < buffer.count {
                let n = write(fd, base.advanced(by: sent), buffer.count - sent)
                if n > 0 { sent += n; continue }
                if n < 0 && errno == EINTR { continue }
                failure = errno
                return
            }
        }
        if let failure { throw .writeFailed(errno: failure) }
    }

    /// Блокирующее чтение куска. Пустой результат означает, что другая сторона
    /// закрыла соединение.
    static func read(from fd: Int32, upTo limit: Int = 64 * 1024) -> Data? {
        var chunk = [UInt8](repeating: 0, count: limit)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n > 0 { return Data(chunk[0..<n]) }
            if n == 0 { return nil }
            if errno == EINTR { continue }
            return nil
        }
    }
}
