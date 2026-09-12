import Foundation
import AwgDomain

/// Конфиг живёт ровно столько, сколько работает туннель.
///
/// Каталог root-only (0700), поэтому распакованный приватный ключ не виден
/// процессам пользователя вообще. Раньше конфиг лежал в `~/Library/Caches` под
/// учёткой пользователя, а удалением занималось приложение — отсюда была гонка:
/// оно успевало стереть файл до того, как backend его открывал.
///
/// Секрета «в покое» здесь нет: `discard()` вызывается при остановке, между
/// сессиями на диске не остаётся ничего.
struct EphemeralConfigVault: ConfigVault {

    let path: String

    init(path: String) {
        self.path = path
    }

    func store(_ config: Data) throws(EngineFault) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw .engineInternal(detail: "cannot create \(dir): \(error)")
        }
        chown(dir, 0, 0)

        // Пишем через O_EXCL|O_NOFOLLOW: каталог наш и root-only, но привычка дешевле
        // разбора последствий. Права 0600 выставляются сразу, а не вторым шагом.
        if FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.removeItem(atPath: path)
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw .engineInternal(detail: "cannot create config: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }

        let written = config.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var total = 0
            while total < buffer.count {
                let n = write(fd, base.advanced(by: total), buffer.count - total)
                if n <= 0 { break }
                total += n
            }
            return total
        }
        guard written == config.count else {
            throw .engineInternal(detail: "short write of config: \(written)/\(config.count) bytes")
        }
        return path
    }

    func stored() -> Data? {
        try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    func discard() {
        try? FileManager.default.removeItem(atPath: path)
    }
}
