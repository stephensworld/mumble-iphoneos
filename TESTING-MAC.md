# Trying the app on the iPhone (milestone 5)

German version: [TESTEN-MAC.md](TESTEN-MAC.md)

The app manages a server list and client certificates, connects, shows
channels and users, changes channels, plays voice, transmits (push to
talk, voice activation, continuous) and exchanges text messages. Since
milestone 5 it keeps running in the background, reconnects by itself
after connection losses and network changes, and transmitting can be
toggled with the headset button and a shortcut. Uploading to TestFlight:
`TESTFLIGHT.md`.

The UI follows the system language: English, or German on a device set
to German (the German guide uses the German labels).

You need: a Mac with Xcode 26 or later, an iPhone with iOS 17 or later,
a USB cable, a Mumble server (1.5 or older) and a Mumble desktop client
as the other end to talk to.

## 1. Get the code

```sh
git clone --branch swift https://github.com/stephensworld/mumble-iphoneos.git
cd mumble-iphoneos
```

(If the folder already exists: `git fetch && git checkout swift && git pull`.)

Optional, to check the core: `swift test` (all tests green).

## 2. Generate and open the project

Install XcodeGen once if `xcodegen --version` prints nothing:

```sh
brew install xcodegen
```

Then:

```sh
cd App
xcodegen generate
open Mumble.xcodeproj
```

Run `xcodegen generate` again after changes to `project.yml` or after a
`git pull` with new files. The system push-to-talk button (Push to Talk
framework) is off; it is turned on with
`MUMBLE_PUSH_TO_TALK=YES xcodegen generate`, which requires a capability
in the developer portal (`TESTFLIGHT.md`, section 7). (Since milestone 4
the project and folder are called `Mumble` instead of `MumbleTest`; the
old `MumbleTest.xcodeproj` can be deleted.)

## 3. Signing

1. In Xcode, select the project "Mumble" on the left, then target
   "Mumble" > *Signing & Capabilities*.
2. *Team*: choose your team (Stephan Eichmeier).
3. If Xcode reports that the bundle ID is taken: change
   `PRODUCT_BUNDLE_IDENTIFIER` in `App/project.yml` (e.g.
   `de.dl4ste.mumble.test`) and generate again. `DEVELOPMENT_TEAM` can
   also be set there permanently.

## 4. Run on the iPhone

1. Connect the iPhone, unlock it, "Trust This Computer".
2. The first time, turn on Developer Mode on the iPhone (*Settings >
   Privacy & Security > Developer Mode*, then restart).
3. At the top of Xcode, choose the iPhone as the destination, then
   *Product > Run* (⌘R).

## 5. What to check

1. **Connection:** In the server list, add a server with "+" (address,
   port, user name, password only if the server requires one) and tap it.
   With a self-signed certificate (common with Mumble), a dialog with the
   SHA-256 and SHA-1 fingerprints asks: "Trust" connects and remembers the
   decision for address:port, "Cancel" disconnects. On the next
   connection there is no question any more, unless the certificate has
   changed. At the top it says "Connected" and the fingerprint.
2. **Channel list:** Channels and users match the desktop client; changes
   (someone joins, leaves, moves) appear immediately.
3. **Changing channels:** Tap a channel. Your own name moves there, in the
   desktop client too.
4. **Listening:** Speak in the same channel on the desktop client. It can
   be heard on the iPhone, and the speaker gets a green wave symbol. Speak
   with two desktop clients at the same time: are both intelligible?
5. **Voice path:** The status line says "Voice: UDP" with the ping time.
   On cellular or on a Wi-Fi network that blocks UDP, it should say "TCP
   tunnel" after a few seconds, and audio should still come through.
6. **Duration:** Listen for 10 minutes and watch for dropouts. Note the
   "lost" and "late" counters in the status line.
7. **Background:** Send the app to the background and lock the screen:
   audio keeps playing (in detail in the milestone 5 section).

### Transmitting (milestone 3)

On the first connection, iOS asks for the microphone: allow it. The
transmit bar appears at the bottom. The log shows "Recording started" and
the microphone format.

1. **Push to talk (PTT):** Hold the large button and speak. It turns red,
   your own name gets the wave symbol, and the desktop client hears you
   clearly. Releasing ends immediately (on the desktop the talking symbol
   disappears without delay).
2. **Level:** The bar moves while you speak. If it stays completely
   empty: Settings (gear) > turn off "Low-Latency Recording", reconnect,
   report the result.
3. **Voice activation ("Voice"):** Speaking opens, silence closes after
   the hold time. The line in the level meter is the threshold; set it in
   the settings so that room noise stays below it.
4. **Continuous:** transmits without interruption.
5. **Echo:** Speaker mode (without headphones), the desktop speaks: does
   the desktop client hear itself back? For comparison, turn off "Echo
   Cancellation" in the settings and reconnect.
6. **Mute/deafen:** Buttons on the left and right. The desktop shows the
   microphone or speaker symbol; muted transmits nothing, deafened
   includes muted and hears nothing. "Undeafen" restores the previous
   state.
7. **Bluetooth and switching:** Speak with AirPods/a headset; unplug and
   plug in headphones while speaking. The log shows "Audio route …" and
   "Audio engine rebuilt"; afterwards transmitting and listening
   continue.
8. **Interruption:** Have someone call during the connection, or start
   Siri. Afterwards the log should show "Audio resumed after
   interruption" and everything should work again.
9. **Latency:** Desktop client in the same room; clap briefly into the
   iPhone and record it together with the desktop output; measure the
   distance between the two claps (target below 250 ms).
10. **Change bitrate and packet length** in the settings (e.g. 24 kbit/s,
    60 ms): the desktop client keeps hearing without dropouts.
11. **Bandwidth limit:** Set `bandwidth=32000` on the server (in
    `mumble-server.ini`, restart the server) and reconnect. The transmit
    settings then show "Server Limit 32 kbit/s" and "Effective 24 kbit/s,
    40 ms" (21 kbit/s over the tunnel); the desktop client keeps hearing
    without dropouts.

### Milestone 4: server list, certificates, settings, chat

On first launch, the app takes over the server last entered in the test
app as an entry.

1. **Server list:** Add, edit (swipe left or long press) and delete
   servers. After quitting the app (swipe it away in the app switcher)
   the entries are still there, and so is the password. On the right is
   the round-trip time in ms, below it version, users and bandwidth
   (compare with the desktop client); an unreachable server shows a Wi-Fi
   symbol with an exclamation mark. Pull down to ping again.
2. **Generate a certificate:** Gear > "Certificates" > "Generate New
   Certificate" with the user name. It gets the star (default). Connect:
   the status line shows "certificate …". Long press your own name >
   "Register". The desktop client shows the user as registered. Quit the
   app, restart, connect: still registered (check seal next to the name),
   no password needed.
3. **Import from the desktop client:** There, *Configure > Certificate
   Wizard > Export current certificate* (with or without a password), and
   put the `.p12` into the Files app via AirDrop or iCloud Drive. In the
   app, "Import (.p12)", choose the file, enter the password. Connect with
   the imported certificate as default (star): the server recognizes the
   registered desktop user. A wrong password reports "Wrong password."
4. **Export:** Swipe the certificate left > "Export", set a password,
   save in "Files". Import the file in the desktop client (*Certificate
   Wizard > Import a certificate*) or back into the app (delete it there
   first).
5. **Certificate per server:** In the server entry, choose a different
   one under "Client Certificate"; when connecting, its name appears in
   the status line.
6. **Known server certificates:** Gear > "Known Server Certificates"
   lists the trusted servers with their fingerprints. Delete one: on the
   next connection the question appears again.
7. **Settings:** Transmit mode, bitrate, packet length, threshold and
   hold time take effect immediately; volume changes playback audibly;
   echo cancellation and "Speaker Instead of Receiver" from the next
   connection. Everything is kept after restarting the app.
8. **Notification sounds:** turn them on; a text message, and someone
   entering your own channel, play a short sound.
9. **Channel view:** On the desktop client, mute/deafen yourself (gray
   symbol) and, as an admin, mute/deafen someone (red symbol); priority
   speaker and recording appear as well. Long press a channel >
   "Description and Info": short and long descriptions (long ones are
   loaded on demand) as text, without HTML leftovers.
10. **Text messages:** Speech bubble symbol at the top right. Send a
    message to your own channel: the desktop client shows it, including
    umlauts, `<`, `&` and line breaks. Messages from the desktop (also
    formatted, with a link or image) appear as plain text; unread ones are
    counted by a red dot on the symbol. Long press a user > "Private
    Message". The server's welcome message is the first message.
11. **Link:** Open `mumble://name@server:64738` in Safari: the app offers
    a new server entry with this data.

### Milestone 5: background, reconnecting, buttons

Keep the log open for all items or share it afterwards; it shows
"Network: …", "Disconnected: …", "New attempt in … s", "Reconnecting
(attempt n)" and "Reconnected". The other end is the desktop client
again.

1. **30 minutes locked:** Connect, lock the screen, leave the iPhone
   alone. Speak on the desktop every few minutes: audio comes through the
   whole time. Then unlock: still "Connected", no gap in the log. Note the
   battery usage in *Settings > Battery*. While connected, the orange
   microphone indicator stays on (also on the Home Screen and when nobody
   transmits): the input runs for the whole session, which is what makes
   iOS keep the app alive. Right after "Background" the log shows "Audio
   (background): engine running, …, capture on, …". If it says "engine
   stopped", or the log shows "Audio: configuration change #n: engine
   stopped", "Audio engine restarted (…)" or "Audio: session activation
   failed", please report it with the log.
2. **Wi-Fi → cellular:** Connected via Wi-Fi, screen locked, then leave
   the Wi-Fi or turn it off at the router (the Wi-Fi symbol in Control
   Center only disconnects, that is enough too). Expected: "Network:
   Cellular", "Network change, reconnecting" and after a few seconds
   "Reconnected"; in the desktop client the user disappears briefly and
   comes back into the same channel. "Mute" or "Deafen" set in the app
   beforehand is kept.
3. **Cellular → Wi-Fi:** Back on Wi-Fi: the app switches to Wi-Fi by
   itself (reconnects, so as not to use mobile data).
4. **No network:** Airplane mode on: "Waiting for network…", no
   attempts. Airplane mode off: an attempt right away, then connected.
5. **Restart the server:** Stop the Mumble server. The status line shows
   "Connection lost", attempt 1, 2, 3 … with increasing waiting times
   (about 1, 2, 4, 8 s up to at most 60 s); "Now" cuts it short. Start the
   server again: the app is back at the latest after the waiting time.
   "Disconnect" ends the waiting.
6. **No reconnecting:** Kick the app from the desktop (as an admin): it
   goes back to the server list and shows the reason. The same with a
   wrong password. A typo in the address reports an error immediately
   instead of trying forever.
7. **Call:** Have someone call during the connection, answer, hang up
   after a minute. Afterwards listening and transmitting work again
   ("Audio resumed after interruption", possibly "Reconnected"). If
   "Audio Paused" stays, open the app or tap "Resume", and report whether
   that was necessary. The same with Siri and with a voice message in
   another app.
8. **Other audio app:** Start the Music app and stop it again: the app
   takes over again afterwards (or at the latest when it is opened).
9. **Headset button:** Settings > turn on "Headset Button Toggles
   Transmitting", transmit mode "PTT". With AirPods (press the stem) or
   wired headphones with a remote, press once: transmitting on (red
   button, the desktop hears you); again: off. Also with the screen
   locked. The Lock Screen shows a playback tile with the channel name;
   its play/pause button toggles as well. Please report which headsets
   work and which do not. The volume buttons are deliberately not used.
10. **Maximum duration:** Settings > Maximum Duration 30 s, transmit via
    the headset button and wait: after 30 s transmitting stops by itself
    ("Transmitting stopped after the time limit").
11. **Shortcut:** In the Shortcuts app, the action "Talk On/Off" (and
    "Stop Transmitting") appears under "Mumble". Test it: via Siri ("Talk
    with Mumble"), as the Action button (*Settings > Action Button >
    Shortcut > Talk On/Off*) and with the screen locked. Without a
    connection it answers "Not connected".
12. **System push-to-talk button (only with the switch):** Generated with
    `MUMBLE_PUSH_TO_TALK=YES` and the capability enabled in the portal:
    after connecting, the Lock Screen or Dynamic Island shows a talk
    button; holding it transmits. The log shows "System push-to-talk:
    channel joined"; on "joining failed" send the message. Check whether
    listening continues unchanged.
13. **Release build:** *Product > Scheme > Edit Scheme > Run > Build
    Configuration: Release*, run: runs smoothly, the app icon is the radio
    mast. Switch back to Debug afterwards. The upload to TestFlight is
    described in `TESTFLIGHT.md`.

## 6. Reporting errors and logs

- **Build errors in Xcode:** In the *Issue Navigator* (⌘5), select the
  messages, copy and send them; or open the build in the *Report
  Navigator* (⌘9) and choose *Export*.
- **App log:** Gear (server list or server view) > "Log", then the share
  button, e.g. by mail or AirDrop to the Mac.
- **Console:** When the app runs from Xcode, everything appears in the
  debug area at the bottom (⇧⌘Y). Without Xcode: Console app on the Mac,
  choose the iPhone on the left, filter for `de.dl4ste.mumble`.
- **Crash:** Xcode stops at the location; copy the stack from the *Debug
  Navigator* (⌘7). Otherwise *Window > Devices and Simulators* > iPhone >
  *View Device Logs*.
- Always include: server version, whether Wi-Fi or cellular, and what
  could or could not be heard.
