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
        .library(name: "MumbleCrypto", targets: ["MumbleCrypto"]),
        .library(name: "MumbleAudio", targets: ["MumbleAudio"]),
        .library(name: "MumbleClient", targets: ["MumbleClient"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.42.0"),
        // Nur unter Linux gebraucht: AES-Blockfunktion für OCB2 und Hashes für
        // Zertifikat-Fingerabdrücke. Auf Apple-Plattformen übernehmen
        // CommonCrypto und CryptoKit.
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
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
        // libopus (BSD 3-Clause), unveränderte Quellen aus dem Release in
        // Sources/COpus/opus, öffentliche Header in Sources/COpus/include.
        // Gleitkomma-Build ohne SIMD-Spezialcode und ohne DNN-Erweiterungen.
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
            ]
        ),
        // OCB2-AES128 (CryptState) für den Sprachkanal.
        .target(
            name: "MumbleCrypto",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "CryptoExtras", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        // Opus-Wrapper, Jitterpuffer, Empfang pro Sprecher, Ausgabe über
        // AVAudioEngine (nur Apple).
        .target(
            name: "MumbleAudio",
            dependencies: ["COpus", "MumbleProtocol"]
        ),
        // Transport-Abstraktion, Network.framework-Implementierung (nur Apple).
        // Fingerabdrücke über CryptoKit, unter Linux über swift-crypto.
        .target(
            name: "MumbleTransport",
            dependencies: [
                "MumbleProtocol", "MumbleProto",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        // Fassade für die App: Control-Kanal, Sprachkanal (UDP/Tunnel),
        // Zustand und Empfang zusammengeführt.
        .target(
            name: "MumbleClient",
            dependencies: ["MumbleProto", "MumbleProtocol", "MumbleModel", "MumbleTransport",
                           "MumbleCrypto", "MumbleAudio"]
        ),
        // Sammelmodul für die App.
        .target(
            name: "MumbleKit",
            dependencies: ["MumbleProto", "MumbleProtocol", "MumbleModel", "MumbleTransport",
                           "MumbleCrypto", "MumbleAudio", "MumbleClient"]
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
            name: "IntegrationTests",
            dependencies: ["MumbleKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
