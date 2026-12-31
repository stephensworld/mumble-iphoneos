# MumbleKit-Swift

Protocol core for a new Mumble client for iOS, written in Swift 6.
It replaces the Objective-C library MumbleKit of the previous app and
speaks the current protocol of Mumble 1.5. The core is
platform-independent and is built and tested on Linux; the SwiftUI app
lives in `App/` (instructions: `TESTING-MAC.md`).

Author: Stephan Eichmeier, DL4STE

German version: [README.de.md](README.de.md)

## Status

Milestone 5: background operation and preparation for TestFlight.
Control channel and server state (M1), voice reception over
OCB2-encrypted UDP with fallback to the TCP tunnel, Opus and a jitter
buffer per speaker (M2), transmitting with voice processing, push to talk,
voice activation and continuous transmission (M3), client certificates,
server list with SwiftData and UDP ping, settings, text messages (M4).
New: connection and audio keep running while the screen is locked; after
a connection loss, a ping timeout or a network change (Wi-Fi/cellular)
the app reconnects by itself with increasing waiting times and restores
channel and mute/deafen; resumption after calls, Siri and other audio
apps; transmitting via the headset button, the shortcut "Talk On/Off"
(Siri, Action button), hold-to-talk with the PTT button of a Bluetooth LE
hand microphone (GAIA) and optionally via the system push-to-talk button
of the Push to Talk framework; release
configuration, placeholder icon, privacy manifest and export compliance
information (`TESTFLIGHT.md`).

The app UI is in English with a German translation (String Catalogs).

## Structure

| Module | Contents |
|---|---|
| `MumbleProto` | swift-protobuf code generated from `Proto/Mumble.proto` and `Proto/MumbleUDP.proto` |
| `MumbleProtocol` | TCP framing (6-byte header, buffering of partial packets), `ControlMessage` for all 27 control types, version encoding `version_v1`/`version_v2` |
| `MumbleModel` | `ServerState` (channel tree, users, permissions, server settings) as a value type, `actor ServerSession` with event and snapshot streams; `ChatMessage` and `TextMessageFormatter` (HTML ↔ plain text); `ServerFavorite`, `ServerAddress`, `MumbleURL` for the server list |
| `MumbleProtocol` (UDP) | `UDPPacketCodec` for audio and ping in the protobuf format (1.5 and later) and in the legacy format, chosen by the negotiated version |
| `MumbleCrypto` | `CryptState`: OCB2-AES128 with nonce/resync logic and statistics as in the desktop client; AES via CommonCrypto (Apple) or swift-crypto (Linux) |
| `MumbleTransport` | Protocol `ByteStreamTransport`, `ControlConnection` (framing, login, ping), `InMemoryTransport` for tests, `NetworkTransport` with Network.framework (Apple platforms only); `DatagramTransport` with `NetworkDatagramTransport` (UDP, Apple only) and `InMemoryDatagramTransport`; `NetworkPathSnapshot` (decision about reconnecting after a network change) and `NetworkPathMonitor` (Apple only) |
| `COpus` | libopus 1.6.1 as a C target (unmodified sources, floating point, without SIMD/DNN) |
| `MumbleAudio` | `OpusDecoder`/`OpusEncoder`, `JitterBuffer`, `VoiceReceiver` (decoder per speaker, 10 ms clock, PCM and talking state as `AsyncStream`), `VoiceActivityDetector`, `VoiceEncoder`/`VoiceTransmitter` (frames, packets, end marker, transmit modes), `VoiceAudioEngine` for playback and recording with AVAudioEngine (Apple only) |
| `MumbleClient` | `VoiceChannel` (CryptSetup, UDP ping, choice of UDP/tunnel, resync) and `MumbleClient` as the facade for the app (also text messages, requesting descriptions, registering, disconnect reason and ping timeout); `ServerPinger` for the server list; `ReconnectPolicy` and `ReconnectSupervisor` (state machine for reconnecting with waiting times), `PushToTalkLatch` (push to talk from several sources with a maximum duration), `GAIAPacket` and `HandMicrophoneButton` (GAIA packets and PTT button of Bluetooth hand microphones) |
| `MumbleCredentials` | DER encoding, self-signed client certificate (RSA 2048, SHA-256, CN = user name), `CertificateInfo`, reading and writing PKCS#12 (PBES2/AES, HMAC-SHA256); `IdentityKeychain` and `KeychainPasswordStore` for the keychain (Apple only) |
| `MumbleKit` | Umbrella module for the app |

Minimum versions: iOS 17, macOS 14. Swift 6 with strict concurrency checking.

## Building and testing

Swift 6.2 or later is required (the generated protobuf code uses
`nonisolated` types); developed with Swift 6.4.

**Linux** (e.g. Ubuntu 24.04, toolchain from swift.org):

```sh
swift build
swift test
```

The integration tests start a local `mumble-server` and run only if it
and `openssl` are installed (`apt install mumble-server`); otherwise they
are skipped. They check login, channel tree and channel changes as well as
voice between two clients over UDP and, with UDP blocked, over the TCP
tunnel, also via the transmit path with push to talk (sine tone, checked
for level and frequency) and while self-deafened; in addition text
messages (channel and private), the UDP ping of the server list and a
generated client certificate that is recognized on the next connection
after registering. Certificate and PKCS#12 are also cross-checked with
`openssl`. To renew the recording of a login for the model tests:

```sh
MUMBLE_RECORD_LOGIN=/tmp/login.bin swift test --filter IntegrationTests
```

**macOS** (Xcode 26): the same commands in Terminal, or open
`Package.swift` in Xcode. There `NetworkTransport` is compiled as well;
the Linux integration test is disabled on macOS.

**App:** see `TESTING-MAC.md` (XcodeGen, `App/project.yml`), upload to
TestFlight in `TESTFLIGHT.md`.

libopus is compiled without optimization in debug builds (libopus's
warning about this is turned off), and optimized in release builds and
in the archive for TestFlight (`swift build -c release`, Xcode: `-Os`).

**Regenerate the protobuf code** (after updating the `.proto` files,
requires `protoc`):

```sh
Scripts/generate-proto.sh
```

## License

BSD 3-Clause, Copyright (c) 2026 Stephan Eichmeier, DL4STE; see
`LICENSE`. It also lists the included and derived parts:

- Mumble (Copyright The Mumble Developers, BSD 3-Clause, license text in
  `LICENSE` and `Proto/LICENSE.mumble`): the protocol definitions in
  `Proto/` and the code generated from them in `Sources/MumbleProto/`,
  `CryptState` (logic of `CryptStateOCB2.cpp`), the test vectors in
  `CryptStateTests` and the UDP packet format (`UDPPacket.swift`,
  `LegacyVarint.swift`). These files carry the Mumble notice in their
  header.
- libopus (Xiph.Org and others, BSD 3-Clause), unmodified in
  `Sources/COpus/opus` with its license in `Sources/COpus/opus/COPYING`.

OCB itself is in the public domain. Dependencies: swift-protobuf and
swift-crypto (both Apache 2.0, swift-crypto with BoringSSL for RSA).
