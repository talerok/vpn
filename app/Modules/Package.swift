// swift-tools-version: 6.0
import PackageDescription

// Слои приложения как отдельные таргеты — чтобы направление зависимостей проверял
// компилятор, а не соглашение о папках.
//
//   AwgPresentation ──► AwgDomain ◄── AwgInfrastructure
//
// AwgPresentation НЕ зависит от AwgInfrastructure: попытка дёрнуть Keychain, сокет
// или путь на диске из вью не соберётся. Обратное тоже верно — инфраструктура не
// видит UI-store'ов.
//
// Режим языка задан явно и совпадает с тем, что стоит в Xcode-проекте. Раньше
// SwiftPM собирал эти же исходники по правилам Swift 5, а приложение — по правилам
// Swift 6: тесты проходили в одном режиме, продукт собирался в другом, и разъезд
// обнаружился бы только на той ошибке, которую строгая проверка как раз и ловит.
let package = Package(
    name: "AwgApp",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AwgInfrastructure", targets: ["AwgInfrastructure"]),
        .library(name: "AwgPresentation", targets: ["AwgPresentation"]),
        .library(name: "AwgComposition", targets: ["AwgComposition"]),
    ],
    dependencies: [
        .package(path: "../../shared")
    ],
    targets: [
        .target(
            name: "AwgInfrastructure",
            dependencies: [
                .product(name: "AwgDomain", package: "shared"),
                .product(name: "AwgConfig", package: "shared"),
                .product(name: "AwgProtocol", package: "shared"),
            ],
            path: "Sources/AwgInfrastructure",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AwgComposition",
            dependencies: [
                "AwgInfrastructure",
                "AwgPresentation",
                .product(name: "AwgDomain", package: "shared"),
                .product(name: "AwgConfig", package: "shared"),
            ],
            path: "Sources/AwgComposition",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "AwgAppTests",
            dependencies: ["AwgInfrastructure", "AwgPresentation", "AwgComposition",
                           .product(name: "AwgProtocol", package: "shared")],
            path: "Tests/AwgAppTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AwgPresentation",
            // Намеренно только домен.
            dependencies: [.product(name: "AwgDomain", package: "shared")],
            path: "Sources/AwgPresentation",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
