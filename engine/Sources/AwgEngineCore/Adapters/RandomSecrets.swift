import Foundation
import Security

/// Секрет Clash API — из системного CSPRNG.
///
/// Генерирует движок, а не приложение: секрет попадает в конфиг, который движок и
/// собирает, и возвращается клиенту вместе с фактом «туннель поднят». Раньше его
/// заранее выдавало приложение и хранило в общем объекте — при неудачном применении
/// оно оставалось с секретом, которого backend никогда не видел, и телеметрия молча
/// умирала до следующего переподключения.
struct RandomSecrets: SecretGenerating {
    func newSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
