// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "FalciotNiu",
    // macOS 26 so the binary is linked as a macOS 26 app (Liquid Glass, current AppKit behaviour).
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0")
    ],
    targets: [
        // sqlite3_db_config is variadic (Swift can't call it): the SQLite driver's hardening goes through this.
        .target(name: "NiuSQLiteShim", path: "Sources/NiuSQLiteShim", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(
            name: "Niu",
            dependencies: ["Yams", "NiuSQLiteShim"],
            path: "Sources/Niu",
            swiftSettings: [.swiftLanguageMode(.v6),
                            // Approachable Concurrency (the upcoming features Xcode's setting turns on in Swift 6 mode).
                            .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                            .enableUpcomingFeature("InferIsolatedConformances"),
                            .unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
