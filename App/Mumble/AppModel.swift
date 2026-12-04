// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import AudioToolbox
import Foundation
import MumbleKit
import Observation

/// Zustand der App: Verbindung, Client, Server-Zustand, Audio, Chat.
@MainActor
@Observable
final class AppModel {
    // MARK: Senden

    private(set) var isPushToTalkPressed = false
    /// Eigene Übertragung läuft.
    private(set) var isTransmitting = false
    /// Mikrofonpegel in dBFS.
    private(set) var inputLevel: Float = -96
    private(set) var microphoneAvailable = false
    /// Tatsächlich verwendete Bitrate und Paketlänge nach der
    /// Bandbreitengrenze des Servers (`nil`: nicht verbunden).
    private(set) var effectiveBitrate: Int?
    private(set) var effectivePacketMilliseconds: Int?
    /// Bandbreitengrenze des Servers in Bit/s.
    private(set) var bandwidthLimit: Int?

    var isSelfMuted: Bool { server.ownUser?.isSelfMuted ?? false }
    var isSelfDeafened: Bool { server.ownUser?.isSelfDeafened ?? false }

    // MARK: Anzeige

    private(set) var connectionState: ConnectionState = .idle
    private(set) var server = ServerState()
    private(set) var voiceStatus: VoiceStatus?
    private(set) var certificateFingerprint: String?
    /// Name des verbundenen Servers für Titel und Meldungen.
    private(set) var serverName: String?
    /// Verwendetes Client-Zertifikat (Anzeigename), falls eins gewählt ist.
    private(set) var clientCertificateName: String?
    /// Offene Rückfrage zu einem unbekannten oder geänderten Serverzertifikat.
    private(set) var trustRequest: TrustRequest?
    private(set) var audioError: String?
    /// Geöffneter `mumble://`-Link, den die Serverliste als neuen Eintrag anbietet.
    var incomingLink: MumbleURL?
    /// Fehler beim Lesen eines geöffneten Links, zur Anzeige.
    var linkError: String?
    let log = AppLog()

    // MARK: Chat

    private(set) var messages: [ChatMessage] = []
    /// Ungelesene Nachrichten anderer seit dem letzten Öffnen des Chats.
    private(set) var unreadCount = 0
    /// Chat wird gerade angezeigt (dann zählt nichts als ungelesen).
    var isChatVisible = false {
        didSet { if isChatVisible { unreadCount = 0 } }
    }
    private let maximumMessages = 500

    /// Verbindung läuft oder wird aufgebaut.
    var isSessionActive: Bool {
        switch connectionState {
        case .connecting, .synchronizing, .connected: true
        case .idle, .disconnected: false
        }
    }

    var lastDisconnectReason: String? {
        if case .disconnected(let reason) = connectionState { return reason }
        return nil
    }

    // MARK: Verbindung

    private var client: MumbleClient?
    private var output: VoiceAudioEngine?
    private var tasks: [Task<Void, Never>] = []
    private var trustContinuation: CheckedContinuation<Bool, Never>?
    let trustStore = UserDefaultsCertificateStore()

    /// Verbindet mit einem Eintrag der Serverliste.
    func connect(to favorite: ServerFavorite, password: String?) {
        guard !isSessionActive else { return }
        let favorite = favorite.normalized()
        guard favorite.isValid else {
            log.add("Eintrag unvollständig: \(favorite.validationError ?? "?")")
            return
        }
        // Reste einer vom Server beendeten Verbindung abräumen.
        releaseClient()
        server = ServerState()
        voiceStatus = nil
        certificateFingerprint = nil
        audioError = nil
        messages = []
        unreadCount = 0
        serverName = favorite.displayName
        connectionState = .connecting
        log.add("Verbinde mit \(favorite.address) als \(favorite.username)")

        let identity = resolveIdentity(hash: favorite.certificateHash ?? AppSettings.defaultCertificateHash)
        clientCertificateName = identity?.info.displayName

        var configuration = ClientConfiguration(
            username: favorite.username,
            password: (password?.isEmpty ?? true) ? nil : password,
            tokens: favorite.accessTokens,
            release: "Mumble für iOS (MumbleKit-Swift)",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        configuration.pingInterval = .seconds(5)

        // Wie Desktop-Mumble: vom System bestätigte Zertifikate sofort,
        // sonst einmal nachfragen und die Entscheidung pro Host:Port merken.
        let trust = ServerTrustPolicy.trustOnFirstUse(store: trustStore) { [weak self] chain, previous in
            await self?.requestTrust(for: chain, previousFingerprint: previous) ?? false
        }
        let client = MumbleClient.network(host: favorite.host, port: favorite.port, configuration: configuration,
                                          identity: identity?.identity, trustPolicy: trust)
        self.client = client
        client.transmitSettings = AppSettings.transmitSettings
        let output = VoiceAudioEngine(options: AppSettings.audioOptions)
        self.output = output
        isPushToTalkPressed = false
        isTransmitting = false
        microphoneAvailable = false

        tasks.append(Task {
            for await state in client.connectionStates {
                self.connectionStateChanged(state)
            }
        })
        tasks.append(Task {
            for await snapshot in await client.session.snapshots() {
                self.server = snapshot
            }
        })
        tasks.append(Task {
            for await event in await client.session.events() {
                self.handle(event)
            }
        })
        tasks.append(Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                let status = await client.voiceStatus()
                if status.path != self.voiceStatus?.path {
                    self.log.add("Sprachweg: \(Self.describe(status.path))")
                }
                self.voiceStatus = status
            }
        })
        tasks.append(Task {
            do {
                await output.setVolume(AppSettings.playbackVolume)
                try await output.start(playing: client.voiceFrames)
                self.log.add("Audioausgabe gestartet")
            } catch {
                self.audioError = error.localizedDescription
                self.log.add("Audioausgabe fehlgeschlagen: \(error.localizedDescription)")
            }
            await self.startMicrophone(client: client, engine: output)
        })
        tasks.append(Task {
            for await event in output.events {
                self.logAudioEvent(event)
            }
        })
        tasks.append(Task {
            // Pegel und Sendezustand etwa 20-mal pro Sekunde. (Die Ströme des
            // Transmitters liest der Client selbst.)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                self.inputLevel = client.transmitter.level
                let active = client.transmitter.isTransmitting
                if active != self.isTransmitting { self.isTransmitting = active }
                let effective = client.effectiveTransmitSettings
                if effective.bitrate != self.effectiveBitrate { self.effectiveBitrate = effective.bitrate }
                let packetMs = effective.framesPerPacket * 10
                if packetMs != self.effectivePacketMilliseconds { self.effectivePacketMilliseconds = packetMs }
                let limit = client.transmitter.bandwidthLimit
                if limit != self.bandwidthLimit { self.bandwidthLimit = limit }
            }
        })
        tasks.append(Task {
            do {
                try await client.connect()
            } catch {
                self.log.add("Verbindung fehlgeschlagen: \(error)")
            }
        })
    }

    /// Client-Identität aus dem Schlüsselbund.
    private func resolveIdentity(hash: String?) -> StoredIdentity? {
        guard let hash else { return nil }
        do {
            if let identity = try IdentityKeychain.identity(hash: hash) {
                log.add("Client-Zertifikat: \(identity.info.displayName) (\(identity.info.sha1Fingerprint))")
                return identity
            }
            log.add("Client-Zertifikat \(hash) nicht gefunden, verbinde ohne")
        } catch {
            log.add("Schlüsselbund nicht lesbar: \(error)")
        }
        return nil
    }

    // MARK: Einstellungen

    /// Nach einer Änderung in den Einstellungen: Sendewerte und Lautstärke
    /// auf die laufende Verbindung anwenden. Audiooptionen wirken beim
    /// nächsten Verbinden.
    func settingsChanged() {
        let settings = AppSettings.transmitSettings
        if settings.mode != .pushToTalk { isPushToTalkPressed = false }
        client?.transmitSettings = settings
        if let output {
            let volume = AppSettings.playbackVolume
            Task { await output.setVolume(volume) }
        }
    }

    // MARK: Senden

    /// Sprechtaste gedrückt halten (`true`) oder loslassen.
    func setPushToTalk(_ pressed: Bool) {
        guard pressed != isPushToTalkPressed else { return }
        isPushToTalkPressed = pressed
        client?.setTransmitting(pressed)
    }

    func toggleSelfMute() {
        guard let client else { return }
        let muted = !isSelfMuted
        Task {
            do { try await client.setSelfMute(muted) } catch { self.log.add("Stumm fehlgeschlagen: \(error)") }
        }
    }

    func toggleSelfDeaf() {
        guard let client else { return }
        let deafened = !isSelfDeafened
        Task {
            do { try await client.setSelfDeaf(deafened) } catch { self.log.add("Taub fehlgeschlagen: \(error)") }
        }
    }

    private func startMicrophone(client: MumbleClient, engine: VoiceAudioEngine) async {
        guard await VoiceAudioEngine.requestRecordPermission() else {
            log.add("Keine Mikrofon-Berechtigung: nur Empfang (Einstellungen > Datenschutz > Mikrofon)")
            audioError = "Keine Mikrofon-Berechtigung"
            return
        }
        do {
            try await engine.startCapture({ samples in
                client.processMicrophone(samples)
            }, stopped: {
                client.endTransmission()
            })
            microphoneAvailable = true
            let options = AppSettings.audioOptions
            log.add("Aufnahme gestartet (Voice Processing \(options.voiceProcessing ? "an" : "aus"), "
                    + "\(options.lowLatencyCapture ? "Sink" : "Tap"))")
        } catch {
            audioError = error.localizedDescription
            log.add("Aufnahme fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func logAudioEvent(_ event: VoiceAudioEngine.Event) {
        switch event {
        case .interruptionBegan:
            log.add("Audio unterbrochen")
            setPushToTalk(false)
        case .interruptionEnded(let resumed):
            log.add(resumed ? "Audio nach Unterbrechung fortgesetzt" : "Unterbrechung beendet, Audio angehalten")
        case .routeChanged(let reason, let output):
            log.add("Audioweg: \(reason) → \(output)")
        case .rebuilt:
            log.add("Audio-Engine neu aufgebaut")
        case .captureFormat(let rate, let channels):
            log.add("Mikrofon: \(Int(rate)) Hz, \(channels) Kanal/Kanäle")
        case .error(let message):
            audioError = message
            log.add("Audiofehler: \(message)")
        }
    }

    func disconnect() {
        log.add("Trenne")
        releaseClient()
        connectionState = .disconnected(reason: nil)
    }

    // MARK: Chat und Aktionen

    /// Sendet eine Textnachricht und nimmt sie in den Verlauf auf.
    func sendText(_ text: String, to target: TextMessageTarget) {
        guard let client else { return }
        Task {
            do {
                let message = try await client.sendTextMessage(text, to: target)
                self.append(message)
            } catch ClientError.messageTooLong(let limit) {
                self.log.add("Nachricht zu lang (höchstens \(limit) Zeichen)")
                self.append(self.notice("Nachricht nicht gesendet: länger als \(limit) Zeichen"))
            } catch {
                self.log.add("Nachricht nicht gesendet: \(error)")
                self.append(self.notice("Nachricht nicht gesendet: \(error)"))
            }
        }
    }

    /// Fordert die Beschreibung eines Kanals an, wenn sie nur als Hash bekannt ist.
    func loadDescription(of channel: Channel) {
        guard let client, channel.description == nil, channel.descriptionHash != nil else { return }
        Task { try? await client.requestChannelDescription(channel.id) }
    }

    /// Registriert den eigenen Benutzer mit dem aktuellen Zertifikat.
    func registerSelf() {
        guard let client else { return }
        log.add("Registriere \(server.ownUser?.name ?? "")")
        Task {
            do { try await client.registerSelf() } catch { self.log.add("Registrieren fehlgeschlagen: \(error)") }
        }
    }

    func join(_ channel: Channel) {
        guard let client, channel.id != server.ownUser?.channelID else { return }
        log.add("Wechsle in Kanal \(channel.name) (\(channel.id))")
        Task {
            do {
                try await client.joinChannel(channel.id)
            } catch {
                self.log.add("Kanalwechsel fehlgeschlagen: \(error)")
            }
        }
    }

    private func append(_ message: ChatMessage) {
        messages.append(message)
        if messages.count > maximumMessages { messages.removeFirst(messages.count - maximumMessages) }
        if !message.isOwn && !isChatVisible { unreadCount += 1 }
    }

    /// Hinweis im Chat (vom Programm, nicht vom Server).
    private func notice(_ text: String) -> ChatMessage {
        ChatMessage(senderSession: nil, senderName: serverName ?? "Server", text: text, html: text,
                    kind: .server, isOwn: false)
    }

    // MARK: Serverzertifikat

    struct TrustRequest: Identifiable {
        let id = UUID()
        let chain: ServerCertificateChain
        /// Bisher für Host:Port gespeicherter Fingerabdruck, wenn das
        /// Zertifikat sich geändert hat.
        let previousFingerprint: String?
    }

    /// Zeigt den Dialog und wartet auf „Vertrauen“ oder „Abbrechen“.
    private func requestTrust(for chain: ServerCertificateChain, previousFingerprint: String?) async -> Bool {
        log.add("Serverzertifikat nicht vom System bestätigt (\(chain.systemTrustError ?? "?")), SHA-256 \(chain.sha256Fingerprint ?? "?")")
        answerTrust(false)
        return await withCheckedContinuation { continuation in
            trustContinuation = continuation
            trustRequest = TrustRequest(chain: chain, previousFingerprint: previousFingerprint)
        }
    }

    func answerTrust(_ trusted: Bool) {
        let continuation = trustContinuation
        trustContinuation = nil
        if trustRequest != nil {
            log.add(trusted ? "Zertifikat vertraut" : "Zertifikat abgelehnt")
        }
        trustRequest = nil
        continuation?.resume(returning: trusted)
    }

    /// Beendet alle Aufgaben der Verbindung und gibt Client und Audioausgabe frei.
    private func releaseClient() {
        answerTrust(false)
        let client = self.client
        let output = self.output
        for task in tasks { task.cancel() }
        tasks.removeAll()
        self.client = nil
        self.output = nil
        isPushToTalkPressed = false
        isTransmitting = false
        microphoneAvailable = false
        inputLevel = -96
        effectiveBitrate = nil
        effectivePacketMilliseconds = nil
        bandwidthLimit = nil
        guard client != nil || output != nil else { return }
        Task {
            client?.setTransmitting(false)
            client?.endTransmission()
            await client?.disconnect()
            await output?.stop()
        }
    }

    // MARK: Intern

    private func connectionStateChanged(_ state: ConnectionState) {
        switch state {
        case .synchronizing:
            certificateFingerprint = client?.serverCertificate?.sha256Fingerprint
            if let chain = client?.serverCertificate {
                log.add("Serverzertifikat \(chain.isTrustedBySystem ? "vom System bestätigt" : "vertraut"): \(chain.sha256Fingerprint ?? "?")")
            }
        case .connected:
            log.add("Verbunden, Server \(server.serverVersion?.description ?? "?")")
            if let welcome = server.configuration.welcomeText, !welcome.isEmpty {
                append(ChatMessage(senderSession: nil, senderName: serverName ?? "Server",
                                   text: TextMessageFormatter.plainText(fromHTML: welcome), html: welcome,
                                   kind: .server, isOwn: false))
            }
        case .disconnected(let reason):
            log.add("Getrennt\(reason.map { ": \($0)" } ?? "")")
            // Status-Abfrage, Empfang und Audioausgabe beenden.
            releaseClient()
        default:
            break
        }
        connectionState = state
    }

    private func handle(_ event: ServerEvent) {
        switch event {
        case .rejected(let type, let reason):
            log.add("Abgelehnt: \(reason ?? "") \(type.map { "\($0)" } ?? "")")
        case .userMoved(let session, let from, let to, _):
            if session == server.ownSession {
                log.add("Eigener Kanal jetzt \(server.channels[to]?.name ?? "\(to)")")
            } else if let own = server.ownUser?.channelID, to == own || from == own {
                playSound(to == own ? .userJoined : .userLeft)
            }
        case .userJoined(let session):
            if session != server.ownSession, server.users[session]?.channelID == server.ownUser?.channelID {
                playSound(.userJoined)
            }
        case .permissionDenied(let denied):
            let reason = denied.hasReason ? denied.reason : "\(denied.type)"
            log.add("Nicht erlaubt: \(reason)")
            append(notice("Nicht erlaubt: \(reason)"))
        case .textMessage(let received):
            let message = ChatMessage(received: received, state: server)
            log.add("Nachricht von \(message.senderName)")
            append(message)
            playSound(.message)
        default:
            break
        }
    }

    // MARK: Hinweistöne

    private enum Sound {
        case message, userJoined, userLeft

        /// Kurze Systemklänge von iOS.
        var systemSoundID: SystemSoundID {
            switch self {
            case .message: 1007
            case .userJoined: 1113
            case .userLeft: 1114
            }
        }
    }

    private func playSound(_ sound: Sound) {
        guard AppSettings.notificationSounds, connectionState == .connected else { return }
        AudioServicesPlaySystemSound(sound.systemSoundID)
    }

    static func describe(_ path: VoicePath) -> String {
        switch path {
        case .none: "noch kein Schlüssel"
        case .udp: "UDP"
        case .tunnel: "TCP-Tunnel"
        }
    }
}
