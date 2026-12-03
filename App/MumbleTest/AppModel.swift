// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import CryptoKit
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

    // MARK: Anzeige

    private(set) var connectionState: ConnectionState = .idle
    private(set) var server = ServerState()
    private(set) var voiceStatus: VoiceStatus?
    private(set) var certificateFingerprint: String?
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
    private var output: AudioOutput?
    private var tasks: [Task<Void, Never>] = []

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

        // Meilenstein 2: Serverzertifikat wird angenommen und nur angezeigt.
        // Vertrauen beim ersten Kontakt mit gespeichertem Fingerabdruck folgt.
        let trust = ServerTrustPolicy.custom { [weak self] chain in
            let fingerprint = chain.leaf.map { SHA256.hash(data: $0).map { String(format: "%02X", $0) }.joined(separator: ":") }
            let trusted = chain.isTrustedBySystem
            Task { @MainActor in
                self?.certificateFingerprint = fingerprint
                self?.log.add("Serverzertifikat \(trusted ? "vom System bestätigt" : "nicht vom System bestätigt, angenommen"): \(fingerprint ?? "?")")
            }
            return true
        }
        let client = MumbleClient.network(host: host, port: portNumber, configuration: configuration,
                                          trustPolicy: trust)
        self.client = client
        let output = AudioOutput()
        self.output = output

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
        })
        tasks.append(Task {
            do {
                try await client.connect()
            } catch {
                self.log.add("Verbindung fehlgeschlagen: \(error)")
            }
        })
    }

    func disconnect() {
        log.add("Trenne")
        releaseClient()
        connectionState = .disconnected(reason: nil)
    }

    /// Beendet alle Aufgaben der Verbindung und gibt Client und Audioausgabe frei.
    private func releaseClient() {
        let client = self.client
        let output = self.output
        for task in tasks { task.cancel() }
        tasks.removeAll()
        self.client = nil
        self.output = nil
        guard client != nil || output != nil else { return }
        Task {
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
