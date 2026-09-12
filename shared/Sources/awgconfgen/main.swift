import Foundation
import AwgDomain
import AwgConfig

// Отладочная утилита: собирает ровно тот конфиг, который собрал бы движок.
//
//   awgconfgen <file.conf>                       → полный JSON-конфиг amnezia-box
//   awgconfgen --endpoint-only <file.conf>       → только объект endpoint
//   awgconfgen --rules <rules.json> <file.conf>  → полный конфиг с правилами пользователя
//
//   swift run awgconfgen tests/conf-samples/example.conf > /tmp/cfg.json
//   backend/amnezia-box check -c /tmp/cfg.json
//
// Пути и секреты подставляются отладочные: настоящие знает только движок, и
// узнавать их у него утилите незачем.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("awgconfgen: \(message)\n".utf8))
    exit(1)
}

func usage() -> Never {
    FileHandle.standardError.write(Data(
        "usage: awgconfgen [--endpoint-only] [--rules <rules.json>] <file.conf>\n".utf8))
    exit(2)
}

var args = Array(CommandLine.arguments.dropFirst())
var endpointOnly = false
var rulesPath: String?

if let i = args.firstIndex(of: "--endpoint-only") {
    endpointOnly = true
    args.remove(at: i)
}
if let i = args.firstIndex(of: "--rules") {
    args.remove(at: i)
    guard i < args.count else { usage() }
    rulesPath = args.remove(at: i)
}
guard args.count == 1 else { usage() }

let confPath = args[0]
guard let confText = try? String(contentsOfFile: confPath, encoding: .utf8) else {
    fail("cannot read \(confPath)")
}

let parsed: ParsedConfig
do {
    parsed = try AwgConfigParser.parse(confText)
} catch {
    fail("parse \(confPath): \(error)")
}
for warning in parsed.warnings {
    FileHandle.standardError.write(Data("warning: \(warning)\n".utf8))
}

var rules = RoutingRules.empty
if let rulesPath {
    guard let text = try? String(contentsOfFile: rulesPath, encoding: .utf8) else {
        fail("cannot read \(rulesPath)")
    }
    // Утилита принимает и старый формат: ей скармливают файлы из репозитория и
    // из домашнего каталога, а они пока в нём.
    if let typed = try? JSONDecoder().decode(RoutingRules.self, from: Data(text.utf8)) {
        rules = typed
    } else {
        let imported = LegacyRulesImport.convert(text)
        for warning in imported.warnings {
            FileHandle.standardError.write(Data("warning: \(warning)\n".utf8))
        }
        rules = imported.rules
    }
}

let runtime = SingBoxConfig.Runtime(
    cacheFilePath: "/tmp/awgconfgen-cache.db",
    clashListen: "127.0.0.1:9090",
    clashSecret: "debug-secret"
)

let spec = TunnelSpec(profileID: UUID(),
                      profileName: (confPath as NSString).lastPathComponent,
                      config: parsed.config,
                      rules: rules)

do {
    let json = endpointOnly
        ? try SingBoxConfig.endpointJSON(from: parsed.config, runtime: runtime)
        : try SingBoxConfig.render(spec: spec, runtime: runtime)
    FileHandle.standardOutput.write(json)
    FileHandle.standardOutput.write(Data("\n".utf8))
} catch {
    fail("render: \(error)")
}
