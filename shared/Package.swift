// swift-tools-version: 6.0
import PackageDescription

// Слои и направление зависимостей:
//
//   AwgDomain   — сущности, порты, сценарии. Ни от чего не зависит.
//        ▲
//        ├── AwgProtocol — контракт приложение ⇄ движок. Говорит типами домена,
//        │                 поэтому обе стороны понимают одно и то же одинаково.
//        └── AwgConfig   — адаптер конфигов: .conf → сущность, сущность → JSON
//                          backend'а, проверка правил пользователя.
//
//   awgconfgen  — CLI поверх всего, для отладки без GUI.
//
// Движок линкует все три: конфиг для процесса, работающего от root, собирает он.
// Приложение линкует их же и добавляет свои адаптеры — Keychain, файлы, сокет.
// Стрелки всегда указывают внутрь, на домен.
//
// Swift 6 с полной проверкой конкурентности: демон переживает сон, смену сети и
// перезапуск приложения, и гонка в нём стоит дороже, чем неудобство компилятора.
let package = Package(
    name: "AwgRouteShared",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AwgDomain", targets: ["AwgDomain"]),
        .library(name: "AwgProtocol", targets: ["AwgProtocol"]),
        .library(name: "AwgConfig", targets: ["AwgConfig"]),
        .executable(name: "awgconfgen", targets: ["awgconfgen"]),
    ],
    targets: [
        .target(
            name: "AwgDomain",
            path: "Sources/AwgDomain",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AwgProtocol",
            dependencies: ["AwgDomain"],
            path: "Sources/AwgProtocol",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AwgConfig",
            dependencies: ["AwgDomain"],
            path: "Sources/AwgConfig",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
                .executableTarget(
            name: "awgconfgen",
            dependencies: ["AwgDomain", "AwgConfig"],
            path: "Sources/awgconfgen",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AwgDomainTests",
            dependencies: ["AwgDomain"],
            path: "Tests/AwgDomainTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AwgProtocolTests",
            dependencies: ["AwgDomain", "AwgProtocol"],
            path: "Tests/AwgProtocolTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AwgConfigTests",
            dependencies: ["AwgDomain", "AwgConfig", "AwgProtocol"],
            path: "Tests/AwgConfigTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
