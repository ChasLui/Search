// swift-tools-version: 6.0
import Foundation
import PackageDescription

let skipDevTools = ProcessInfo.processInfo.environment["SEARCH_SKIP_DEVTOOLS"] == "1"

var products: [Product] = [
    .executable(name: "Search", targets: ["Search"]),
]
if !skipDevTools {
    // Developer tools packages: downloaded on request, never in the
    // app (build.sh devtools, DevToolsPackages.swift).
    products += [
        .library(name: "DevToolsLite", type: .dynamic, targets: ["DevToolsLite"]),
        .library(name: "DevToolsFull", type: .dynamic, targets: ["DevToolsFull"]),
    ]
}

var targets: [Target] = [
    // What Search and a developer tools package say to each other.
    .target(
        name: "SearchPluginAPI",
        path: "Sources/SearchPluginAPI",
        swiftSettings: [.swiftLanguageMode(.v5)]
    ),
]
if !skipDevTools {
    targets += [
        .target(
            name: "DevToolsLite",
            dependencies: ["SearchPluginAPI"],
            path: "Sources/DevToolsLite",
            // What build.sh puts in the feed for it, not code.
            exclude: ["package.json"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Developer Tools Full: the Chrome-style panels. Its Lighthouse,
        // Recorder and device toolbar are Lite's, the same sources compiled
        // into each (Sources/DevToolsShared, linked in as Shared/).
        .target(
            name: "DevToolsFull",
            dependencies: ["SearchPluginAPI"],
            path: "Sources/DevToolsFull",
            exclude: ["package.json"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DevToolsFullUnitTests",
            dependencies: ["DevToolsFull"],
            path: "Tests/DevToolsFullUnitTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
}
targets += [
    .target(
        name: "CSRP",
        path: "Sources/CSRP",
        cSettings: [.unsafeFlags(["-O2"])]
    ),
    .executableTarget(
        name: "Search",
        dependencies: ["SearchPluginAPI", "CSRP"],
        path: "Sources/Search",
        resources: [.process("Resources")],
        // Same reasoning as the canvas app next door: the whole interface is
        // main-thread by nature, and Swift 6's strict isolation buys nothing
        // here but ceremony.
        swiftSettings: [.swiftLanguageMode(.v5)]
    ),
    // Test-only: keeps every window the unit tests make off the screen.
    .target(
        name: "NoWindows",
        path: "Tests/NoWindows",
        linkerSettings: [.linkedFramework("AppKit")]
    ),
    .testTarget(
        name: "SearchTests",
        dependencies: ["Search", "NoWindows"],
        path: "Tests/SearchTests",
        swiftSettings: [.swiftLanguageMode(.v5)]
    ),
]

let package = Package(
    name: "Search",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
