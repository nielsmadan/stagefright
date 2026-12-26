// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Stagefright",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StagefrightCore", targets: ["StagefrightCore"]),
        .executable(name: "StagefrightApp", targets: ["StagefrightApp"]),
        .executable(name: "stagefright", targets: ["stagefright"]),
    ],
    dependencies: [
        .package(url: "https://github.com/nielsmadan/camlock", exact: "0.1.1"),
        .package(url: "https://github.com/nielsmadan/flyrail", exact: "0.2.1"),
        .package(url: "https://github.com/nielsmadan/ShortcutKit", exact: "0.9.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .systemLibrary(name: "CRemovefile"),
        .target(name: "CStagefrightTerminal"),
        .target(name: "StagefrightCore", dependencies: ["CSQLite", "CStagefrightTerminal"]),
        .target(name: "StagefrightBroker", dependencies: ["StagefrightCore", "CRemovefile"]),
        .target(name: "StagefrightClient", dependencies: ["StagefrightCore"]),
        .executableTarget(
            name: "StagefrightApp",
            dependencies: [
                "StagefrightCore", "StagefrightBroker",
                .product(name: "Camlock", package: "camlock"),
                .product(name: "Flyrail", package: "flyrail"),
                .product(name: "ShortcutKit", package: "ShortcutKit"),
                .product(name: "ShortcutKitGlobal", package: "ShortcutKit"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            resources: [.process("Resources")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(name: "stagefright", dependencies: ["StagefrightClient", "CStagefrightTerminal"]),
        .testTarget(name: "StagefrightCoreTests", dependencies: ["StagefrightCore"]),
        .testTarget(name: "StagefrightBrokerTests", dependencies: ["StagefrightCore", "StagefrightBroker", "CStagefrightTerminal"]),
        .testTarget(name: "StagefrightClientTests", dependencies: ["StagefrightCore", "StagefrightClient"]),
        .testTarget(name: "StagefrightAppTests", dependencies: [
            "StagefrightApp", "StagefrightCore", "StagefrightBroker", .product(name: "Camlock", package: "camlock"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
