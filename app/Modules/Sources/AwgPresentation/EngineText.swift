import Foundation
import AwgDomain

/// Единственное место, где типы превращаются в текст для человека.
///
/// Домен возвращает `EngineFault`, `SpecRejection`, `ConfigWarning` — типы без
/// единой готовой фразы. Раньше текст был зашит прямо в сущности и в парсер,
/// вперемешку на двух языках, и локализация упёрлась бы в необходимость переводить
/// домен. Здесь же перевод — это правка одного файла.
public enum EngineText {

    public static func describe(_ fault: EngineFault) -> String {
        switch fault {
        case .protocolMismatch(let engine, let client):
            "The engine speaks protocol v\(engine) while this app speaks v\(client). Reinstall the engine."
        case .malformedRequest(let detail):
            "The engine could not read the request: \(detail)"
        case .specRejected(let reason):
            describe(reason)
        case .nothingToClaim:
            "There is no adopted tunnel to claim."
        case .doesNotMatchRunningTunnel:
            "The running tunnel was not built from this profile, so it was left alone."
        case .backendMissing(let path):
            "The backend binary is missing at \(path). Reinstall the engine."
        case .backendRejectedConfig(let detail):
            "The backend rejected the configuration: \(detail)"
        case .backendSpawnFailed(_, let detail):
            "The backend could not be started: \(detail)"
        case .backendExited(let status, let lastLog):
            lastLog.map { "The backend stopped: \($0)" }
                ?? "The backend stopped unexpectedly (status \(status))."
        case .dnsOverrideFailed(let detail):
            "System DNS could not be changed: \(detail)"
        case .engineInternal(let detail):
            detail
        }
    }

    public static func describe(_ rejection: SpecRejection) -> String {
        switch rejection {
        case .tooManyRules(let count, let limit):
            "Too many rules: \(count), the limit is \(limit)."
        case .tooManyRuleSets(let count, let limit):
            "Too many rule sets: \(count), the limit is \(limit)."
        case .ruleWithoutMatchers(let index):
            "Rule #\(index + 1) has no conditions — it would match everything."
        case .tooManyValues(let index, let count, let limit):
            "Rule #\(index + 1) has \(count) values, the limit is \(limit)."
        case .invalidValue(let index, let value):
            "Rule #\(index + 1) contains a value that cannot be used: \"\(value)\"."
        case .unknownRuleSet(let tag):
            "A rule refers to the rule set \"\(tag)\", which is not declared below."
        case .invalidRuleSetTag(let tag):
            "\"\(tag)\" is not a usable rule-set name: letters, digits, - and _ only."
        case .invalidRuleSetURL(let tag, let url):
            "The rule set \"\(tag)\" needs an https address; \"\(url)\" is not one. "
            + "Over plain http anyone on the way can decide what bypasses the tunnel."
        case .duplicateRuleSetTag(let tag):
            "Two rule sets are both named \"\(tag)\"."
        case .configRenderFailed(let detail):
            "The engine could not build the backend configuration: \(detail)"
        case .emptyPeerList:
            "The profile has no peers."
        case .missingPrivateKey:
            "The profile has no private key."
        case .invalidEndpoint(let detail):
            "The peer endpoint is not usable: \(detail)"
        }
    }

    public static func describe(_ error: EngineError) -> String {
        switch error {
        case .notInstalled:                  "The engine is not installed."
        case .unreachable(let detail):       "The engine is not responding: \(detail)"
        case .malformedResponse(let detail): "The engine sent something unexpected: \(detail)"
        case .rejected(let fault):           describe(fault)
        }
    }

    public static func describe(_ error: SpecBuildError) -> String {
        switch error {
        case .privateKeyMissing(let profile):
            "The private key for \"\(profile)\" is missing from the Keychain. Re-import the profile."
        case .presharedKeyMissing(let profile, let index):
            "The preshared key for peer \(index + 1) of \"\(profile)\" is missing from the Keychain."
        case .secretStoreUnavailable(let detail):
            "The Keychain is not available: \(detail)"
        case .rulesRejected(let reason):
            describe(reason)
        }
    }

    public static func describe(_ failure: TunnelCommandFailure) -> String {
        switch failure {
        case .noActiveProfile:            "Select a profile first."
        case .cannotBuildSpec(let error): describe(error)
        case .engine(let error):          describe(error)
        }
    }

    public static func describe(_ error: EngineInstallError) -> String {
        switch error {
        case .missingBundledResource(let name):
            "The app bundle is incomplete: \(name) is missing."
        case .cancelledByUser:
            "Cancelled."
        case .privilegedCommandFailed(let detail):
            detail
        case .engineDidNotStart:
            "The engine was installed but did not start."
        }
    }

    public static func describe(_ error: RulesSaveError) -> String {
        switch error {
        case .rejected(let reason):     describe(reason)
        case .cannotWrite(let detail):  "Rules could not be saved: \(detail)"
        }
    }

    public static func describe(_ warning: ConfigWarning) -> String {
        switch warning {
        case .unsupportedParameter(let key, let value):
            "\(key) = \(value) was ignored: the backend does not support it."
        case .unknownKey(let section, let key):
            "Unknown key \"\(key)\" in [\(section == .interface ? "Interface" : "Peer")] was ignored."
        case .rangeCollapsed(let key, let raw, let used):
            "\(key) = \(raw) is a range, but the backend expects a single value here — using \(used)."
        case .unknownObfuscationTag(let key, let tag, let supported):
            "\(key) uses an unknown tag <\(tag)>; the backend will refuse it. "
            + "Supported: \(supported.joined(separator: ", "))."
        case .headerProtectionNeedsLargerS(let offending, let minimum):
            "HeaderProtectionKey requires S1-S4 of at least \(minimum), but "
            + offending.map { "\($0.name) = \($0.value)" }.joined(separator: ", ")
            + " — the backend will refuse to start."
        }
    }

    // MARK: - Состояние туннеля

    public static func label(_ phase: TunnelPhase) -> String {
        switch phase {
        case .down:                     "Not connected"
        case .activating(let attempt):  attempt > 1 ? "Connecting… (attempt \(attempt))" : "Connecting…"
        case .up(let pid, _):           "Connected (pid \(pid))"
        case .deactivating:             "Disconnecting…"
        case .failed(let fault, let retryAt):
            retryAt == nil
                ? describe(fault)
                : "\(describe(fault)) Retrying…"
        }
    }

    public static func label(_ link: EngineLink) -> String {
        switch link {
        case .unknown:      "Connecting to the engine…"
        case .connected:    "Connected"
        case .unavailable:  "Tunnel state unknown"
        case .notInstalled: "Engine not installed"
        }
    }

    public static func hint(_ link: EngineLink) -> String {
        switch link {
        case .unknown:      "Talking to the engine…"
        case .connected:    ""
        case .unavailable:  "The engine is not responding — see Settings"
        case .notInstalled: "Install the engine in Settings to use the tunnel"
        }
    }

    public static func label(_ health: EngineHealth) -> String {
        switch health {
        case .notInstalled:  "Not installed"
        case .unreachable:   "Not responding"
        case .running:       "Running"
        case .outdated:      "Update available"
        case .incompatible:  "Version mismatch"
        }
    }

    public static func detail(_ health: EngineHealth) -> String? {
        switch health {
        case .notInstalled:
            nil
        case .unreachable(let error):
            describe(error)
        case .running(let info):
            describe(info)
        case .outdated(let info):
            // Отставший демон может не ответить вовсе: у v3 была другая граница
            // сообщения, и на запрос v4 он просто молчит.
            info.map(describe) ?? "the installed engine differs from the one in this app"
        case .incompatible(let engine, let app):
            describe(.protocolMismatch(engine: engine, client: app))
        }
    }

    private static func describe(_ info: EngineInfo) -> String {
        "pid \(info.pid) · up \(duration(info.uptime)) · protocol v\(info.protocolVersion)"
        + (info.backendVersion.map { " · \($0)" } ?? "")
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let days = total / 86_400, hours = (total % 86_400) / 3_600, minutes = (total % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }
}
