# Test-App auf dem iPhone ausprobieren (Meilenstein 3)

Die App kann sich verbinden, zeigt Kanäle und Benutzer, wechselt Kanäle,
spielt Sprache ab und sendet (Sprechtaste, Sprachaktivierung, dauernd).

Du brauchst: Mac mit Xcode 26 oder neuer, ein iPhone mit iOS 17 oder
neuer, ein USB-Kabel, einen Mumble-Server (1.5 oder älter) und einen
Desktop-Client von Mumble als Gegenstelle zum Sprechen.

## 1. Code holen

```sh
git clone --branch swift https://github.com/stephensworld/mumble-iphoneos.git
cd mumble-iphoneos
```

(Ist der Ordner schon da: `git fetch && git checkout swift && git pull`.)

Optional, zur Kontrolle des Kerns: `swift test` (alle Tests grün).

## 2. Projekt erzeugen und öffnen

XcodeGen einmalig installieren, falls `xcodegen --version` nichts liefert:

```sh
brew install xcodegen
```

Dann:

```sh
cd App
xcodegen generate
open MumbleTest.xcodeproj
```

Nach Änderungen an `project.yml` oder nach einem `git pull` mit neuen
Dateien `xcodegen generate` noch einmal ausführen.

## 3. Signieren

1. In Xcode links das Projekt „MumbleTest“ wählen, dann Target
   „MumbleTest“ > *Signing & Capabilities*.
2. *Team*: dein Team (Stephan Eichmeier) auswählen.
3. Meldet Xcode, dass die Bundle-ID vergeben ist: in `App/project.yml`
   `PRODUCT_BUNDLE_IDENTIFIER` ändern (z. B. `de.dl4ste.mumble.test`) und
   neu erzeugen. Dort kann auch `DEVELOPMENT_TEAM` fest eingetragen werden.

## 4. Auf dem iPhone starten

1. iPhone anschließen, entsperren, „Diesem Computer vertrauen“.
2. Beim ersten Mal auf dem iPhone den Entwicklermodus einschalten
   (*Einstellungen > Datenschutz & Sicherheit > Entwicklermodus*, danach
   Neustart).
3. Oben in Xcode das iPhone als Ziel wählen, dann *Product > Run* (⌘R).

## 5. Was prüfen

1. **Verbindung:** Adresse, Port, Benutzername (Passwort nur, wenn der
   Server eins verlangt) eingeben, „Verbinden“. Bei einem selbstsignierten
   Zertifikat (bei Mumble üblich) fragt ein Dialog mit SHA-256- und
   SHA-1-Fingerabdruck nach: „Vertrauen“ verbindet und merkt sich die
   Entscheidung für Adresse:Port, „Abbrechen“ trennt. Beim nächsten
   Verbinden kommt keine Frage mehr, außer das Zertifikat hat sich
   geändert. Oben steht „Verbunden“ und der Fingerabdruck.
2. **Kanalliste:** Kanäle und Benutzer stimmen mit dem Desktop-Client
   überein; Änderungen (jemand kommt, geht, wechselt) erscheinen sofort.
3. **Kanalwechsel:** Auf einen Kanal tippen. Der eigene Name wandert dort
   hin, auch im Desktop-Client.
4. **Hören:** Im selben Kanal am Desktop-Client sprechen. Auf dem iPhone
   ist es zu hören, der Sprecher bekommt ein grünes Wellensymbol. Mit zwei
   Desktop-Clients gleichzeitig sprechen: beide verständlich?
5. **Sprachweg:** In der Statuszeile steht „Sprache: UDP“ mit Ping-Zeit.
   Im Mobilfunk oder in einem WLAN, das UDP sperrt, sollte nach einigen
   Sekunden „TCP-Tunnel“ stehen und der Ton trotzdem kommen.
6. **Dauer:** 10 Minuten zuhören, auf Aussetzer achten. Zähler „verloren“
   und „spät“ in der Statuszeile notieren.
7. **Hintergrund:** App in den Hintergrund schicken, Bildschirm sperren:
   Ton sollte weiterlaufen (gründlich getestet wird das in Meilenstein 5).

### Senden (Meilenstein 3)

Beim ersten Verbinden fragt iOS nach dem Mikrofon: erlauben. Unten
erscheint die Sendeleiste. Im Protokoll stehen „Aufnahme gestartet“ und
das Mikrofonformat.

1. **Sprechtaste (PTT):** Großen Knopf halten und sprechen. Er wird rot,
   der eigene Name bekommt das Wellensymbol, der Desktop-Client hört
   klar. Loslassen beendet sofort (beim Desktop verschwindet das
   Sprechsymbol ohne Nachlauf).
2. **Pegel:** Der Balken bewegt sich beim Sprechen. Bleibt er ganz
   leer: Einstellungen (Schieberegler-Symbol) > „Aufnahme mit geringer
   Latenz“ aus, neu verbinden, Ergebnis melden.
3. **Sprachaktivierung („Stimme“):** Sprechen öffnet, Stille schließt nach
   der Haltezeit. Der Strich im Pegel ist die Schwelle; in den
   Einstellungen so legen, dass Raumgeräusch darunter bleibt.
4. **Dauernd:** sendet ununterbrochen.
5. **Echo:** Lautsprecherbetrieb (ohne Kopfhörer), Desktop spricht:
   Hört der Desktop-Client sich selbst zurück? Zum Vergleich in den
   Einstellungen „Echounterdrückung“ aus, neu verbinden.
6. **Stumm/Taub:** Knöpfe links und rechts. Der Desktop zeigt das
   Mikrofon- bzw. Lautsprechersymbol; stumm sendet nichts, taub schließt
   stumm ein und hört nichts. „Taub aus“ stellt den vorherigen Zustand her.
7. **Bluetooth und Wechsel:** Mit AirPods/Headset sprechen; während des
   Sprechens Kopfhörer ab- und anstecken. Im Protokoll erscheinen
   „Audioweg …“ und „Audio-Engine neu aufgebaut“; danach geht Senden und
   Hören weiter.
8. **Unterbrechung:** Während der Verbindung anrufen lassen oder Siri
   starten. Danach sollte „Audio nach Unterbrechung fortgesetzt“ im
   Protokoll stehen und alles wieder gehen.
9. **Verzögerung:** Desktop-Client im selben Raum, kurz ins iPhone
   klatschen und Desktop-Ausgabe zusammen aufnehmen; Abstand der beiden
   Klatscher (Ziel unter 250 ms).
10. **Bitrate und Paketlänge** in den Einstellungen ändern (z. B. 24 kbit/s,
    60 ms): Der Desktop-Client hört weiter ohne Aussetzer.
11. **Bandbreitengrenze:** Auf dem Server `bandwidth=32000` setzen (in der
    `mumble-server.ini`, Server neu starten) und neu verbinden. In den
    Sendeeinstellungen steht dann „Grenze des Servers 32 kbit/s“ und
    „Effektiv 24 kbit/s, 40 ms“ (über den Tunnel 21 kbit/s); der
    Desktop-Client hört weiter ohne Aussetzer.

## 6. Fehler und Protokolle zurückmelden

- **Baufehler in Xcode:** Im *Issue Navigator* (⌘5) die Meldungen
  markieren, kopieren und schicken; oder im *Report Navigator* (⌘9) den
  Build öffnen und *Export* wählen.
- **Protokoll der App:** In der App oben rechts auf das Dokument-Symbol
  (oder „Protokoll“ auf dem Startbildschirm), dann Teilen-Knopf, z. B. per
  Mail oder AirDrop an den Mac.
- **Konsole:** Läuft die App aus Xcode, steht alles unten im
  Debug-Bereich (⇧⌘Y). Ohne Xcode: Konsolen-App auf dem Mac, iPhone
  links wählen, nach `de.dl4ste.mumble` filtern.
- **Absturz:** Xcode hält an der Stelle an; den Stack im *Debug
  Navigator* (⌘7) kopieren. Sonst *Window > Devices and Simulators* >
  iPhone > *View Device Logs*.
- Dazu immer: Serverversion, ob WLAN oder Mobilfunk, und was zu hören
  bzw. nicht zu hören war.
