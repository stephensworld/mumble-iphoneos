# MumbleKit-Swift

Protokollkern für einen neuen Mumble-Client für iOS, geschrieben in Swift 6.
Er ersetzt die Objective-C-Bibliothek MumbleKit der bisherigen App und
spricht das aktuelle Protokoll von Mumble 1.5. Der Kern ist
plattformunabhängig und wird unter Linux gebaut und getestet; die
SwiftUI-App entsteht später auf dem Mac in Xcode (`App/`).

Autor: Stephan Eichmeier, DL4STE

## Stand

Meilenstein 1, erste Etappe: Control-Kanal und Server-Zustand.
Sprache (UDP, OCB2, Opus, Audio) folgt in späteren Etappen.

## Aufbau

| Modul | Inhalt |
|---|---|
| `MumbleProto` | aus `Proto/Mumble.proto` und `Proto/MumbleUDP.proto` erzeugter swift-protobuf-Code |
| `MumbleProtocol` | TCP-Framing (6-Byte-Header, Teilpaket-Pufferung), `ControlMessage` für alle 27 Control-Typen, Versionskodierung `version_v1`/`version_v2` |
| `MumbleModel` | `ServerState` (Kanalbaum, Benutzer, Rechte, Servereinstellungen) als Wertetyp, `actor ServerSession` mit Ereignis- und Schnappschuss-Strömen |
| `MumbleTransport` | Protokoll `ByteStreamTransport`, `ControlConnection` (Framing, Anmeldung, Ping), `InMemoryTransport` für Tests, `NetworkTransport` mit Network.framework (nur Apple-Plattformen) |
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

Der Integrationstest startet einen lokalen `mumble-server` und läuft nur,
wenn dieser und `openssl` installiert sind (`apt install mumble-server`);
sonst wird er übersprungen. Den Mitschnitt einer Anmeldung für die
Modelltests erneuern:

```sh
MUMBLE_RECORD_LOGIN=/tmp/login.bin swift test --filter IntegrationTests
```

**macOS** (Xcode 26): dieselben Befehle im Terminal, oder `Package.swift`
in Xcode öffnen. Dort wird auch `NetworkTransport` übersetzt; der
Linux-Integrationstest ist auf macOS abgeschaltet.

**Protobuf-Code neu erzeugen** (nach Aktualisierung der `.proto`-Dateien,
benötigt `protoc`):

```sh
Scripts/generate-proto.sh
```

## Lizenz

BSD 3-Clause, siehe `LICENSE`. Die Protokolldefinitionen in `Proto/`
stammen von den Mumble-Entwicklern (BSD 3-Clause, `Proto/LICENSE.mumble`).
Abhängigkeit: swift-protobuf (Apache 2.0).
