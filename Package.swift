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
        .library(name: "MumbleKit", targets: ["MumbleKit"]),
        .library(name: "MumbleProto", targets: ["MumbleProto"]),
        .library(name: "MumbleProtocol", targets: ["MumbleProtocol"]),
        .library(name: "MumbleModel", targets: ["MumbleModel"]),
        .library(name: "MumbleTransport", targets: ["MumbleTransport"]),
        .library(name: "MumbleCrypto", targets: ["MumbleCrypto"]),
        .library(name: "MumbleAudio", targets: ["MumbleAudio"]),
        .library(name: "MumbleClient", targets: ["MumbleClient"]),
        .library(name: "MumbleCredentials", targets: ["MumbleCredentials"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.42.0"),
        // On Linux: AES block function for OCB2 and hashes for certificate
        // fingerprints (CommonCrypto and CryptoKit on Apple platforms).
        // Everywhere: RSA, PBKDF2 and AES-CBC for client certificates and
        // PKCS#12 (`MumbleCredentials`).
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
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
        // libopus (BSD 3-Clause), unmodified sources from the release in
        // Sources/COpus/opus, public headers in Sources/COpus/include.
        // Floating-point build without SIMD-specific code and without DNN extensions.
        .target(
            name: "COpus",
            cSettings: [
                .headerSearchPath("opus"),
                .headerSearchPath("opus/celt"),
                .headerSearchPath("opus/silk"),
                .headerSearchPath("opus/silk/float"),
                .headerSearchPath("opus/src"),
                .define("OPUS_BUILD"),
                .define("VAR_ARRAYS"),
                .define("HAVE_LRINTF", to: "1"),
                .define("HAVE_LRINT", to: "1"),
                .define("PACKAGE_VERSION", to: "\"1.6.1\""),
                // Debug is deliberately unoptimized; suppress the libopus warning
                // about it. Release (archive) builds optimized.
                .define("OPUS_WILL_BE_SLOW", .when(configuration: .debug)),
            ]
        ),
        // OCB2-AES128 (CryptState) for the voice channel.
        .target(
            name: "MumbleCrypto",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                // Without a platform condition: otherwise Xcode applies it to the
                // whole product, and MumbleCredentials does not link on Apple.
                // On Apple, MumbleCrypto still uses CommonCrypto.
                .product(name: "CryptoExtras", package: "swift-crypto"),
            ]
        ),
        // Opus wrapper, jitter buffer, per-speaker receiving, output via
        // AVAudioEngine (Apple only).
        .target(
            name: "MumbleAudio",
            dependencies: ["COpus", "MumbleProtocol"],
            resources: [.process("Resources")]
        ),
        // Transport abstraction, Network.framework implementation (Apple only).
        // Fingerprints via CryptoKit, on Linux via swift-crypto.
        .target(
            name: "MumbleTransport",
            dependencies: [
                "MumbleProtocol", "MumbleProto",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            resources: [.process("Resources")]
        ),
        // Facade for the app: control channel, voice channel (UDP/tunnel),
        // state and receiving combined.
        .target(
            name: "MumbleClient",
            dependencies: ["MumbleProto", "MumbleProtocol", "MumbleModel", "MumbleTransport",
                           "MumbleCrypto", "MumbleAudio"],
            resources: [.process("Resources")]
        ),
        // Client certificates: generation (RSA 2048, self-signed), reading and
        // writing PKCS#12, storage in the keychain (Apple only).
        .target(
            name: "MumbleCredentials",
            dependencies: [
                "MumbleTransport",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "CryptoExtras", package: "swift-crypto"),
            ],
            resources: [.process("Resources")]
        ),
        // Umbrella module for the app.
        .target(
            name: "MumbleKit",
            dependencies: ["MumbleProto", "MumbleProtocol", "MumbleModel", "MumbleTransport",
                           "MumbleCrypto", "MumbleAudio", "MumbleClient", "MumbleCredentials"]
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
            name: "MumbleCryptoTests",
            dependencies: ["MumbleCrypto"]
        ),
        .testTarget(
            name: "MumbleAudioTests",
            dependencies: ["MumbleAudio", "MumbleProtocol"]
        ),
        .testTarget(
            name: "MumbleClientTests",
            dependencies: ["MumbleClient", "MumbleTransport", "MumbleCrypto", "MumbleProtocol", "MumbleModel", "MumbleProto"]
        ),
        .testTarget(
            name: "MumbleCredentialsTests",
            dependencies: ["MumbleCredentials", "MumbleTransport"]
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: ["MumbleKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
