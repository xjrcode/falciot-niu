// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "FalciotNiu",
    // macOS 26 so the binary is linked as a macOS 26 app (Liquid Glass, current AppKit behaviour).
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/xjrcode/falciot-core.git", from: "0.3.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        // Automatic updates (MECHANICS.md, "Updates"). An exact release: the framework embedded in the app and the
        // signing tool the release workflow uses both come from this one binary artifact.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")
    ],
    targets: [
        .target(name: "NiuDuck"),
        // sqlite3_db_config is variadic (Swift can't call it): the SQLite driver's hardening goes through this.
        .target(name: "NiuSQLiteShim", path: "Sources/NiuSQLiteShim", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(
            name: "Niu",
            dependencies: [
                .product(name: "FalciotUI", package: "falciot-core"),
                .product(name: "FalciotOpenAPI", package: "falciot-core"),
                .product(name: "FalciotDates", package: "falciot-core"),
                .product(name: "FalciotBusinessCentral", package: "falciot-core"),
                "Yams", "NiuDuck", "NiuSQLiteShim", .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/Niu",
            swiftSettings: [.swiftLanguageMode(.v6),
                            // Approachable Concurrency (the upcoming features Xcode's setting turns on in Swift 6 mode).
                            .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                            .enableUpcomingFeature("InferIsolatedConformances"),
                            .unsafeFlags(["-Osize"], .when(configuration: .release))],
            // Sparkle.framework is embedded in Niu.app/Contents/Frameworks by build-app.sh.
            linkerSettings: [.linkedLibrary("sqlite3"),
                             .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        )
    ]
)
