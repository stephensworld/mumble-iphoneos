// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleKit
import Observation

/// Zustand der Test-App: Verbindungsdaten, Client, Server-Zustand, Audio.
@MainActor
@Observable
final class AppModel {
    // MARK: Eingaben (werden gespeichert, außer dem Passwort)

    var host: String = UserDefaults.standard.string(forKey: "host") ?? "" {
        didSet { UserDefaults.standard.set(host, forKey: "host") }
    }
    var port: String = UserDefaults.standard.string(forKey: "port") ?? "64738" {
        didSet { UserDefaults.standard.set(port, forKey: "port") }
    }
    var username: String = UserDefaults.standard.string(forKey: "username") ?? "" {
        didSet { UserDefaults.standard.set(username, forKey: "username") }
    }
    var password: String = ""

    // MARK: Senden (Einstellungen werden gespeichert)

    var transmitMode: TransmitMode = TransmitMode(rawValue: UserDefaults.standard.string(forKey: "transmitMode") ?? "")
        ?? .pushToTalk {
        didSet {
            UserDefaults.standard.set(transmitMode.rawValue, forKey: "transmitMode")
            client?.setTransmitMode(transmitMode)
            if transmitMode != .pushToTalk { isPushToTalkPressed = false }
        }
    }
    /// Opus-Bitrate in kbit/s.
    var bitrateKbps: Int = UserDefaults.standard.object(forKey: "bitrateKbps") as? Int ?? 40 {
        didSet { UserDefaults.standard.set(bitrateKbps, forKey: "bitrateKbps"); applyTransmitSettings() }
    }
    /// Paketlänge in ms (10, 20, 40, 60).
    var packetMilliseconds: Int = UserDefaults.standard.object(forKey: "packetMilliseconds") as? Int ?? 20 {
        didSet { UserDefaults.standard.set(packetMilliseconds, forKey: "packetMilliseconds"); applyTransmitSettings() }
    }
    /// Schwelle der Sprachaktivierung in dBFS.
    var vadThreshold: Float = UserDefaults.standard.object(forKey: "vadThreshold") as? Float ?? -40 {
        didSet { UserDefaults.standard.set(vadThreshold, forKey: "vadThreshold"); applyTransmitSettings() }
    }
    /// Haltezeit der Sprachaktivierung in ms.
    var vadHoldMilliseconds: Int = UserDefaults.standard.object(forKey: "vadHoldMilliseconds") as? Int ?? 300 {
        didSet { UserDefaults.standard.set(vadHoldMilliseconds, forKey: "vadHoldMilliseconds"); applyTransmitSettings() }
    }
    /// Voice Processing (Echounterdrückung); wirkt beim nächsten Verbinden.
    var voiceProcessing: Bool = UserDefaults.standard.object(forKey: "voiceProcessing") as? Bool ?? true {
        didSet { UserDefaults.standard.set(voiceProcessing, forKey: "voiceProcessing") }
    }
    /// Aufnahme über Sink-Knoten (geringe Latenz) statt Tap; wirkt beim
    /// nächsten Verbinden.
    var lowLatencyCapture: Bool = UserDefaults.standard.object(forKey: "lowLatencyCapture") as? Bool ?? true {
        didSet { UserDefaults.standard.set(lowLatencyCapture, forKey: "lowLatencyCapture") }
    }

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
    /// Offene Rückfrage zu einem unbekannten oder geänderten Serverzertifikat.
    private(set) var trustRequest: TrustRequest?
    private(set) var audioError: String?
    let log = AppLog()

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

    var canConnect: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && UInt16(port) != nil
    }

    // MARK: Verbindung

    private var client: MumbleClient?
    private var output: VoiceAudioEngine?
    private var tasks: [Task<Void, Never>] = []
    private var trustContinuation: CheckedContinuation<Bool, Never>?

    func connect() {
        guard !isSessionActive, let portNumber = UInt16(port) else { return }
        // Reste einer vom Server beendeten Verbindung abräumen.
        releaseClient()
        let host = self.host.trimmingCharacters(in: .whitespaces)
        let username = self.username.trimmingCharacters(in: .whitespaces)
        server = ServerState()
        voiceStatus = nil
        certificateFingerprint = nil
        audioError = nil
        connectionState = .connecting
        log.add("Verbinde mit \(host):\(portNumber) als \(username)")

        var configuration = ClientConfiguration(
            username: username,
            password: password.isEmpty ? nil : password,
            release: "Mumble Test (MumbleKit-Swift)",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString
        )
        configuration.pingInterval = .seconds(5)

        // Wie Desktop-Mumble: vom System bestätigte Zertifikate sofort,
        // sonst einmal nachfragen und die Entscheidung pro Host:Port merken.
        let trust = ServerTrustPolicy.trustOnFirstUse(store: UserDefaultsCertificateStore()) { [weak self] chain, previous in
            await self?.requestTrust(for: chain, previousFingerprint: previous) ?? false
        }
        let client = MumbleClient.network(host: host, port: portNumber, configuration: configuration,
                                          trustPolicy: trust)
        self.client = client
        client.transmitSettings = makeTransmitSettings()
        let output = VoiceAudioEngine(options: .init(voiceProcessing: voiceProcessing,
                                                     lowLatencyCapture: lowLatencyCapture))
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
                self.logEvent(event)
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
                self.logAudioEvent(event, client: client, engine: output)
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

    private func makeTransmitSettings() -> TransmitSettings {
        TransmitSettings(
            mode: transmitMode,
            bitrate: bitrateKbps * 1_000,
            framesPerPacket: max(1, packetMilliseconds / 10),
            voiceActivation: .init(threshold: vadThreshold, minimumSNR: 10,
                                   holdFrames: max(0, vadHoldMilliseconds / 10))
        )
    }

    private func applyTransmitSettings() {
        client?.transmitSettings = makeTransmitSettings()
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
            log.add("Aufnahme gestartet (Voice Processing \(voiceProcessing ? "an" : "aus"), "
                    + "\(lowLatencyCapture ? "Sink" : "Tap"))")
        } catch {
            audioError = error.localizedDescription
            log.add("Aufnahme fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func logAudioEvent(_ event: VoiceAudioEngine.Event, client: MumbleClient, engine: VoiceAudioEngine) {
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
        case .disconnected(let reason):
            log.add("Getrennt\(reason.map { ": \($0)" } ?? "")")
            // Status-Abfrage, Empfang und Audioausgabe beenden.
            releaseClient()
        default:
            break
        }
        connectionState = state
    }

    private func logEvent(_ event: ServerEvent) {
        switch event {
        case .rejected(let type, let reason):
            log.add("Abgelehnt: \(reason ?? "") \(type.map { "\($0)" } ?? "")")
        case .userMoved(let session, _, let to, _) where session == server.ownSession:
            log.add("Eigener Kanal jetzt \(server.channels[to]?.name ?? "\(to)")")
        case .permissionDenied(let denied):
            log.add("Nicht erlaubt: \(denied.hasReason ? denied.reason : "\(denied.type)")")
        case .talkingChanged(let session, let isTalking):
            log.add("\(server.users[session]?.name ?? "\(session)") \(isTalking ? "spricht" : "fertig")")
        default:
            break
        }
    }

    static func describe(_ path: VoicePath) -> String {
        switch path {
        case .none: "noch kein Schlüssel"
        case .udp: "UDP"
        case .tunnel: "TCP-Tunnel"
        }
    }
}
