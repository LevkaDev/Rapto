// swift-tools-version: 6.2
import PackageDescription

// Match the Xcode targets' Swift 5 language mode and concurrency settings.
let settings: [SwiftSetting] = [
    .enableUpcomingFeature("DisableOutwardActorInference"),
    .enableUpcomingFeature("InferSendableFromCaptures"),
    .enableUpcomingFeature("GlobalActorIsolatedTypesUsability"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "RaptoChecks",
    platforms: [.macOS(.v26)],
    targets: [
        // SwiftPM links the executable module into the test runner without
        // calling RaptoMain.main(). The CLI has its own entry point.
        .executableTarget(
            name: "Rapto",
            path: "Rapto",
            exclude: ["Assets.xcassets", "CLI", "Info.plist", "Rapto.entitlements", "Rapto.sdef", "Resources"],
            swiftSettings: settings + [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "RaptoTests",
            dependencies: ["Rapto"],
            path: "RaptoTests",
            swiftSettings: settings + [.define("RAPTO_HEADLESS_TESTS")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
