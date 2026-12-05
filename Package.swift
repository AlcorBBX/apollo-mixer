// swift-tools-version: 6.0

import Foundation
import PackageDescription

var products: [Product] = [
    .executable(name: "ApolloMixer", targets: ["ApolloMixer"]),
    .executable(name: "apollo-mcp", targets: ["apollo-mcp"]),
    .library(name: "ApolloMixerKit", targets: ["ApolloMixerKit"]),
]

var targets: [Target] = [
    .target(
        name: "ApolloMixerKit",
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
        path: "Tests/ApolloMixerKitTests"
    ),
]

// Локальные инструменты из research/ (не в репозитории) подключаются, только если папка есть.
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
    targets: targets
)
