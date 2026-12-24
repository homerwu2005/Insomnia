// swift-tools-version: 6.2
import PackageDescription

// Default bundle version for local builds. scripts/build-app.sh writes these
// into the built Info.plist, overridden by a `v<version>` git tag or the
// INSOMNIA_VERSION / INSOMNIA_BUILD_NUMBER environment variables.
let insomniaMarketingVersion = "0.2.0"
let insomniaBuildNumber = 2

let package = Package(
    name: "Insomnia",
    platforms: [
        .macOS(.v26),
    ],
    targets: [
        .executableTarget(
            name: "Insomnia",
            path: "Sources/Insomnia",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        // Test-only C target. Its constructor points INSOMNIA_HOME at a temp
        // directory when the test bundle loads, before any test can log.
        .target(
            name: "InsomniaTestHome",
            path: "Tests/InsomniaTestHome"
        ),
        .testTarget(
            name: "InsomniaTests",
            dependencies: ["Insomnia", "InsomniaTestHome"],
            path: "Tests/InsomniaTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                // With Command Line Tools active, SwiftPM adds a framework
                // search path from the CLT layout that is not present on
                // this Mac. ld's warning is harmless and names only the
                // search path, not a missing framework. Keep it out of the
                // test build output without hiding compile diagnostics.
                .unsafeFlags(["-Xlinker", "-w"]),
            ]
        ),
    ]
)
