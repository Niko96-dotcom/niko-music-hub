// swift-tools-version: 6.0

import PackageDescription

// Every target builds with warnings as errors, in every build: `swift build`,
// `swift test`, ./script/ci.sh (all its modes) and the app bundle. Clean-build
// warnings were cleared by hand twice (77d2d6d, 2e79a4f) and came back, and an
// unused non-discardable result (a refused save) is only a warning otherwise.
// InvariantGuardTests fails when a target leaves this out.
// The flag cannot promote a warning Swift downgraded itself (a call into isolation
// inferred from a @preconcurrency protocol such as SwiftUI's View): ./script/ci.sh
// fails on those through a clean build.
let strictSwiftSettings: [SwiftSetting] = [
    .unsafeFlags(["-warnings-as-errors"])
]

let package = Package(
    name: "NikoMusicHub",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .library(
            name: "NikoMusicCore",
            targets: ["NikoMusicCore"]
        ),
        .library(
            name: "NikoMusicHubKit",
            targets: ["NikoMusicHubKit"]
        ),
        .library(
            name: "AppUpdates",
            targets: ["AppUpdates"]
        ),
        .executable(
            name: "NikoMusicHub",
            targets: ["NikoMusicHub"]
        )
    ],
    dependencies: [
        // Pinned exactly: the appcast enclosure signature contract depends on the
        // signing tools shipped alongside this exact framework build.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0")
    ],
    targets: [
        .target(
            name: "NikoMusicCore",
            swiftSettings: strictSwiftSettings,
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        // The shell kit, the Project Vault runtime and every feature, one subfolder per former
        // module. No Sparkle here: only AppUpdates links it.
        .target(
            name: "NikoMusicHubKit",
            dependencies: ["NikoMusicCore"],
            swiftSettings: strictSwiftSettings
        ),
        .target(
            name: "AppUpdates",
            dependencies: [
                "NikoMusicHubKit",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            swiftSettings: strictSwiftSettings
        ),
        .executableTarget(
            name: "NikoMusicHub",
            dependencies: [
                "NikoMusicCore",
                "NikoMusicHubKit",
                "AppUpdates"
            ],
            swiftSettings: strictSwiftSettings
        ),
        // Helpers the test targets share (fixtures, fakes, waits). Not products: only test
        // targets depend on them. CoreTestSupport needs only NikoMusicCore; HubTestSupport
        // adds NikoMusicHubKit.
        .target(
            name: "CoreTestSupport",
            dependencies: ["NikoMusicCore"],
            path: "Tests/CoreTestSupport",
            swiftSettings: strictSwiftSettings
        ),
        .target(
            name: "HubTestSupport",
            dependencies: ["CoreTestSupport", "NikoMusicHubKit", "NikoMusicCore"],
            path: "Tests/HubTestSupport",
            swiftSettings: strictSwiftSettings
        ),
        .testTarget(
            name: "AppUpdatesTests",
            dependencies: ["AppUpdates", "NikoMusicHubKit"],
            swiftSettings: strictSwiftSettings
        ),
        .testTarget(
            name: "NikoMusicCoreTests",
            dependencies: ["NikoMusicCore", "CoreTestSupport"],
            swiftSettings: strictSwiftSettings
        ),
        // The tests of NikoMusicHubKit, one subfolder per former test target.
        .testTarget(
            name: "NikoMusicHubKitTests",
            dependencies: ["NikoMusicHubKit", "NikoMusicCore", "CoreTestSupport", "HubTestSupport"],
            resources: [
                .process("FeatureStemSeparationTests/Fixtures")
            ],
            swiftSettings: strictSwiftSettings
        )
    ]
)
