// swift-tools-version: 6.0
import PackageDescription

// Движок собирает конфиг backend'а сам, поэтому линкует и домен, и адаптер конфигов,
// и контракт. Приложение присылает профиль и правила — не готовый JSON.
//
// Логика живёт в библиотеке, а исполняемый файл — одна строка: так её покрывают
// тесты. Раньше движок был единым исполняемым таргетом с глобальными путями и
// синглтоном логгера, и проверить его можно было только установив в систему.
//
// Зависимостей, кроме собственного `shared`, нет и быть не должно: это демон,
// работающий от root, и каждая внешняя библиотека здесь — часть цепочки поставки.
let package = Package(
    name: "awgroute-engine",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(path: "../shared")
    ],
    targets: [
        .target(
            name: "AwgEngineCore",
            dependencies: [
                .product(name: "AwgDomain", package: "shared"),
                .product(name: "AwgConfig", package: "shared"),
                .product(name: "AwgProtocol", package: "shared"),
            ],
            path: "Sources/AwgEngineCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "awgroute-engine",
            dependencies: ["AwgEngineCore"],
            path: "Sources/awgroute-engine",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Стенд: настоящий демон обычным пользователем на временном сокете, с
        // подставным backend'ом. Никогда не устанавливается и от root не работает.
        .executableTarget(
            name: "awgroute-stand",
            dependencies: [
                "AwgEngineCore",
                .product(name: "AwgDomain", package: "shared"),
                .product(name: "AwgConfig", package: "shared"),
                .product(name: "AwgProtocol", package: "shared"),
            ],
            path: "Sources/awgroute-stand",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "stand-fake-backend",
            path: "Sources/stand-fake-backend",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AwgEngineCoreTests",
            dependencies: ["AwgEngineCore"],
            path: "Tests/AwgEngineCoreTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
