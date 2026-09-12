import Foundation
import AwgDomain

/// Внешний адрес — признак того, что трафик действительно идёт через туннель.
///
/// Здесь раньше жил ещё и клиент управляющего API backend'а (`clash_api`), через
/// который читался счётчик скорости. Он ушёл вместе с самим API: интерфейс на
/// loopback показывал адреса назначения всего трафика и позволял менять роутинг,
/// а держался на токене, который ездил в снимке состояния, то есть был доступен
/// любому процессу пользователя. Байты в секунду такой поверхности не стоят.
///
/// Запрос идёт наружу обычным https и, разумеется, сообщает стороннему сервису,
/// что кто-то с этого адреса спрашивает свой адрес. Иначе внешний адрес не узнать.
public struct PublicAddressProbe: PublicAddressSource {

    public init() {}

    public func externalIP() async -> String? {
        for source in ["https://api.ipify.org", "https://ifconfig.me/ip"] {
            guard let url = URL(string: source) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            request.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let text = String(data: data, encoding: .utf8)?
                      .trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.count <= 45,
                  text.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == ":" })
            else { continue }
            return text
        }
        return nil
    }
}
