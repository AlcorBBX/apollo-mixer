// swift-tools-version: 6.0

import Foundation
import PackageDescription

var products: [Product] = [
    .executable(name: "ApolloMixer", targets: ["ApolloMixer"]),
    .executable(name: "apollo-mcp", targets: ["apollo-mcp"]),
    .library(name: "ApolloMixerKit", targets: ["ApolloMixerKit"]),
]

var targets: [Target] = [
    // Constants shared with the loopback HAL driver (Driver/), plus atomics for the audio threads.
    .target(
        name: "CApolloLoopback",
        path: "Sources/CApolloLoopback"
    ),
    // VST3 and CLAP plugins behind a C API; the plugin API headers are in vendor/.
    .target(
        name: "CPluginHost",
        path: "Sources/CPluginHost",
        exclude: ["vendor"],
        cxxSettings: [.headerSearchPath("vendor/vst3"), .headerSearchPath("vendor/clap")]
    ),
    .target(
        name: "ApolloMixerKit",
        dependencies: ["CApolloLoopback", "CPluginHost"],
        path: "Sources/ApolloMixerKit"
    ),
    .executableTarget(
        name: "ApolloMixer",
        dependencies: ["ApolloMixerKit"],
        path: "Sources/ApolloMixer"
    ),
    .executableTarget(
        name: "apollo-mcp",
        path: "Sources/apollo-mcp"
    ),
    .testTarget(
        name: "ApolloMixerKitTests",
        dependencies: ["ApolloMixerKit"],
        path: "Tests/ApolloMixerKitTests",
        // Test plugins: the tests compile them by themselves.
        exclude: ["Fixtures"]
    ),
]

// Local tools from research/ (not in the repository) are included only if the folder exists.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
if FileManager.default.fileExists(atPath: packageRoot + "/research/apollo-probe") {
    products.append(.executable(name: "apollo-probe", targets: ["apollo-probe"]))
    targets.append(.executableTarget(
        name: "apollo-probe",
        dependencies: ["ApolloMixerKit"],
        path: "research/apollo-probe"
    ))
    targets.append(.testTarget(
        name: "ProbeTests",
        dependencies: ["apollo-probe", "ApolloMixerKit"],
        path: "research/Tests/ProbeTests"
    ))
}

let package = Package(
    name: "apollo-mixer",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets,
    cxxLanguageStandard: .cxx17
)
