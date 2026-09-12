import Foundation
import AwgDomain

/// Сборка конфига amnezia-box (форк sing-box) из спецификации туннеля.
///
/// Единственное место во всём проекте, где известны имена полей backend'а. Имена
/// строго по `option/awg.go` ветки `awg-1.14.0`.
///
/// Собирает конфиг ДВИЖОК, а не приложение. Смысл не в удобстве: конфиг исполняет
/// процесс с правами root, а приложение находится по другую сторону границы
/// привилегий, и подпись его проверить нельзя. Раньше от пользователя принимался
/// сырой JSON секций `route` и `dns`, и его приходилось процеживать санитайзером;
/// теперь правила — типизированное значение, и весь конфиг до последнего ключа
/// собирается здесь. Ключа, которого мы не написали, в нём быть не может.
public enum SingBoxConfig {

    /// Параметры, которые задаёт тот, кто запускает backend.
    public struct Runtime: Equatable, Sendable {
        /// `experimental.cache_file`. Кеширует скачанные remote rule-set'ы: без него
        /// sing-box качает каждый заново при КАЖДОМ старте, и любой сетевой сбой
        /// валит туннель целиком — ошибка `initial rule-set` фатальна.
        public var cacheFilePath: String
        /// Адрес Clash API.
        public var clashListen: String
        /// Токен Clash API. Без него любой локальный процесс читает `/connections`,
        /// то есть адреса назначения всего туннелируемого трафика, и может менять
        /// роутинг через тот же управляющий интерфейс, которым пользуется приложение.
        public var clashSecret: String
        /// Тег endpoint'а. Он же зарезервированное имя `vpn` в правилах пользователя.
        public var endpointTag: String
        public var tunInterfaceName: String
        /// Внутренний адрес TUN — не пересекается с обычным LAN.
        public var tunAddress: String
        /// MTU для TUN. 1376 — то же, что выставляет нативный AmneziaVPN на macOS.
        /// Внешний пакет: 1376 + WG(48) + UDP/IP(28) = 1452, влезает в 1500 с запасом
        /// на промежуточные туннели. Завышение до 1408 ломало handshake Chromium
        /// на netstack gVisor.
        public var tunMTU: UInt32
        public var dnsStrategy: String

        public init(cacheFilePath: String,
                    clashListen: String,
                    clashSecret: String,
                    endpointTag: String = "vpn",
                    tunInterfaceName: String = "utun123",
                    tunAddress: String = "172.19.0.1/30",
                    tunMTU: UInt32 = 1376,
                    dnsStrategy: String = "ipv4_only") {
            self.cacheFilePath = cacheFilePath
            self.clashListen = clashListen
            self.clashSecret = clashSecret
            self.endpointTag = endpointTag
            self.tunInterfaceName = tunInterfaceName
            self.tunAddress = tunAddress
            self.tunMTU = tunMTU
            self.dnsStrategy = dnsStrategy
        }
    }

    // MARK: - Проверка спецификации

    /// Что должно быть верно про спеку до того, как из неё соберётся конфиг.
    ///
    /// Проверяет движок, а не приложение: приложению доверять нельзя. Ошибки здесь
    /// означают нарушение контракта клиентом, поэтому это `SpecRejection`, а не
    /// отказ времени выполнения.
    public static func validate(spec: TunnelSpec) throws(SpecRejection) {
        guard !spec.config.peers.isEmpty else { throw .emptyPeerList }
        guard !spec.config.interface.privateKey.isEmpty,
              spec.config.interface.privateKey != Profile.secretPlaceholder else {
            throw .missingPrivateKey
        }
        for peer in spec.config.peers {
            guard !peer.endpointHost.isEmpty, peer.endpointPort > 0 else {
                throw .invalidEndpoint(detail: "\(peer.endpointHost):\(peer.endpointPort)")
            }
        }
        try spec.rules.validate()
    }

    // MARK: - Рендеринг

    public static func render(spec: TunnelSpec, runtime: Runtime) throws(SpecRejection) -> Data {
        // Та же проверка, что и на приёме команды: два набора условий разошлись бы,
        // и рендерер начал бы принимать то, что приёмник отверг, или наоборот.
        try validate(spec: spec)

        let dns = defaultDNS(remote: DNSPolicy.remote(from: spec.config.interface.dns),
                             runtime: runtime)

        // MTU у TUN не должен превышать MTU у AWG, иначе пакеты из TUN не влезают
        // в полезную нагрузку AWG (заголовок WG + набивка S1..S4).
        let tunMTU = spec.config.interface.mtu ?? runtime.tunMTU

        let root: [String: Any] = [
            // info — повседневный режим: видны старт/стоп, handshake, ошибки роутинга.
            // На активном трафике debug растёт примерно на 500 КБ/мин.
            "log": ["level": "info", "timestamp": true],
            "dns": dns,
            "inbounds": [[
                "type": "tun",
                "tag": "tun-in",
                "interface_name": runtime.tunInterfaceName,
                "address": [runtime.tunAddress],
                "mtu": tunMTU,
                "auto_route": true,
                "strict_route": false,
                // gvisor стабильнее на macOS с AWG, чем "system": с system трафик
                // деградировал через 15-20 секунд после handshake.
                "stack": "gvisor",
            ]],
            // `direct` нужен, чтобы правила пользователя могли писать
            // `"outbound": "direct"` для bypass-роутинга.
            "outbounds": [["type": "direct", "tag": "direct"]],
            "endpoints": [endpointDict(from: spec.config, runtime: runtime)],
            "route": route(from: spec.rules, runtime: runtime),
            "experimental": experimental(runtime: runtime),
        ]

        do {
            return try serialize(root)
        } catch {
            // Объект собран целиком нами из типизированных значений, поэтому сюда
            // можно попасть только ошибкой в этом файле.
            throw .configRenderFailed(detail: "\(error)")
        }
    }

    /// Токен управляющего API из уже собранного конфига.
    ///
    /// Нужен после подхвата: работающий backend знает свой секрет, а движок,
    /// переживший перезапуск, — нет. Поле знает только этот файл, поэтому чтение
    /// живёт здесь же, рядом с записью.
    public static func clashSecret(in config: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: config) as? [String: Any],
              let experimental = root["experimental"] as? [String: Any],
              let clash = experimental["clash_api"] as? [String: Any] else { return nil }
        return clash["secret"] as? String
    }

    /// Только секция `endpoints[]` — для отладочной утилиты `awgconfgen`.
    public static func endpointJSON(from config: AwgConfig, runtime: Runtime) throws -> Data {
        try serialize(endpointDict(from: config, runtime: runtime))
    }

    // MARK: - Составные части

    static func experimental(runtime: Runtime) -> [String: Any] {
        var clash: [String: Any] = ["external_controller": runtime.clashListen]
        if !runtime.clashSecret.isEmpty { clash["secret"] = runtime.clashSecret }
        return [
            "clash_api": clash,
            "cache_file": ["enabled": true, "path": runtime.cacheFilePath],
        ]
    }

    static func endpointDict(from config: AwgConfig, runtime: Runtime) -> [String: Any] {
        let iface = config.interface
        var endpoint: [String: Any] = [
            "type": "awg",
            "tag": runtime.endpointTag,
            "private_key": iface.privateKey,
            "address": iface.address,
            "useIntegratedTun": false,
        ]
        if let v = iface.mtu        { endpoint["mtu"] = v }
        if let v = iface.listenPort { endpoint["listen_port"] = v }
        if let v = iface.jc         { endpoint["jc"] = v }
        if let v = iface.jmin       { endpoint["jmin"] = v }
        if let v = iface.jmax       { endpoint["jmax"] = v }
        if let v = iface.s1         { endpoint["s1"] = v }
        if let v = iface.s2         { endpoint["s2"] = v }
        if let v = iface.s3         { endpoint["s3"] = v }
        if let v = iface.s4         { endpoint["s4"] = v }
        if let v = iface.h1         { endpoint["h1"] = v }
        if let v = iface.h2         { endpoint["h2"] = v }
        if let v = iface.h3         { endpoint["h3"] = v }
        if let v = iface.h4         { endpoint["h4"] = v }
        if let v = iface.i1         { endpoint["i1"] = v }
        if let v = iface.i2         { endpoint["i2"] = v }
        if let v = iface.i3         { endpoint["i3"] = v }
        if let v = iface.i4         { endpoint["i4"] = v }
        if let v = iface.i5         { endpoint["i5"] = v }
        // AmneziaWG 3.x. header_protection_key backend ждёт в base64 (в hex переводит
        // сам при сборке UAPI). Тайминги — строкой "N" или "min-max".
        if let v = iface.headerProtectionKey    { endpoint["header_protection_key"] = v }
        if let v = iface.contentPaddingAddition { endpoint["content_padding_addition"] = v.description }
        if let v = iface.rekeyAfterTime         { endpoint["rekey_after_time"] = v.description }
        if let v = iface.rekeyTimeout           { endpoint["rekey_timeout"] = v.description }
        if let v = iface.rejectAfterTime        { endpoint["reject_after_time"] = v.description }
        if let v = iface.keepaliveTimeout       { endpoint["keepalive_timeout"] = v.description }
        if let v = iface.maxHandshakeAttempts   { endpoint["max_handshake_attempts"] = v.description }

        endpoint["peers"] = config.peers.map { peer -> [String: Any] in
            var p: [String: Any] = [
                "address": peer.endpointHost,
                "port": peer.endpointPort,
                "public_key": peer.publicKey,
                "allowed_ips": peer.allowedIPs,
            ]
            if let psk = peer.presharedKey { p["preshared_key"] = psk }
            // Строкой: backend принимает и число, и "min-max".
            if let ka = peer.persistentKeepalive { p["persistent_keepalive_interval"] = ka.description }
            return p
        }
        return endpoint
    }

    /// Сервер `local` использует системный резолвер и НЕ имеет `detour`: sing-box 1.12
    /// ругается «detour to an empty direct outbound makes no sense», потому что
    /// `direct` там уже не outbound, а действие роутинга.
    static func defaultDNS(remote: String, runtime: Runtime) -> [String: Any] {
        [
            "servers": [
                ["type": "udp", "tag": "remote", "server": remote, "detour": runtime.endpointTag],
                ["type": "local", "tag": "local"],
            ],
            "rules": [],
            "final": "remote",
            "strategy": runtime.dnsStrategy,
        ]
    }

    /// Правила пользователя плюс то, без чего конфиг не работает:
    /// - `sniff` и `hijack-dns` в начале списка;
    /// - подмена зарезервированного имени `vpn` на реальный тег endpoint'а;
    /// - `default_domain_resolver` и `auto_detect_interface`, если не заданы.
    /// Секция `route` целиком — из типизированных правил.
    ///
    /// Пользовательского JSON здесь больше нет: собираем объект сами, значит
    /// ключа, которого мы не написали, в нём быть не может.
    static func route(from rules: RoutingRules, runtime: Runtime) -> [String: Any] {
        // Служебная пара впереди всего. `sniff` определяет протокол соединения (без
        // него не работают правила по домену для TLS/HTTP), `hijack-dns` заворачивает
        // DNS-запросы внутрь sing-box. Пользователю их не отключить и не переставить:
        // это не правила маршрутизации, а условие того, что остальные заработают.
        var out: [[String: Any]] = [
            ["action": "sniff"],
            ["protocol": "dns", "action": "hijack-dns"],
        ]

        for rule in rules.rules {
            var dict: [String: Any] = [:]
            for matcher in rule.matchers {
                switch matcher {
                case .privateAddress:          dict["ip_is_private"] = true
                case .domainSuffix(let v):     dict["domain_suffix"] = v
                case .domainKeyword(let v):    dict["domain_keyword"] = v
                case .domainExact(let v):      dict["domain"] = v
                case .ruleSet(let v):          dict["rule_set"] = v
                case .port(let v):             dict["port"] = v
                }
            }
            switch rule.decision {
            case .vpn:    dict["outbound"] = runtime.endpointTag
            case .direct: dict["outbound"] = "direct"
            case .reject: dict["action"] = "reject"
            }
            out.append(dict)
        }

        var route: [String: Any] = [
            "rules": out,
            "auto_detect_interface": true,
            // Имена внутри самого конфига (адреса наборов правил, хост пира)
            // резолвятся системным резолвером. Через DNS туннеля их резолвить
            // нечем: туннеля в этот момент ещё нет.
            "default_domain_resolver": ["server": "local"],
        ]
        switch rules.fallback {
        case .vpn:    route["final"] = runtime.endpointTag
        case .direct: route["final"] = "direct"
        case .reject: route["final"] = "direct"   // «отвергать всё» — не режим работы VPN
        }
        if !rules.ruleSets.isEmpty {
            route["rule_set"] = rules.ruleSets.map(ruleSetDict)
        }
        return route
    }

    /// Набор правил: три поля пользователя плюс постоянная часть.
    ///
    /// Формат берётся из расширения адреса, а не спрашивается: во всех настоящих
    /// файлах он совпадал с расширением, а лишний вопрос — это лишний способ
    /// ошибиться. `.srs` — скомпилированный набор, всё остальное — исходный текст.
    static func ruleSetDict(_ set: RoutingRules.RuleSet) -> [String: Any] {
        var dict: [String: Any] = [
            "type": "remote",
            "tag": set.tag,
            "format": set.url.hasSuffix(".srs") ? "binary" : "source",
            "url": set.url,
            "http_client": ["domain_resolver": ["server": "local"]],
        ]
        if set.updateIntervalDays > 0 {
            dict["update_interval"] = "\(set.updateIntervalDays)d"
        }
        return dict
    }

    private static func serialize(_ obj: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: obj,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }
}
