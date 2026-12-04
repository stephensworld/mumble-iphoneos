# TestFlight: Build hochladen und verteilen

Englische Fassung: [TESTFLIGHT.md](TESTFLIGHT.md)

Kurzanleitung für den ersten Upload der App nach App Store Connect und
die Verteilung über TestFlight. Vorher sollte die App nach
`TESTEN-MAC.md` auf dem eigenen iPhone laufen.

## 0. Voraussetzungen

- Mitgliedschaft im **Apple Developer Program** (99 USD/Jahr). Mit einem
  kostenlosen persönlichen Team lässt sich nichts hochladen.
- Xcode 26 oder neuer, angemeldet mit derselben Apple-ID
  (*Xcode > Settings > Accounts*).
- In `App/project.yml` stehen Bundle-ID (`de.dl4ste.mumble`), Version
  (`MARKETING_VERSION`, derzeit 0.5.0) und Build-Nummer
  (`CURRENT_PROJECT_VERSION`). Optional dort `DEVELOPMENT_TEAM` mit der
  Team-ID eintragen (zu finden unter developer.apple.com > Account >
  Membership), dann muss das Team nicht nach jedem `xcodegen generate`
  neu gewählt werden.

## 1. Name der App klären

Der Name „Mumble“ ist durch die offizielle App im Store belegt, und die
BSD-Lizenz gibt kein Recht am Namen oder Logo des Mumble-Projekts. Der Name
in App Store Connect muss im ganzen Store eindeutig sein und wird schon für
TestFlight gebraucht.

Deshalb vor dem Anlegen einen **Arbeitsnamen festlegen** (z. B. nach dem
Muster „… für Mumble“) und, falls die App später öffentlich werden soll,
das Mumble-Projekt vorher fragen. Der Name in App Store Connect ist
unabhängig vom Namen unter dem Icon (`CFBundleDisplayName` in
`App/project.yml`, derzeit „Mumble“); für eine Veröffentlichung sollten
beide zum gewählten Namen passen. Das Icon ist ein neutraler Platzhalter
(Funkmast) ohne Mumble-Logo.

## 2. App in App Store Connect anlegen

1. Bundle-ID registrieren: Bei automatischer Signierung legt Xcode die
   App-ID beim ersten Archiv selbst an. Sonst unter developer.apple.com >
   *Certificates, Identifiers & Profiles > Identifiers > +* eine App-ID mit
   `de.dl4ste.mumble` anlegen.
2. appstoreconnect.apple.com > *Apps > + > Neue App*:
   - Plattform iOS, Name: der Arbeitsname aus Schritt 1,
   - Primäre Sprache Deutsch, Bundle-ID `de.dl4ste.mumble`,
   - SKU: frei wählbar, z. B. `dl4ste-mumble-ios`,
   - Benutzerzugriff: Vollzugriff.
3. Unter *App-Datenschutz* „Es werden keine Daten erfasst“ angeben (siehe
   Abschnitt 6).

## 3. Archiv erstellen

```sh
cd App
xcodegen generate
open Mumble.xcodeproj
```

1. Für jeden Upload `CURRENT_PROJECT_VERSION` in `App/project.yml` um eins
   erhöhen (App Store Connect lehnt eine schon hochgeladene Build-Nummer
   ab), bei neuen Funktionen auch `MARKETING_VERSION`. Danach
   `xcodegen generate`.
2. Oben als Ziel **Any iOS Device (arm64)** wählen (nicht das angeschlossene
   iPhone und nicht den Simulator).
3. *Product > Archive*. Das Archiv nutzt die Release-Konfiguration: Swift
   mit `-O`, libopus mit `-Os`, ohne den Debug-Hinweis von libopus.
4. Nach dem Bauen öffnet sich der *Organizer* (sonst *Window > Organizer*).

## 4. Hochladen

1. Im Organizer das Archiv wählen, *Distribute App*.
2. *App Store Connect* > *Upload* (bzw. „TestFlight & App Store“).
3. Automatische Signierung bestätigen; Xcode erstellt Zertifikat und
   Profil für die Verteilung.
4. Nach dem Upload verarbeitet Apple den Build (meist 5 bis 30 Minuten);
   eine Mail meldet das Ende. Fehler beim Hochladen (z. B. fehlendes Icon,
   ungültige Info.plist) zeigt Xcode direkt an.

## 5. TestFlight

- **Interne Tester** (Mitglieder des eigenen Teams in App Store Connect,
  bis 100): unter *TestFlight > Interne Tests* eine Gruppe anlegen, Tester
  hinzufügen, Build zuordnen. Kein Review nötig; die Tester installieren
  über die App „TestFlight“.
- **Externe Tester** (per Mail oder öffentlichem Link, bis 10 000): Der
  erste Build einer Version geht durch eine kurze Beta-Prüfung. Dafür unter
  *Testinformationen* ausfüllen: Beschreibung, Feedback-Mailadresse,
  Datenschutz-URL, Kontaktdaten und einen **Testzugang**: Adresse eines
  erreichbaren Mumble-Servers (z. B. ein eigener Testserver), damit die
  Prüfer die App ausprobieren können.
- Hinweis für die Prüfung (Feld „Hinweise zur Prüfung“): Die App ist ein
  Sprachclient für Mumble-Server. Hintergrundmodus „Audio“ hält Empfang und
  Senden bei gesperrtem Bildschirm aufrecht, wie bei Sprechfunk; das
  Mikrofon wird nur beim Senden übertragen.
- TestFlight-Builds laufen 90 Tage.

## 6. Angaben zu Datenschutz und Export

**Privacy Manifest** (`App/Mumble/PrivacyInfo.xcprivacy`): kein Tracking,
keine erfassten Datentypen. Als API mit Pflichtbegründung nutzt die App
nur `UserDefaults` (Grund `CA92.1`: Einstellungen, bekannte
Serverzertifikate, nur innerhalb der App). Stimme, Benutzername und
Nachrichten gehen ausschließlich an den Server, den der Benutzer selbst
einträgt, nicht an den Entwickler oder an Dritte in dessen Auftrag. In
App Store Connect daher „Es werden keine Daten erfasst“.

**Export-Compliance** (`ITSAppUsesNonExemptEncryption = NO` in
`App/project.yml`): Die App verwendet Verschlüsselung ausschließlich zum
Schutz der eigenen Verbindung und nur mit anerkannten Standardverfahren:
TLS über Apples Network.framework, AES-128 im OCB2-Modus für Sprache (vom
Mumble-Protokoll vorgegeben, AES aus CommonCrypto) sowie RSA, SHA-256,
PBKDF2 und AES für Client-Zertifikate (swift-crypto/BoringSSL). Nichts
davon ist proprietär, und der gesamte Quellcode ist öffentlich (BSD); nach
den US-Exportregeln (EAR § 734.3(b)(3), § 742.15(b)) fällt die App damit
nicht unter die Dokumentationspflicht. Deshalb fragt App Store Connect beim
Upload nicht nach.

Einschränkung: Apple ordnet eigene Standardverfahren neben der
Verschlüsselung des Systems formal als „nicht ausgenommen“ ein, wenn die
App in **Frankreich** angeboten wird; dort verlangt Apple dann eine
Erklärung nach französischem Recht. Für TestFlight und einen Store-Eintrag
ohne Frankreich genügt die Angabe oben. Soll die App in Frankreich
erscheinen, den Wert auf `YES` setzen und die Fragen in App Store Connect
(„Standardverschlüsselungsalgorithmen“) beantworten. Das ist eine
Einschätzung, keine Rechtsberatung.

## 7. Systemsprechtaste (optional)

Die Sprechtaste auf dem Sperrbildschirm und in der Dynamic Island über
Apples Push-to-Talk-Framework ist standardmäßig aus. Zum Einschalten:

1. developer.apple.com > *Identifiers* > App-ID `de.dl4ste.mumble` >
   Capability **Push to Talk** aktivieren und speichern.
2. Projekt mit Schalter erzeugen:
   ```sh
   cd App && MUMBLE_PUSH_TO_TALK=YES xcodegen generate
   ```
   Das trägt das Entitlement `com.apple.developer.push-to-talk` und den
   Hintergrundmodus `push-to-talk` ein (`App/pushtotalk.yml`).
3. Neu archivieren. Ohne die Capability im Portal scheitert die
   Signierung; dann ohne Schalter erzeugen.

Ohne den Schalter steht als Ersatz der Kurzbefehl „Sprechen ein/aus“
bereit (Siri, Kurzbefehle, Aktionstaste), dazu die Headset-Taste.

## 8. Vor einer Veröffentlichung im Store (Meilenstein 6)

Offen: endgültiger Name und Icon, Store-Texte und Bildschirmfotos,
Datenschutz-URL, Lizenztexte der Abhängigkeiten in der App,
Barrierefreiheit und iPad-Layout.
