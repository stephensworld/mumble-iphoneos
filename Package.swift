// swift-tools-version: 6.0
//
// MumbleKit-Swift: plattformunabhängiger Protokollkern für einen Mumble-Client.

import PackageDescription

let package = Package(
    name: "MumbleKitSwift",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "MumbleKit", targets: ["MumbleKit"]),
        .library(name: "MumbleProto", targets: ["MumbleProto"]),
        .library(name: "MumbleProtocol", targets: ["MumbleProtocol"]),
        .library(name: "MumbleModel", targets: ["MumbleModel"]),
        .library(name: "MumbleTransport", targets: ["MumbleTransport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.42.0"),
    ],
    targets: [
        // Aus Proto/*.proto erzeugter Code (Scripts/generate-proto.sh).
        .target(
            name: "MumbleProto",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        // Framing, Nachrichtentypen, Versionskodierung.
        .target(
            name: "MumbleProtocol",
            dependencies: ["MumbleProto"]
        ),
        // Server-Zustand: Kanalbaum, Benutzer.
        .target(
            name: "MumbleModel",
            dependencies: ["MumbleProtocol", "MumbleProto"]
        ),
        // Transport-Abstraktion, Network.framework-Implementierung (nur Apple).
        .target(
            name: "MumbleTransport",
            dependencies: ["MumbleProtocol", "MumbleProto"]
        ),
        // Sammelmodul für die App.
        .target(
            name: "MumbleKit",
            dependencies: ["MumbleProto", "MumbleProtocol", "MumbleModel", "MumbleTransport"]
        ),
        .testTarget(
            name: "MumbleProtocolTests",
            dependencies: ["MumbleProtocol", "MumbleProto"]
        ),
        .testTarget(
            name: "MumbleModelTests",
            dependencies: ["MumbleModel", "MumbleProtocol", "MumbleProto"]
        ),
        .testTarget(
            name: "MumbleTransportTests",
            dependencies: ["MumbleTransport", "MumbleProtocol", "MumbleModel", "MumbleProto"]
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: ["MumbleKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
