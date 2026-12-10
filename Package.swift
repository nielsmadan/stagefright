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
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "StagefrightCore", dependencies: ["CSQLite"]),
        .target(name: "StagefrightBroker", dependencies: ["StagefrightCore"]),
        .target(name: "StagefrightClient", dependencies: ["StagefrightCore"]),
        .executableTarget(
            name: "StagefrightApp",
            dependencies: [
                "StagefrightCore", "StagefrightBroker",
                .product(name: "Camlock", package: "camlock"),
                .product(name: "Flyrail", package: "flyrail"),
                .product(name: "ShortcutKit", package: "ShortcutKit"),
                .product(name: "ShortcutKitGlobal", package: "ShortcutKit"),
            ],
            resources: [.process("Resources")]
        ),
        .executableTarget(name: "stagefright", dependencies: ["StagefrightClient"]),
        .testTarget(name: "StagefrightCoreTests", dependencies: ["StagefrightCore"]),
        .testTarget(name: "StagefrightBrokerTests", dependencies: ["StagefrightCore", "StagefrightBroker"]),
        .testTarget(name: "StagefrightClientTests", dependencies: ["StagefrightCore", "StagefrightClient"]),
        .testTarget(name: "StagefrightAppTests", dependencies: [
            "StagefrightApp", "StagefrightCore", "StagefrightBroker", .product(name: "Camlock", package: "camlock"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
