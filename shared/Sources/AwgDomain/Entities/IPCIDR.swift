import Foundation

/// Адрес или подсеть в той записи, которую backend примет в `ip_cidr`.
///
/// Backend разбирает значение Go-шными `netip.ParsePrefix` и `netip.ParseAddr`, и
/// непринятое значение — это FATAL при старте туннеля, а не отказ одного правила.
/// Поэтому грамматика здесь та же, что у `netip`, и сверяется с настоящим backend'ом
/// по фикстуре `ip_cidr_backend_verdicts.json`.
///
/// Не `inet_pton`: на macOS 26.4 он принимает ведущие нули в IPv4, группу из пяти
/// цифр (`00001::`) и зону (`fe80::1%en0`). Первые два backend отвергает.
///
/// Зону backend принимает, а здесь она не поддерживается намеренно: разбирать её
/// ради правил маршрутизации незачем.
enum IPCIDR {

    static func isValid(_ text: String) -> Bool {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        let maxBits: Int
        if parts[0].contains(":") {
            guard isIPv6(parts[0]) else { return false }
            maxBits = 128
        } else {
            guard isIPv4(parts[0]) else { return false }
            maxBits = 32
        }
        return parts.count == 1 || isPrefixLength(parts[1], max: maxBits)
    }

    /// Десятичное число без знака и без ведущих нулей: `/024` backend отвергает.
    private static func isPrefixLength(_ text: Substring, max: Int) -> Bool {
        guard isDecimal(text, maxDigits: 3), let bits = Int(text) else { return false }
        return bits <= max
    }

    private static func isIPv4(_ text: Substring) -> Bool {
        let octets = text.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { octet in
            guard isDecimal(octet, maxDigits: 3), let value = Int(octet) else { return false }
            return value <= 255
        }
    }

    private static func isIPv6(_ text: Substring) -> Bool {
        var hex = text
        var groups = 0
        // Хвост в записи IPv4 (`::ffff:1.2.3.4`) занимает две группы.
        if hex.contains(".") {
            guard let colon = hex.lastIndex(of: ":"),
                  isIPv4(hex[hex.index(after: colon)...]) else { return false }
            hex = hex[...colon]
            if !hex.hasSuffix("::") { hex = hex.dropLast() }
            groups = 2
        }

        let halves = hex.components(separatedBy: "::")
        switch halves.count {
        case 1:
            guard let count = hexGroups(halves[0]) else { return false }
            return count + groups == 8
        case 2:
            // `::` заменяет хотя бы одну группу нулей: восемь явных групп рядом
            // с ним backend отвергает.
            guard let head = hexGroups(halves[0]), let tail = hexGroups(halves[1]) else { return false }
            return head + tail + groups <= 7
        default:
            return false
        }
    }

    /// Число групп по 1–4 шестнадцатеричные цифры, разделённых одним двоеточием.
    private static func hexGroups(_ text: String) -> Int? {
        if text.isEmpty { return 0 }
        let groups = text.split(separator: ":", omittingEmptySubsequences: false)
        let valid = groups.allSatisfy { group in
            (1...4).contains(group.utf8.count) && group.utf8.allSatisfy { byte in
                (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
            }
        }
        return valid ? groups.count : nil
    }

    /// Только ASCII-цифры (`Character.isNumber` пропустил бы и `１`), без ведущего
    /// нуля у числа длиннее одной цифры.
    private static func isDecimal(_ text: Substring, maxDigits: Int) -> Bool {
        let bytes = text.utf8
        return (1...maxDigits).contains(bytes.count)
            && bytes.allSatisfy { (0x30...0x39).contains($0) }
            && (bytes.count == 1 || bytes.first != 0x30)
    }
}
