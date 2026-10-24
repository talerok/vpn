import Foundation
import AwgDomain

/// Контракт между приложением и движком (`awgroute-engine`).
///
/// Линкуется в оба бинаря и говорит типами домена — одно определение вместо двух
/// наборов констант в раздельно собираемых модулях.
///
/// ## Что изменилось в v4
///
/// **Вместо команд — желаемое состояние.** Было `start`/`stop`/`restart`: действия,
/// по которым нельзя понять, что должно быть после сбоя, и чья идемпотентность
/// определялась через процесс («жив ли») вместо конфига («тот ли»). Из-за этого
/// `start` с другим профилем на живом туннеле молча ничего не делал, а повторные
/// попытки после сна приходилось организовывать приложению — то есть процессу,
/// который умирает первым. Теперь клиент задаёт `DesiredTunnelState`, а сведение
/// желаемого с фактическим — цикл внутри движка.
///
/// **Вместо готового конфига — спецификация.** Приложение больше не присылает JSON
/// для sing-box: оно присылает профиль и правила, а конфиг для процесса, работающего
/// от root, движок собирает сам. Проверить подпись клиента без Developer ID нельзя,
/// поэтому граница держится не на том, КТО просит, а на том, ЧТО можно попросить.
///
/// **Вместо строк — типы.** Отказы едут как `EngineFault`, состояния как
/// `TunnelPhase`. Раньше на проводе был свободный текст, и клиент угадывал смысл
/// ошибки по её формулировке.
///
/// **Одно соединение вместо двух режимов.** Каждое соединение и принимает команды,
/// и получает события. Отдельной подписки нет, и мёртвый подписчик обнаруживается
/// чтением, а не неудачной записью при следующем событии.
public enum EngineProtocol {

    /// Поднимать при каждом несовместимом изменении сообщений.
    ///
    /// Равенство строгое: движок обновляется вместе с приложением (установщик
    /// сверяет SHA256 бинарей), поэтому окно совместимости не нужно, а молчаливая
    /// работа с двумя формами одного сообщения — ровно та беда, ради которой версия
    /// и заведена.
    ///
    /// v6: условие правила `ipCIDR`. Движок v5 такую спеку не разбирает и ответил
    /// бы «unrecognised command» — подсказкой, ведущей не туда.
    public static let version = 6

    // MARK: - Имена и пути

    public enum Names {
        public static let daemonLabel = "dev.awgroute.engine"
        public static let engineBinary = "awgroute-engine"
        public static let backendBinary = "amnezia-box"

        public static let socket = "/var/run/awgroute-engine.sock"

        /// Каталог для привилегированных бинарей. Root-only на запись — и это
        /// существенно: движок запускает оттуда backend от root.
        public static let installDir = "/Library/PrivilegedHelperTools"
        public static let installedEngine = installDir + "/awgroute-engine"

        /// Backend живёт рядом с движком, а не в бандле приложения.
        ///
        /// Раньше движок исполнял `/Applications/AwgRoute.app/Contents/Resources/amnezia-box`.
        /// Этот путь доступен на запись администратору, а если приложение лежит в
        /// `~/Applications` — и обычному пользователю: то есть подменой файла можно
        /// было заставить root выполнить что угодно. Заодно расходились версии —
        /// приложение проверяло конфиг своим бинарём, движок запускал другой.
        public static let installedBackend = installDir + "/awgroute-amnezia-box"

        public static let launchDaemonPlist = "/Library/LaunchDaemons/dev.awgroute.engine.plist"

        /// Пути прошлых версий. Сносятся при установке: иначе в системе остаются
        /// два демона, каждый со своим сокетом, и оба управляют backend'ом.
        public enum Legacy {
            public static let helperLabel = "dev.awgroute.helper"
            public static let helperPlist = "/Library/LaunchDaemons/com.awgroute.helper.plist"
            public static let helperBinary = "/Library/PrivilegedHelperTools/awgroute-helper"
            public static let helperSocket = "/var/run/awgroute-helper.sock"
            public static let helperStateDir = "/var/db/awgroute-helper"
        }
    }

    /// Каталоги движка. Всё, что связано с работой туннеля, лежит здесь и
    /// принадлежит root: приватный ключ в конфиге не виден процессам пользователя.
    public enum Paths {
        public static let stateDir = "/var/db/awgroute-engine"
        public static let activeConfig = stateDir + "/active-config.json"
        public static let dnsBackup = stateDir + "/dns-backup.json"
        /// Кеш скачанных rule-set'ов. Переехал из `~/Library/Caches`: туда писал
        /// root, оставляя в домашнем каталоге пользователя файлы, которые он потом
        /// не мог удалить.
        public static let backendCache = stateDir + "/backend-cache.db"
        /// Лог backend'а. В root-only каталоге, а не в домашнем каталоге
        /// пользователя.
        ///
        /// Раньше он лежал в `~/Library/Logs`, и root открывал его по пути,
        /// заданному пользователем. Это была не одна дыра, а порода: жёсткая ссылка
        /// на чужой root-файл (O_NOFOLLOW её пропускает), именованный канал
        /// (открытие на запись блокируется и вешает демон), симлинк в промежуточном
        /// компоненте пути (O_NOFOLLOW проверяет только последний). Каждая
        /// затыкалась отдельно, и следующая была делом времени. Здесь путь целиком
        /// принадлежит root, и подставить в него нечего.
        public static let backendLog = stateDir + "/backend.log"
        public static let log = "/var/log/awgroute-engine.log"
        public static let pidFile = "/var/run/awgroute-engine-backend.pid"

        /// Лог backend'а остаётся в домашнем каталоге владельца: его читает
        /// приложение без прав root.

    }

    /// Переменные окружения, через которые установщик сообщает движку владельца.
    public enum Environment {
        public static let ownerUID = "AWGROUTE_OWNER_UID"
        public static let ownerUser = "AWGROUTE_OWNER_USER"
    }

    // MARK: - Сообщения

    /// Запрос клиента.
    public struct ClientMessage: Equatable, Sendable, Codable {
        public var protocolVersion: Int
        /// Для сопоставления с ответом: по одному соединению идут и ответы, и события.
        public var id: UUID
        public var command: Command

        public init(id: UUID = UUID(), command: Command) {
            self.protocolVersion = EngineProtocol.version
            self.id = id
            self.command = command
        }
    }

    public enum Command: Equatable, Sendable, Codable {
        /// Отдать текущий снимок и ничего не менять.
        case query
        /// Задать желаемое состояние. Применение асинхронно: ответ подтверждает
        /// приём, ход виден в событиях.
        case setDesired(DesiredTunnelState)
        /// Признать подхваченный туннель собранным из этой спеки — но только если
        /// это правда.
        ///
        /// Отдельная команда, а не `setDesired`, потому что разница в цене ошибки.
        /// Движок, переживший перезапуск, знает, что туннель работает, но не знает,
        /// из чего он собран; приложение это ЗНАЕТ ЛИШЬ ПРЕДПОЛОЖИТЕЛЬНО — по своему
        /// выбранному профилю, который мог смениться, пока движка не было. Обычный
        /// заказ на несовпавшей спеке снёс бы работающий туннель и поднял другой,
        /// без единого действия пользователя. Эта команда при несовпадении не делает
        /// ничего и отвечает отказом — тогда решает человек.
        case claim(TunnelSpec)
    }

    /// Сообщение движка. Ответ на запрос либо самостоятельное событие.
    public enum ServerMessage: Equatable, Sendable, Codable {
        case reply(id: UUID, result: CommandResult)
        case event(EngineSnapshot)
        /// Строки, которые напечатал backend.
        ///
        /// Едут тем же соединением, что и состояние. Раньше приложение читало файл
        /// журнала само, и это тянуло за собой слежение за инодом, обработку
        /// усечения, ротацию с двух сторон и потерю стартовых строк после неё.
        /// Здесь порождающий процесс — демон, и он единственный, кому эти строки
        /// вообще видны.
        case log([String])
    }

    public enum CommandResult: Equatable, Sendable, Codable {
        case accepted(EngineSnapshot)
        case failed(EngineFault)
    }

    // MARK: - Кадрирование и кодирование

    /// Сообщения разделяются `\n` в обе стороны. JSON-кодировщик экранирует переводы
    /// строк внутри значений, поэтому разделитель однозначен.
    public static let messageDelimiter: UInt8 = 0x0A

    /// Предел на одно сообщение. Спека содержит правила пользователя, но не бесконечна.
    public static let maxMessageBytes = 4 * 1024 * 1024

    /// Единый кодировщик для обеих сторон.
    ///
    /// Стратегия дат задана явно: значение по умолчанию у `JSONEncoder` и
    /// `JSONDecoder` совпадает сегодня, но это совпадение, а не контракт, и разъезд
    /// проявился бы как «движок отвечает неразборчиво» без единой подсказки.
    public enum Codec {
        public static func encoder() -> JSONEncoder {
            let e = JSONEncoder()
            e.dateEncodingStrategy = .iso8601
            // Стабильный порядок ключей: без него эталон провода нестабилен, а
            // сравнивать сообщения в отладке невозможно.
            e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return e
        }

        public static func decoder() -> JSONDecoder {
            let d = JSONDecoder()
            d.dateDecodingStrategy = .iso8601
            return d
        }
    }
}
