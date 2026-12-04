# App auf dem iPhone ausprobieren (Meilenstein 5)

Englische Fassung: [TESTING-MAC.md](TESTING-MAC.md)

Die App verwaltet eine Serverliste und Client-Zertifikate, verbindet
sich, zeigt Kanäle und Benutzer, wechselt Kanäle, spielt Sprache ab,
sendet (Sprechtaste, Sprachaktivierung, dauernd) und tauscht
Textnachrichten aus. Seit Meilenstein 5 läuft sie im Hintergrund weiter,
verbindet nach Abbrüchen und Netzwechseln selbst neu und lässt sich per
Headset-Taste und Kurzbefehl zum Senden schalten. Hochladen nach
TestFlight: `TESTFLIGHT.de.md`.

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
open Mumble.xcodeproj
```

Nach Änderungen an `project.yml` oder nach einem `git pull` mit neuen
Dateien `xcodegen generate` noch einmal ausführen. Die Systemsprechtaste
(Push-to-Talk-Framework) ist aus; eingeschaltet wird sie mit
`MUMBLE_PUSH_TO_TALK=YES xcodegen generate`, was eine Capability im
Developer-Portal voraussetzt (`TESTFLIGHT.de.md`, Abschnitt 7). (Seit Meilenstein 4
heißen Projekt und Ordner `Mumble` statt `MumbleTest`; das alte
`MumbleTest.xcodeproj` kann gelöscht werden.)

## 3. Signieren

1. In Xcode links das Projekt „Mumble“ wählen, dann Target
   „Mumble“ > *Signing & Capabilities*.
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

1. **Verbindung:** In der Serverliste mit „+“ einen Server anlegen
   (Adresse, Port, Benutzername, Passwort nur, wenn der Server eins
   verlangt) und antippen. Bei einem selbstsignierten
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
   Ton läuft weiter (ausführlich im Abschnitt zu Meilenstein 5).

### Senden (Meilenstein 3)

Beim ersten Verbinden fragt iOS nach dem Mikrofon: erlauben. Unten
erscheint die Sendeleiste. Im Protokoll stehen „Recording started“ und
das Mikrofonformat (das Protokoll ist englisch).

1. **Sprechtaste (PTT):** Großen Knopf halten und sprechen. Er wird rot,
   der eigene Name bekommt das Wellensymbol, der Desktop-Client hört
   klar. Loslassen beendet sofort (beim Desktop verschwindet das
   Sprechsymbol ohne Nachlauf).
2. **Pegel:** Der Balken bewegt sich beim Sprechen. Bleibt er ganz
   leer: Einstellungen (Zahnrad) > „Aufnahme mit geringer Latenz“ aus,
   neu verbinden, Ergebnis melden.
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
   „Audio route …“ und „Audio engine rebuilt“; danach geht Senden und
   Hören weiter.
8. **Unterbrechung:** Während der Verbindung anrufen lassen oder Siri
   starten. Danach sollte „Audio resumed after interruption“ im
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

### Meilenstein 4: Serverliste, Zertifikate, Einstellungen, Chat

Beim ersten Start übernimmt die App den zuletzt in der Test-App
eingegebenen Server als Eintrag.

1. **Serverliste:** Server anlegen, bearbeiten (nach links wischen oder
   lange drücken) und löschen. Nach dem Beenden der App (aus dem
   App-Umschalter wegwischen) sind die Einträge noch da, das Passwort auch.
   Rechts steht die Laufzeit in ms, darunter Version, Benutzer und
   Bandbreite (mit dem Desktop-Client vergleichen); ein nicht erreichbarer
   Server zeigt ein WLAN-Symbol mit Ausrufezeichen. Herunterziehen pingt
   neu.
2. **Zertifikat erzeugen:** Zahnrad > „Zertifikate“ > „Neues Zertifikat
   erzeugen“ mit dem Benutzernamen. Es bekommt den Stern (Standard).
   Verbinden: In der Statuszeile steht „Zertifikat …“. Eigenen Namen lange
   drücken > „Registrieren“. Der Desktop-Client zeigt den Benutzer als
   registriert. App beenden, neu starten, verbinden: weiterhin registriert
   (Haken-Siegel neben dem Namen), kein Passwort nötig.
3. **Import aus dem Desktop-Client:** Dort *Konfiguration >
   Zertifikat-Assistent > Zertifikat exportieren* (mit oder ohne Passwort),
   die `.p12` per AirDrop oder iCloud Drive in die Dateien-App legen. In
   der App „Importieren (.p12)“, Datei wählen, Passwort eingeben. Mit dem
   importierten Zertifikat als Standard (Stern) verbinden: Der Server
   erkennt den registrierten Desktop-Benutzer. Ein falsches Passwort
   meldet „Falsches Passwort“.
4. **Export:** Zertifikat nach links wischen > „Exportieren“, Passwort
   vergeben, in „Dateien“ sichern. Die Datei im Desktop-Client importieren
   (*Zertifikat-Assistent > Zertifikat importieren*) oder zurück in die App
   (vorher dort löschen).
5. **Zertifikat pro Server:** Im Servereintrag unter „Client-Zertifikat“
   ein anderes wählen; beim Verbinden steht dessen Name in der Statuszeile.
6. **Bekannte Serverzertifikate:** Zahnrad > „Bekannte
   Serverzertifikate“ listet die vertrauten Server mit Fingerabdruck.
   Einen löschen: beim nächsten Verbinden kommt wieder die Rückfrage.
7. **Einstellungen:** Sendemodus, Bitrate, Paketlänge, Schwelle und
   Haltezeit wirken sofort; Lautstärke ändert die Wiedergabe hörbar;
   Echounterdrückung und „Lautsprecher statt Hörmuschel“ ab dem nächsten
   Verbinden. Alles bleibt nach einem Neustart der App erhalten.
8. **Hinweistöne:** einschalten; bei einer Textnachricht und wenn jemand
   den eigenen Kanal betritt, kommt ein kurzer Ton.
9. **Kanalansicht:** Am Desktop-Client stumm/taub schalten (selbst: graues
   Symbol) und als Admin stumm/taub stellen (rotes Symbol);
   Vorrangsprecher und Aufnahme erscheinen ebenfalls. Kanal lange drücken
   > „Beschreibung und Infos“: kurze und lange Beschreibungen (lange werden
   nachgeladen) als Text, ohne HTML-Reste.
10. **Textnachrichten:** Sprechblasen-Symbol oben rechts. Nachricht an den
    eigenen Kanal senden: Der Desktop-Client zeigt sie, auch mit Umlauten,
    `<`, `&` und Zeilenumbrüchen. Nachrichten vom Desktop (auch formatiert,
    mit Link oder Bild) erscheinen als Klartext; ungelesene zählt ein
    roter Punkt am Symbol. Benutzer lange drücken > „Private Nachricht“.
    Die Willkommensnachricht des Servers steht als erste Nachricht da.
11. **Link:** In Safari `mumble://name@server:64738` öffnen: Die App
    bietet einen neuen Servereintrag mit diesen Daten an.

### Meilenstein 5: Hintergrund, Wiederverbinden, Tasten

Für alle Punkte das Protokoll offen halten bzw. danach teilen; dort stehen
„Network: …“, „Disconnected: …“, „New attempt in … s“, „Reconnecting
(attempt n)“ und „Reconnected“. Gegenstelle ist wieder der
Desktop-Client.

1. **30 Minuten gesperrt:** Verbinden, Bildschirm sperren, iPhone liegen
   lassen. Am Desktop alle paar Minuten sprechen: Ton kommt die ganze Zeit.
   Danach entsperren: weiterhin „Verbunden“, keine Lücke im Protokoll.
   Akkuverbrauch in *Einstellungen > Batterie* notieren. Solange die
   Verbindung besteht, leuchtet die orange Mikrofonanzeige (auch auf dem
   Home-Bildschirm und wenn niemand sendet): Die Aufnahme läuft während
   der ganzen Sitzung, und genau das hält die App unter iOS am Leben.
   Direkt nach „Background“ steht im Protokoll „Audio (background): engine
   running, …, capture on, …“. Steht dort „engine stopped“ oder zeigt das
   Protokoll „Audio: configuration change #n: engine stopped“, „Audio
   engine restarted (…)“ oder „Audio: session activation failed“, bitte
   mit Protokoll melden.
2. **WLAN → Mobilfunk:** Verbunden im WLAN, Bildschirm gesperrt, dann das
   WLAN verlassen oder am Router abschalten (das WLAN-Symbol im
   Kontrollzentrum trennt nur, das genügt auch). Erwartung im Protokoll:
   „Network: Mobilfunk“, „Network change, reconnecting“ und nach wenigen
   Sekunden „Reconnected“; im Desktop-Client verschwindet der Benutzer kurz und
   kommt in denselben Kanal zurück. Ein vorher in der App gesetztes
   „Stumm“ oder „Taub“ bleibt erhalten.
3. **Mobilfunk → WLAN:** Zurück ins WLAN: Die App wechselt von selbst auf
   WLAN (neu verbinden, um kein Datenvolumen zu verbrauchen).
4. **Kein Netz:** Flugmodus an: „Warte auf Netz …“, keine Versuche.
   Flugmodus aus: sofort ein Versuch, dann verbunden.
5. **Server neu starten:** Den Mumble-Server beenden. Die Statuszeile
   zeigt „Verbindung verloren“, Versuch 1, 2, 3 … mit wachsender Wartezeit
   (etwa 1, 2, 4, 8 s bis höchstens 60 s), „Jetzt“ verkürzt sie. Server
   wieder starten: Die App ist spätestens nach der Wartezeit zurück.
   „Trennen“ beendet das Warten.
6. **Kein Wiederverbinden:** Vom Desktop aus (als Admin) die App kicken:
   Sie geht zurück zur Serverliste und zeigt den Grund. Ebenso bei falschem
   Passwort. Ein Tippfehler in der Adresse meldet sofort einen Fehler statt
   endlos zu probieren.
7. **Anruf:** Während der Verbindung anrufen lassen, annehmen, nach einer
   Minute auflegen. Danach geht Hören und Senden wieder (im Protokoll
   „Audio resumed after interruption“, ggf. „Reconnected“). Bleibt „Audio
   angehalten“ stehen, App öffnen oder „Fortsetzen“ tippen und melden, ob
   das nötig war. Dasselbe mit Siri und mit einer Sprachnachricht in
   einer anderen App.
8. **Andere Audio-App:** Musik-App starten und wieder stoppen: Die App
   übernimmt danach wieder (oder spätestens beim Öffnen).
9. **Headset-Taste:** Einstellungen > „Headset-Taste schaltet Senden“
   ein, Sendemodus „PTT“. Mit AirPods (Stiel drücken) oder
   Kabel-Kopfhörern mit Fernbedienung einmal drücken: Senden ein (roter
   Knopf, Desktop hört); nochmal: aus. Auch bei gesperrtem Bildschirm.
   Auf dem Sperrbildschirm erscheint eine Wiedergabe-Kachel mit dem
   Kanalnamen, ihr Play/Pause-Knopf schaltet ebenfalls. Bitte melden,
   welche Headsets gehen und welche nicht. Lautstärketasten sind bewusst
   nicht belegt.
10. **Höchstdauer:** Einstellungen > Höchstdauer 30 s, per Headset-Taste
    senden und warten: Nach 30 s endet Senden von selbst (im Protokoll
    „Transmitting stopped after the time limit“).
11. **Kurzbefehl:** In der Kurzbefehle-App erscheint unter „Mumble“ die
    Aktion „Sprechen ein/aus“ (und „Senden beenden“). Testen: per Siri
    („Sprechen mit Mumble“), als Aktionstaste (*Einstellungen > Aktionstaste
    > Kurzbefehl > Sprechen ein/aus*) und bei gesperrtem Bildschirm. Ohne
    Verbindung antwortet er „Nicht verbunden“.
12. **Systemsprechtaste (nur mit Schalter):** Mit
    `MUMBLE_PUSH_TO_TALK=YES` erzeugt und Capability im Portal: Nach dem
    Verbinden zeigt der Sperrbildschirm bzw. die Dynamic Island einen
    Sprechknopf; Halten sendet. Im Protokoll steht „System push-to-talk:
    channel joined“; bei „joining failed“ die Meldung schicken.
    Prüfen, ob Hören dabei unverändert weiterläuft.
13. **Release-Build:** *Product > Scheme > Edit Scheme > Run > Build
    Configuration: Release*, starten: Läuft flüssig, App-Icon ist der
    Funkmast. Danach wieder auf Debug stellen. Der Upload nach TestFlight
    steht in `TESTFLIGHT.de.md`.

## 6. Fehler und Protokolle zurückmelden

- **Baufehler in Xcode:** Im *Issue Navigator* (⌘5) die Meldungen
  markieren, kopieren und schicken; oder im *Report Navigator* (⌘9) den
  Build öffnen und *Export* wählen.
- **Protokoll der App:** Zahnrad (Serverliste oder Serveransicht) >
  „Protokoll“, dann Teilen-Knopf, z. B. per Mail oder AirDrop an den Mac.
- **Konsole:** Läuft die App aus Xcode, steht alles unten im
  Debug-Bereich (⇧⌘Y). Ohne Xcode: Konsolen-App auf dem Mac, iPhone
  links wählen, nach `de.dl4ste.mumble` filtern.
- **Absturz:** Xcode hält an der Stelle an; den Stack im *Debug
  Navigator* (⌘7) kopieren. Sonst *Window > Devices and Simulators* >
  iPhone > *View Device Logs*.
- Dazu immer: Serverversion, ob WLAN oder Mobilfunk, und was zu hören
  bzw. nicht zu hören war.
