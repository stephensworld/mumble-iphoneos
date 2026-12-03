# Test-App auf dem iPhone ausprobieren (Meilenstein 2)

Die App kann sich verbinden, zeigt Kanäle und Benutzer, wechselt Kanäle
und spielt Sprache ab. Senden kommt erst in Meilenstein 3.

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
