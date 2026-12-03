# MumbleKit-Swift

Protokollkern für einen neuen Mumble-Client für iOS, geschrieben in Swift 6.
Er ersetzt die Objective-C-Bibliothek MumbleKit der bisherigen App und
spricht das aktuelle Protokoll von Mumble 1.5. Der Kern ist
plattformunabhängig und wird unter Linux gebaut und getestet; die
SwiftUI-Test-App liegt in `App/` (Anleitung: `TESTEN-MAC.md`).

Autor: Stephan Eichmeier, DL4STE

## Stand

Meilenstein 3: Senden. Control-Kanal und Server-Zustand (M1),
Sprachempfang über OCB2-verschlüsseltes UDP mit Rückfall auf den
TCP-Tunnel, beide UDP-Paketformate, Opus und Jitterpuffer pro Sprecher
(M2); dazu Aufnahme mit Voice Processing (Echounterdrückung, AGC),
Opus-Kodierung mit 10 bis 60 ms pro Paket, Sprechtaste,
Sprachaktivierung und Dauersenden sowie selbst stumm/taub.

## Aufbau

| Modul | Inhalt |
|---|---|
| `MumbleProto` | aus `Proto/Mumble.proto` und `Proto/MumbleUDP.proto` erzeugter swift-protobuf-Code |
| `MumbleProtocol` | TCP-Framing (6-Byte-Header, Teilpaket-Pufferung), `ControlMessage` für alle 27 Control-Typen, Versionskodierung `version_v1`/`version_v2` |
| `MumbleModel` | `ServerState` (Kanalbaum, Benutzer, Rechte, Servereinstellungen) als Wertetyp, `actor ServerSession` mit Ereignis- und Schnappschuss-Strömen |
| `MumbleProtocol` (UDP) | `UDPPacketCodec` für Audio und Ping im Protobuf-Format (ab 1.5) und im alten Format, Auswahl nach ausgehandelter Version |
| `MumbleCrypto` | `CryptState`: OCB2-AES128 mit Nonce-/Resync-Logik und Statistik wie im Desktop-Client; AES über CommonCrypto (Apple) bzw. swift-crypto (Linux) |
| `MumbleTransport` | Protokoll `ByteStreamTransport`, `ControlConnection` (Framing, Anmeldung, Ping), `InMemoryTransport` für Tests, `NetworkTransport` mit Network.framework (nur Apple-Plattformen); `DatagramTransport` mit `NetworkDatagramTransport` (UDP, nur Apple) und `InMemoryDatagramTransport` |
| `COpus` | libopus 1.6.1 als C-Target (unveränderte Quellen, Gleitkomma, ohne SIMD/DNN) |
| `MumbleAudio` | `OpusDecoder`/`OpusEncoder`, `JitterBuffer`, `VoiceReceiver` (Decoder pro Sprecher, 10-ms-Takt, PCM und Sprechstatus als `AsyncStream`), `VoiceActivityDetector`, `VoiceEncoder`/`VoiceTransmitter` (Frames, Pakete, Endmarke, Sendemodi), `VoiceAudioEngine` für Wiedergabe und Aufnahme mit AVAudioEngine (nur Apple) |
| `MumbleClient` | `VoiceChannel` (CryptSetup, UDP-Ping, Wahl UDP/Tunnel, Resync) und `MumbleClient` als Fassade für die App |
| `MumbleKit` | Sammelmodul für die App |

Mindestversionen: iOS 17, macOS 14. Swift 6 mit strikter Concurrency-Prüfung.

## Bauen und Testen

Benötigt wird Swift 6.2 oder neuer (der erzeugte Protobuf-Code nutzt
`nonisolated`-Typen); entwickelt mit Swift 6.4.

**Linux** (z. B. Ubuntu 24.04, Toolchain von swift.org):

```sh
swift build
swift test
```

Die Integrationstests starten einen lokalen `mumble-server` und laufen
nur, wenn dieser und `openssl` installiert sind (`apt install
mumble-server`); sonst werden sie übersprungen. Geprüft werden Anmeldung,
Kanalbaum und Kanalwechsel sowie Sprache zwischen zwei Clients über UDP
und, bei gesperrtem UDP, über den TCP-Tunnel, auch über den Sendepfad mit
Sprechtaste (Sinuston, geprüft auf Pegel und Frequenz) und selbst taub. Den Mitschnitt einer Anmeldung für die
Modelltests erneuern:

```sh
MUMBLE_RECORD_LOGIN=/tmp/login.bin swift test --filter IntegrationTests
```

**macOS** (Xcode 26): dieselben Befehle im Terminal, oder `Package.swift`
in Xcode öffnen. Dort wird auch `NetworkTransport` übersetzt; der
Linux-Integrationstest ist auf macOS abgeschaltet.

**Test-App:** siehe `TESTEN-MAC.md` (XcodeGen, `App/project.yml`).

In Debug-Builds meldet libopus, dass ohne Optimierung übersetzt wird;
das ist für den Test unkritisch, Release-Builds sind optimiert.

**Protobuf-Code neu erzeugen** (nach Aktualisierung der `.proto`-Dateien,
benötigt `protoc`):

```sh
Scripts/generate-proto.sh
```

## Lizenz

BSD 3-Clause, Copyright (c) 2026 Stephan Eichmeier, DL4STE; siehe
`LICENSE`. Dort sind auch die enthaltenen und abgeleiteten Teile
aufgeführt:

- Mumble (Copyright The Mumble Developers, BSD 3-Clause, Lizenztext in
  `LICENSE` und `Proto/LICENSE.mumble`): die Protokolldefinitionen in
  `Proto/` und der daraus erzeugte Code in `Sources/MumbleProto/`,
  `CryptState` (Logik von `CryptStateOCB2.cpp`), die Testvektoren in
  `CryptStateTests` sowie das UDP-Paketformat (`UDPPacket.swift`,
  `LegacyVarint.swift`). Diese Dateien tragen den Mumble-Hinweis im Kopf.
- libopus (Xiph.Org und weitere, BSD 3-Clause), unverändert in
  `Sources/COpus/opus` mit Lizenz in `Sources/COpus/opus/COPYING`.

OCB selbst ist gemeinfrei. Abhängigkeiten: swift-protobuf (Apache 2.0),
unter Linux zusätzlich swift-crypto (Apache 2.0).
