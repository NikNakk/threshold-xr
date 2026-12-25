// swift-tools-version: 6.0

import Foundation
import PackageDescription

// Threshold Home builds against SwiftXR. During development it uses the local
// SwiftXR checkout (SWIFTXR_PATH, default ~/Code/SwiftXR beside this
// repository's usual parent), because it relies on SwiftXR changes developed
// alongside it; otherwise it uses SwiftXR's development branch on GitHub.
// Threshold XR itself does not depend on SwiftXR.
let desktopOnly = Context.environment["THRESHOLD_DESKTOP_ONLY"] == "1"
let parent = URL(fileURLWithPath: Context.packageDirectory).deletingLastPathComponent()
let sibling = parent.appendingPathComponent("SwiftXR")
let localSwiftXR = Context.environment["SWIFTXR_PATH"]
    ?? (FileManager.default.fileExists(atPath: sibling.appendingPathComponent("Package.swift").path)
        ? sibling.path : parent.appendingPathComponent("Code/SwiftXR").path)
let swiftXR: Package.Dependency = FileManager.default.fileExists(atPath: localSwiftXR + "/Package.swift")
    ? .package(path: localSwiftXR)
    : .package(url: "https://github.com/NikNakk/SwiftXR.git", branch: "swiftxr-video-player-poc")

// The local shared reprojection engine is opt-in for Threshold Home development.
let depthCorePath = desktopOnly ? nil : Context.environment["THRESHOLD_DEPTH_CORE_PATH"]
let depthCorePackages: [Package.Dependency] = depthCorePath.map {
    [.package(name: "ThresholdDepthReprojection", path: $0)]
} ?? []
let depthCoreProducts: [Target.Dependency] = depthCorePath == nil ? [] : [
    .product(name: "DepthReprojectionCore", package: "ThresholdDepthReprojection"),
]

// Threshold Home links the Khronos OpenXR loader installed in /usr/local/lib.
let openXRLoaderLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-L/usr/local/lib",
        "-Xlinker", "-rpath",
        "-Xlinker", "/usr/local/lib",
    ], .when(platforms: [.macOS]))
]

let desktopProducts: [Product] = [
    .library(name: "ThresholdCore", targets: ["ThresholdCore"]),
    .executable(name: "threshold-xr", targets: ["ThresholdXR"]),
    .executable(name: "threshold-xr-service", targets: ["ThresholdXRService"]),
]

let desktopTargets: [Target] = [
    .target(
        name: "ThresholdCore",
        dependencies: ["CThresholdArchive", "CThresholdAudio"],
        resources: [.copy("Resources/SteamBridge"), .copy("Resources/WineKit"), .copy("Resources/PackageManager"),
                    .copy("Resources/GameRecipes"), .copy("Resources/VRGames"),
                    .copy("Resources/SteamVersions")],
        linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreAudio")]
    ),
    .target(name: "CThresholdAudio"),
    .target(name: "CThresholdArchive", linkerSettings: [.linkedLibrary("archive")]),
    .executableTarget(name: "ThresholdXR", dependencies: ["ThresholdCore"]),
    .executableTarget(name: "ThresholdXRService", dependencies: ["ThresholdCore"],
                      resources: [.copy("Resources/OpenXRSmoke.m"), .copy("Resources/Regression")]),
    .testTarget(name: "ThresholdCoreTests", dependencies: ["ThresholdCore"]),
]

let homeTargets: [Target] = [
    // MARK: Threshold Home (ThresholdHome/, imported from SwiftXR Shell)

    .target(
        name: "CVizBridge",
        path: "ThresholdHome/Sources/CVizBridge",
        linkerSettings: [.linkedFramework("IOSurface"), .linkedLibrary("bsm")]
    ),
    .executableTarget(
        name: "SwiftXRShell",
        dependencies: [
            "CVizBridge",
            "ThresholdCore",
            .product(name: "SwiftXR", package: "SwiftXR"),
        ] + depthCoreProducts,
        path: "ThresholdHome/Sources/SwiftXRShell",
        linkerSettings: openXRLoaderLinkerSettings + [
            .linkedFramework("ApplicationServices"),
            .linkedFramework("AVFoundation"),
            .linkedFramework("AVFAudio"),
            .linkedFramework("AudioToolbox"),
            .linkedFramework("CoreAudio"),
            .linkedFramework("CoreMedia"),
            .linkedFramework("CoreVideo"),
            .linkedFramework("GameController"),
            .linkedFramework("Network"),
            .linkedFramework("QuartzCore"),
            .linkedFramework("ScreenCaptureKit"),
            .linkedFramework("WebKit"),
        ]
    ),
    .testTarget(
        name: "SwiftXRShellTests",
        dependencies: ["SwiftXRShell", "ThresholdCore"],
        path: "ThresholdHome/Tests/SwiftXRShellTests",
        linkerSettings: openXRLoaderLinkerSettings
    ),
]

let package = Package(
    name: "ThresholdXR",
    platforms: [.macOS(depthCorePath == nil ? .v14 : .v15)],
    products: desktopProducts + (desktopOnly ? [] : [
        .executable(name: "swiftxr-shell", targets: ["SwiftXRShell"]),
    ]),
    dependencies: desktopOnly ? [] : [swiftXR] + depthCorePackages,
    targets: desktopTargets + (desktopOnly ? [] : homeTargets)
)
