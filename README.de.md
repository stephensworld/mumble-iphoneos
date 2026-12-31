# MumbleKit-Swift

Protokollkern für einen neuen Mumble-Client für iOS, geschrieben in Swift 6.
Er ersetzt die Objective-C-Bibliothek MumbleKit der bisherigen App und
spricht das aktuelle Protokoll von Mumble 1.5. Der Kern ist
plattformunabhängig und wird unter Linux gebaut und getestet; die
SwiftUI-App liegt in `App/` (Anleitung: `TESTEN-MAC.md`).

Autor: Stephan Eichmeier, DL4STE

Englische Fassung: [README.md](README.md)

## Stand

Meilenstein 5: Hintergrundbetrieb und Vorbereitung für TestFlight.
Control-Kanal und Server-Zustand (M1), Sprachempfang über
OCB2-verschlüsseltes UDP mit Rückfall auf den TCP-Tunnel, Opus und
Jitterpuffer pro Sprecher (M2), Senden mit Voice Processing, Sprechtaste,
Sprachaktivierung und Dauersenden (M3), Client-Zertifikate, Serverliste
mit SwiftData und UDP-Ping, Einstellungen, Textnachrichten (M4). Neu:
Verbindung und Audio laufen bei gesperrtem Bildschirm weiter; nach einem
Abbruch, einem Ping-Zeitlimit oder einem Netzwechsel (WLAN/Mobilfunk)
verbindet die App mit wachsender Wartezeit selbst neu und stellt Kanal
und Stumm/Taub wieder her; Wiederaufnahme nach Anruf, Siri und anderen
Audio-Apps; Senden per Headset-Taste, Kurzbefehl „Sprechen ein/aus“
(Siri, Aktionstaste), Halten-zum-Sprechen mit der PTT-Taste eines
Bluetooth-LE-Handmikrofons (GAIA) und optional über die
Systemsprechtaste des Push-to-Talk-Frameworks;
Release-Konfiguration, Platzhalter-Icon, Privacy Manifest und
Export-Angabe (`TESTFLIGHT.de.md`).

Die Oberfläche der App ist englisch mit deutscher Übersetzung (String
Catalogs).

## Aufbau

| Modul | Inhalt |
|---|---|
| `MumbleProto` | aus `Proto/Mumble.proto` und `Proto/MumbleUDP.proto` erzeugter swift-protobuf-Code |
| `MumbleProtocol` | TCP-Framing (6-Byte-Header, Teilpaket-Pufferung), `ControlMessage` für alle 27 Control-Typen, Versionskodierung `version_v1`/`version_v2` |
| `MumbleModel` | `ServerState` (Kanalbaum, Benutzer, Rechte, Servereinstellungen) als Wertetyp, `actor ServerSession` mit Ereignis- und Schnappschuss-Strömen; `ChatMessage` und `TextMessageFormatter` (HTML ↔ Klartext); `ServerFavorite`, `ServerAddress`, `MumbleURL` für die Serverliste |
| `MumbleProtocol` (UDP) | `UDPPacketCodec` für Audio und Ping im Protobuf-Format (ab 1.5) und im alten Format, Auswahl nach ausgehandelter Version |
| `MumbleCrypto` | `CryptState`: OCB2-AES128 mit Nonce-/Resync-Logik und Statistik wie im Desktop-Client; AES über CommonCrypto (Apple) bzw. swift-crypto (Linux) |
| `MumbleTransport` | Protokoll `ByteStreamTransport`, `ControlConnection` (Framing, Anmeldung, Ping), `InMemoryTransport` für Tests, `NetworkTransport` mit Network.framework (nur Apple-Plattformen); `DatagramTransport` mit `NetworkDatagramTransport` (UDP, nur Apple) und `InMemoryDatagramTransport`; `NetworkPathSnapshot` (Entscheidung über Neuaufbau nach Netzwechsel) und `NetworkPathMonitor` (nur Apple) |
| `COpus` | libopus 1.6.1 als C-Target (unveränderte Quellen, Gleitkomma, ohne SIMD/DNN) |
| `MumbleAudio` | `OpusDecoder`/`OpusEncoder`, `JitterBuffer`, `VoiceReceiver` (Decoder pro Sprecher, 10-ms-Takt, PCM und Sprechstatus als `AsyncStream`), `VoiceActivityDetector`, `VoiceEncoder`/`VoiceTransmitter` (Frames, Pakete, Endmarke, Sendemodi), `VoiceAudioEngine` für Wiedergabe und Aufnahme mit AVAudioEngine (nur Apple) |
| `MumbleClient` | `VoiceChannel` (CryptSetup, UDP-Ping, Wahl UDP/Tunnel, Resync) und `MumbleClient` als Fassade für die App (auch Textnachrichten, Beschreibungen anfordern, Registrieren, Trennungsgrund und Ping-Zeitlimit); `ServerPinger` für die Serverliste; `ReconnectPolicy` und `ReconnectSupervisor` (Zustandsautomat für Wiederverbinden mit Wartezeiten), `PushToTalkLatch` (Sprechtaste aus mehreren Quellen mit Höchstdauer), `GAIAPacket` und `HandMicrophoneButton` (GAIA-Pakete und PTT-Taste von Bluetooth-Handmikrofonen) |
| `MumbleCredentials` | DER-Kodierung, selbstsigniertes Client-Zertifikat (RSA 2048, SHA-256, CN = Benutzername), `CertificateInfo`, PKCS#12 lesen und schreiben (PBES2/AES, HMAC-SHA256); `IdentityKeychain` und `KeychainPasswordStore` für den Schlüsselbund (nur Apple) |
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
Sprechtaste (Sinuston, geprüft auf Pegel und Frequenz) und selbst taub;
dazu Textnachrichten (Kanal und privat), der UDP-Ping der Serverliste und
ein erzeugtes Client-Zertifikat, das nach dem Registrieren beim nächsten
Verbinden wiedererkannt wird. Zertifikat und PKCS#12 werden außerdem mit
`openssl` gegengeprüft. Den Mitschnitt einer Anmeldung für die
Modelltests erneuern:

```sh
MUMBLE_RECORD_LOGIN=/tmp/login.bin swift test --filter IntegrationTests
```

**macOS** (Xcode 26): dieselben Befehle im Terminal, oder `Package.swift`
in Xcode öffnen. Dort wird auch `NetworkTransport` übersetzt; der
Linux-Integrationstest ist auf macOS abgeschaltet.

**App:** siehe `TESTEN-MAC.md` (XcodeGen, `App/project.yml`), Upload
nach TestFlight in `TESTFLIGHT.de.md`.

libopus wird in Debug-Builds ohne Optimierung übersetzt (der Hinweis
von libopus dazu ist abgeschaltet), in Release-Builds und im Archiv für
TestFlight optimiert (`swift build -c release`, Xcode: `-Os`).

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

OCB selbst ist gemeinfrei. Abhängigkeiten: swift-protobuf und
swift-crypto (beide Apache 2.0, swift-crypto mit BoringSSL für RSA).
