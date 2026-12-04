# TestFlight: uploading and distributing a build

German version: [TESTFLIGHT.de.md](TESTFLIGHT.de.md)

Short guide for the first upload of the app to App Store Connect and
distribution via TestFlight. Before that, the app should run on your own
iPhone as described in `TESTING-MAC.md`.

## 0. Requirements

- Membership in the **Apple Developer Program** (USD 99/year). A free
  personal team cannot upload anything.
- Xcode 26 or later, signed in with the same Apple ID
  (*Xcode > Settings > Accounts*).
- `App/project.yml` contains the bundle ID (`de.dl4ste.mumble`), version
  (`MARKETING_VERSION`, currently 0.5.0) and build number
  (`CURRENT_PROJECT_VERSION`). Optionally enter `DEVELOPMENT_TEAM` there
  with the team ID (found under developer.apple.com > Account >
  Membership); then the team does not have to be chosen again after every
  `xcodegen generate`.

## 1. Settle the app name

The name "Mumble" is taken by the official app in the store, and the BSD
license grants no rights to the name or logo of the Mumble project. The
name in App Store Connect must be unique across the whole store and is
already needed for TestFlight.

So **decide on a working name** before creating the app (e.g. following
the pattern "… for Mumble") and, if the app is to become public later,
ask the Mumble project first. The name in App Store Connect is
independent of the name under the icon (`CFBundleDisplayName` in
`App/project.yml`, currently "Mumble"); for a release, both should match
the chosen name. The icon is a neutral placeholder (radio mast) without
the Mumble logo.

## 2. Create the app in App Store Connect

1. Register the bundle ID: with automatic signing, Xcode creates the App
   ID itself on the first archive. Otherwise create an App ID with
   `de.dl4ste.mumble` under developer.apple.com > *Certificates,
   Identifiers & Profiles > Identifiers > +*.
2. appstoreconnect.apple.com > *Apps > + > New App*:
   - platform iOS, name: the working name from step 1,
   - primary language English (the app also contains German), bundle ID
     `de.dl4ste.mumble`,
   - SKU: anything, e.g. `dl4ste-mumble-ios`,
   - user access: full access.
3. Under *App Privacy*, state "Data Not Collected" (see section 6).

## 3. Create the archive

```sh
cd App
xcodegen generate
open Mumble.xcodeproj
```

1. For every upload, increase `CURRENT_PROJECT_VERSION` in
   `App/project.yml` by one (App Store Connect rejects a build number
   that has already been uploaded), and for new features also
   `MARKETING_VERSION`. Then run `xcodegen generate`.
2. At the top, choose **Any iOS Device (arm64)** as the destination (not
   the connected iPhone and not the simulator).
3. *Product > Archive*. The archive uses the release configuration: Swift
   with `-O`, libopus with `-Os`, without libopus's debug warning.
4. After the build, the *Organizer* opens (otherwise *Window >
   Organizer*).

## 4. Upload

1. In the Organizer, choose the archive, *Distribute App*.
2. *App Store Connect* > *Upload* (or "TestFlight & App Store").
3. Confirm automatic signing; Xcode creates the certificate and profile
   for distribution.
4. After the upload, Apple processes the build (usually 5 to 30 minutes);
   an email reports when it is done. Xcode shows upload errors (e.g. a
   missing icon, an invalid Info.plist) directly.

## 5. TestFlight

- **Internal testers** (members of your own team in App Store Connect, up
  to 100): under *TestFlight > Internal Testing*, create a group, add
  testers, assign the build. No review needed; the testers install via the
  "TestFlight" app.
- **External testers** (by email or public link, up to 10,000): the first
  build of a version goes through a short beta review. For this, fill in
  under *Test Information*: description, feedback email address, privacy
  policy URL, contact details and a **test account**: the address of a
  reachable Mumble server (e.g. your own test server), so that the
  reviewers can try the app.
- Note for the review (field "Review Notes"): The app is a voice client
  for Mumble servers. The background mode "audio" keeps receiving and
  transmitting going while the screen is locked, as with two-way radio;
  the microphone is only transmitted while transmitting.
- TestFlight builds run for 90 days.

## 6. Privacy and export information

**Privacy manifest** (`App/Mumble/PrivacyInfo.xcprivacy`): no tracking,
no collected data types. The only API with a required reason that the app
uses is `UserDefaults` (reason `CA92.1`: settings, known server
certificates, only within the app). Voice, user name and messages go
exclusively to the server that the user enters, not to the developer or
to third parties on the developer's behalf. Therefore "Data Not
Collected" in App Store Connect.

**Export compliance** (`ITSAppUsesNonExemptEncryption = NO` in
`App/project.yml`): The app uses encryption exclusively to protect its
own connection and only with recognized standard algorithms: TLS via
Apple's Network.framework, AES-128 in OCB2 mode for voice (required by
the Mumble protocol, AES from CommonCrypto) as well as RSA, SHA-256,
PBKDF2 and AES for client certificates (swift-crypto/BoringSSL). None of
this is proprietary, and the entire source code is public (BSD); under
the US export regulations (EAR § 734.3(b)(3), § 742.15(b)) the app is
therefore not subject to the documentation requirement. That is why App
Store Connect does not ask during upload.

Limitation: Apple formally classifies the app's own standard algorithms,
in addition to the system's encryption, as "non-exempt" if the app is
offered in **France**; there Apple then requires a declaration under
French law. For TestFlight and a store listing without France, the
setting above is sufficient. If the app is to appear in France, set the
value to `YES` and answer the questions in App Store Connect ("standard
encryption algorithms"). This is an assessment, not legal advice.

## 7. System push-to-talk button (optional)

The talk button on the Lock Screen and in the Dynamic Island via Apple's
Push to Talk framework is off by default. To turn it on:

1. developer.apple.com > *Identifiers* > App ID `de.dl4ste.mumble` >
   enable the capability **Push to Talk** and save.
2. Generate the project with the switch:
   ```sh
   cd App && MUMBLE_PUSH_TO_TALK=YES xcodegen generate
   ```
   This adds the entitlement `com.apple.developer.push-to-talk` and the
   background mode `push-to-talk` (`App/pushtotalk.yml`).
3. Archive again. Without the capability in the portal, signing fails;
   then generate without the switch.

Without the switch, the shortcut "Talk On/Off" is available as a
replacement (Siri, Shortcuts, Action button), plus the headset button.

## 8. Before a release in the store (milestone 6)

Open: final name and icon, store texts and screenshots, privacy policy
URL, license texts of the dependencies in the app, accessibility and
iPad layout.
