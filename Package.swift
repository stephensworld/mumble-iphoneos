// swift-tools-version: 6.0
//
// MumbleKit-Swift: platform-independent protocol core for a Mumble client.

import PackageDescription

let package = Package(
    name: "MumbleKitSwift",
    // User-facing texts (errors, disconnect reasons) are English; German
    // translations live in Sources/<Target>/Resources/Localizable.xcstrings.
    defaultLocalization: "en",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "MumbleProto", targets: ["MumbleProto"]),
        .library(name: "MumbleProtocol", targets: ["MumbleProtocol"]),
        .library(name: "MumbleModel", targets: ["MumbleModel"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.42.0"),
    ],
    targets: [
        // Code generated from Proto/*.proto (Scripts/generate-proto.sh).
        .target(
            name: "MumbleProto",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        // Framing, message types, version encoding.
        .target(
            name: "MumbleProtocol",
            dependencies: ["MumbleProto"]
        ),
        // Server state: channel tree, users.
        .target(
            name: "MumbleModel",
            dependencies: ["MumbleProtocol", "MumbleProto"],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "MumbleProtocolTests",
            dependencies: ["MumbleProtocol", "MumbleProto"]
        ),
        .testTarget(
            name: "MumbleModelTests",
            dependencies: ["MumbleModel", "MumbleProtocol", "MumbleProto"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
