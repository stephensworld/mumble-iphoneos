// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleAudio
import MumbleModel
import MumbleProto
import MumbleProtocol
import MumbleTransport

/// Anmeldedaten und Kennung des Clients.
public struct ClientConfiguration: Sendable {
    public var username: String
    public var password: String?
    public var tokens: [String]
    public var release: String
    public var os: String
    public var osVersion: String
    /// Abstand der TCP- und UDP-Pings.
    public var pingInterval: Duration
    /// Kommt so lange nichts vom Server (er beantwortet jeden Ping), gilt
    /// die Verbindung als tot und wird mit `DisconnectCause.pingTimeout`
    /// beendet. `nil` schaltet die Prüfung ab.
    public var pingTimeout: Duration?

    public init(username: String, password: String? = nil, tokens: [String] = [],
                release: String = "MumbleKit-Swift", os: String = ClientConfiguration.defaultOS,
                osVersion: String = "", pingInterval: Duration = .seconds(5),
                pingTimeout: Duration? = .seconds(30)) {
        self.username = username
        self.password = password
        self.tokens = tokens
        self.release = release
        self.os = os
        self.osVersion = osVersion
        self.pingInterval = pingInterval
        self.pingTimeout = pingTimeout
    }

    public static var defaultOS: String {
#if os(iOS)
        "iOS"
#elseif os(macOS)
        "macOS"
#elseif os(Linux)
        "Linux"
#else
        "Unknown"
#endif
    }
}

/// Verbindungszustand für die Anzeige.
public enum ConnectionState: Sendable, Equatable {
    case idle
    case connecting
    /// Angemeldet, Server schickt Kanäle und Benutzer.
    case synchronizing
    case connected
    /// Getrennt; `reason` ist bei einem Fehler oder einer Ablehnung gesetzt.
    case disconnected(reason: String?)
}

/// Warum eine Verbindung endete; entscheidet, ob automatisch neu
/// verbunden werden darf.
public enum DisconnectCause: Sendable, Equatable {
    /// Selbst getrennt (`disconnect()`).
    case requested
    /// Verbindungsaufbau oder Anmeldung gescheitert (Netz, TLS, Server weg).
    case connectFailed(String)
    /// Bestehende Verbindung abgebrochen oder vom Server geschlossen.
    case connectionLost(String?)
    /// Zu lange nichts vom Server gehört.
    case pingTimeout
    /// Serverzertifikat abgelehnt (vom Benutzer oder der Richtlinie).
    case certificateRejected
    /// Anmeldung abgelehnt.
    case rejected(MumbleProto_Reject.RejectType?, reason: String?)
    /// Vom Server entfernt (gekickt oder gebannt).
    case removed(reason: String?, banned: Bool)

    /// Neu verbinden ist sinnvoll: Netz- und Serverprobleme ja; eigene
    /// Trennung, Kick, Bann, falsches Passwort oder abgelehntes Zertifikat
    /// nein. „Name vergeben“ gilt als vorübergehend, weil nach einem
    /// Netzwechsel die alte Sitzung noch bis zum Zeitlimit des Servers
    /// besteht.
    public var allowsReconnect: Bool {
        switch self {
        case .connectFailed, .connectionLost, .pingTimeout:
            return true
        case .requested, .certificateRejected, .removed:
            return false
        case .rejected(let type, _):
            switch type {
            case .usernameInUse, .serverFull, .noNewConnections, .authenticatorFail, .some(.none), nil:
                return true
            case .wrongVersion, .invalidUsername, .wrongUserPw, .wrongServerPw, .noCertificate:
                return false
            }
        }
    }

    /// Ursache aus einem Fehler beim Verbindungsaufbau.
    public init(connectError error: any Error) {
        if case TransportError.serverCertificateRejected = error {
            self = .certificateRejected
        } else {
            self = .connectFailed(String(describing: error))
        }
    }
}

/// Fassade für die App: Control-Verbindung, Server-Zustand, Sprachkanal und
/// Empfang in einem Objekt.
///
/// ```swift
/// let client = MumbleClient(controlTransport: tls, datagramTransport: udp,
///                           configuration: .init(username: "DL4STE"))
/// try await client.connect()
/// for await state in await client.session.snapshots() { … }
/// for await frame in client.voiceFrames { … }   // PCM pro Sprecher
/// client.processMicrophone(samples)              // 48 kHz mono
/// client.setTransmitting(true)                   // Sprechtaste
/// ```
public actor MumbleClient {
    public let session = ServerSession()
    public let receiver: VoiceReceiver
    public let voice: VoiceChannel
    public let configuration: ClientConfiguration
    /// Kodierung und Sendeentscheidung für das Mikrofon.
    public nonisolated let transmitter: VoiceTransmitter

    /// Dekodierte Sprache aller Sprecher im 10-ms-Takt.
    public nonisolated var voiceFrames: AsyncStream<DecodedVoiceFrame> { receiver.frames }
    /// Änderungen des Verbindungszustands.
    public nonisolated let connectionStates: AsyncStream<ConnectionState>

    public private(set) var connectionState: ConnectionState = .idle
    /// Grund der Trennung, sobald `connectionState` `.disconnected` ist.
    public private(set) var disconnectCause: DisconnectCause?

    /// Vom Server vorgelegte Zertifikatskette (mit Fingerabdrücken), sobald
    /// der TLS-Handshake sie geliefert hat.
    public nonisolated var serverCertificate: ServerCertificateChain? { controlTransport.serverCertificate }

    private let control: ControlConnection
    private nonisolated let controlTransport: any ByteStreamTransport
    private let statesContinuation: AsyncStream<ConnectionState>.Continuation
    private var tasks: [Task<Void, Never>] = []
    private var pingTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    /// Letzte Nachricht vom Server (für `pingTimeout`).
    private var lastReceived = ContinuousClock.now
    /// Eigene Stummschaltung vor „selbst taub“.
    private var mutedBeforeDeaf = false

    public init(controlTransport: any ByteStreamTransport,
                datagramTransport: (any DatagramTransport)?,
                configuration: ClientConfiguration,
                jitterConfiguration: JitterBuffer.Configuration = .init(),
                transmitSettings: TransmitSettings = .init()) {
        do {
            transmitter = try VoiceTransmitter(settings: transmitSettings)
        } catch {
            preconditionFailure("Opus-Encoder nicht verfügbar: \(error)")
        }
        control = ControlConnection(transport: controlTransport)
        self.controlTransport = controlTransport
        voice = VoiceChannel(datagram: datagramTransport)
        receiver = VoiceReceiver(configuration: jitterConfiguration)
        self.configuration = configuration
        (connectionStates, statesContinuation) = AsyncStream.makeStream(
            of: ConnectionState.self, bufferingPolicy: .bufferingNewest(16))
    }

    // MARK: Verbinden

    /// Baut die Verbindung auf und meldet sich an. Kehrt nach dem Senden der
    /// Anmeldung zurück; `connected` folgt mit `ServerSync`.
    public func connect() async throws {
        guard connectionState == .idle else { throw TransportError.alreadyConnected }
        setState(.connecting)
        do {
            try await control.start()
        } catch {
            disconnectCause = DisconnectCause(connectError: error)
            setState(.disconnected(reason: String(describing: error)))
            throw error
        }
        startPumps()
        do {
            try await control.authenticate(
                username: configuration.username,
                password: configuration.password,
                tokens: configuration.tokens,
                version: .client(release: configuration.release, os: configuration.os,
                                 osVersion: configuration.osVersion)
            )
        } catch {
            disconnectCause = DisconnectCause(connectError: error)
            setState(.disconnected(reason: String(describing: error)))
            for task in tasks { task.cancel() }
            tasks.removeAll()
            await control.close()
            throw error
        }
        setState(.synchronizing)
        startPinging()
    }

    /// Wartet, bis der Server die Anmeldung abgeschlossen oder abgelehnt hat.
    public func waitUntilSynchronized(timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            switch connectionState {
            case .connected: return
            case .disconnected(let reason): throw ClientError.disconnected(reason)
            default: try await Task.sleep(for: .milliseconds(20))
            }
        }
        throw ClientError.timeout
    }

    /// Trennt die Verbindung.
    public func disconnect() async {
        // Grund vor dem ersten `await` festhalten: Sonst meldet der Lese-
        // Task beim Ende des Nachrichtenstroms (Actor-Reentrancy) einen
        // Verbindungsverlust statt der eigenen Trennung.
        if case .disconnected = connectionState {} else {
            disconnectCause = .requested
            setState(.disconnected(reason: nil))
        }
        transmitter.close()
        pingTask?.cancel()
        watchdogTask?.cancel()
        for task in tasks { task.cancel() }
        tasks.removeAll()
        await control.close()
        await voice.close()
        await receiver.finish()
        statesContinuation.finish()
    }

    // MARK: Aktionen

    /// Wechselt den eigenen Benutzer in einen Kanal.
    public func joinChannel(_ channelID: UInt32) async throws {
        guard let own = await session.state.ownSession else { throw ClientError.notSynchronized }
        var move = MumbleProto_UserState()
        move.session = own
        move.channelID = channelID
        try await control.send(.userState(move))
    }

    /// Sendet eine Textnachricht (Klartext, wird als HTML maskiert) und
    /// liefert sie als Eintrag für den eigenen Chatverlauf. Der Server
    /// schickt eigene Nachrichten nicht zurück.
    @discardableResult
    public func sendTextMessage(_ text: String, to target: TextMessageTarget) async throws -> ChatMessage {
        let state = await session.state
        guard state.isSynchronized else { throw ClientError.notSynchronized }
        let html = TextMessageFormatter.html(fromPlainText: text)
        guard !html.isEmpty else { throw ClientError.emptyMessage }
        if let limit = state.configuration.messageLength, limit > 0, html.utf8.count > limit {
            throw ClientError.messageTooLong(limit: Int(limit))
        }
        var message = MumbleProto_TextMessage()
        switch target {
        case .channel(let id): message.channelID = [id]
        case .tree(let id): message.treeID = [id]
        case .users(let sessions): message.session = sessions
        }
        message.message = html
        try await control.send(.textMessage(message))
        return ChatMessage(own: text.trimmingCharacters(in: .whitespacesAndNewlines), html: html,
                           target: target, state: state)
    }

    /// Fordert eine zu lange Kanalbeschreibung an; sie kommt als
    /// `ChannelState` und steht danach in `Channel.description`.
    public func requestChannelDescription(_ channelID: UInt32) async throws {
        var request = MumbleProto_RequestBlob()
        request.channelDescription = [channelID]
        try await control.send(.requestBlob(request))
    }

    /// Fordert einen zu langen Benutzerkommentar an.
    public func requestUserComment(_ session: UInt32) async throws {
        var request = MumbleProto_RequestBlob()
        request.sessionComment = [session]
        try await control.send(.requestBlob(request))
    }

    /// Registriert den eigenen Benutzer auf dem Server (mit dem Zertifikat
    /// der Verbindung), wie „Registrieren“ im Desktop-Client.
    public func registerSelf() async throws {
        guard let own = await session.state.ownSession else { throw ClientError.notSynchronized }
        var state = MumbleProto_UserState()
        state.session = own
        state.userID = 0
        try await control.send(.userState(state))
    }

    /// Sendet eine beliebige Control-Nachricht.
    public func send(_ message: ControlMessage) async throws {
        try await control.send(message)
    }

    /// Sendet ein Audiopaket (Opus) über UDP oder den Tunnel.
    public func sendAudio(_ packet: AudioPacket, forceTunnel: Bool = false) async {
        await voice.send(packet, forceTunnel: forceTunnel)
    }

    public func voiceStatus() async -> VoiceStatus {
        await voice.status()
    }

    // MARK: Senden

    /// Aufgenommene Samples (48 kHz mono, -1…1) aus der Aufnahme. Darf von
    /// jedem Thread aus aufgerufen werden, gedacht für die serielle Queue
    /// der Aufnahme. Pakete gehen über UDP oder den Tunnel hinaus.
    public nonisolated func processMicrophone(_ samples: [Float]) {
        transmitter.process(samples)
    }

    /// Sprechtaste gedrückt (`true`) oder losgelassen. Wirkt im Modus
    /// `pushToTalk`.
    public nonisolated func setTransmitting(_ pressed: Bool) {
        transmitter.setPushToTalk(pressed)
    }

    /// Sprechtaste drücken.
    public nonisolated func pressPushToTalk() { setTransmitting(true) }

    /// Sprechtaste loslassen.
    public nonisolated func releasePushToTalk() { setTransmitting(false) }

    /// Tatsächlich verwendete Sendewerte: `transmitSettings`, angepasst an
    /// die Bandbreitengrenze des Servers (`ServerSync.max_bandwidth`) und
    /// den Weg (UDP oder Tunnel).
    public nonisolated var effectiveTransmitSettings: TransmitSettings { transmitter.effectiveSettings }

    /// Tatsächlich verwendete Opus-Bitrate in Bit/s.
    public nonisolated var effectiveBitrate: Int { transmitter.effectiveBitrate }

    /// Sendemodus, Bitrate, Paketlänge, Schwellen der Sprachaktivierung.
    public nonisolated var transmitSettings: TransmitSettings {
        get { transmitter.settings }
        set { transmitter.settings = newValue }
    }

    /// Wechselt den Sendemodus.
    public nonisolated func setTransmitMode(_ mode: TransmitMode) {
        transmitter.settings.mode = mode
    }

    /// Beendet eine laufende eigene Übertragung mit Endmarke, etwa wenn
    /// die Aufnahme unterbrochen wird.
    public nonisolated func endTransmission() {
        transmitter.finish()
    }

    /// Selbst stumm schalten oder aufheben. Wie im Desktop-Client hebt das
    /// Aufheben auch „selbst taub“ auf.
    public func setSelfMute(_ muted: Bool) async throws {
        guard let own = await session.state.ownUser else { throw ClientError.notSynchronized }
        var state = MumbleProto_UserState()
        state.session = own.session
        state.selfMute = muted
        if !muted && own.isSelfDeafened { state.selfDeaf = false }
        try await control.send(.userState(state))
        transmitter.setMuted(muted || own.isMuted || own.isSuppressed)
    }

    /// Selbst taub schalten oder aufheben. Taub schließt stumm ein; beim
    /// Aufheben gilt wieder die Stummschaltung von vorher.
    public func setSelfDeaf(_ deafened: Bool) async throws {
        guard let own = await session.state.ownUser else { throw ClientError.notSynchronized }
        var state = MumbleProto_UserState()
        state.session = own.session
        state.selfDeaf = deafened
        if deafened {
            if !own.isSelfDeafened { mutedBeforeDeaf = own.isSelfMuted }
            state.selfMute = true
        } else if own.isSelfDeafened {
            state.selfMute = mutedBeforeDeaf
        }
        try await control.send(.userState(state))
        transmitter.setMuted(state.selfMute || own.isMuted || own.isSuppressed)
    }

    // MARK: Intern

    private func setState(_ state: ConnectionState) {
        guard state != connectionState else { return }
        connectionState = state
        statesContinuation.yield(state)
    }

    private func startPumps() {
        let messages = control.messages
        tasks.append(Task { [weak self] in
            do {
                for try await message in messages {
                    guard let self else { return }
                    await self.handle(message)
                }
                await self?.connectionEnded(reason: nil, cause: .connectionLost(nil))
            } catch {
                let reason = String(describing: error)
                await self?.connectionEnded(reason: reason, cause: .connectionLost(reason))
            }
        })

        let voice = self.voice
        let receiver = self.receiver
        let session = self.session
        let control = self.control
        tasks.append(Task {
            for await packet in voice.audio { await receiver.receive(packet) }
        })
        tasks.append(Task {
            for await change in receiver.talkStateChanges {
                await session.setTalking(change.session, change.isTalking, context: change.context)
            }
        })
        tasks.append(Task {
            for await request in voice.controlRequests { try? await control.send(request) }
        })
        let transmitter = self.transmitter
        tasks.append(Task {
            for await packet in transmitter.packets {
                // Im Tunnel ist der Overhead größer; die Bitrate folgt dem Weg.
                let path = await voice.send(packet)
                if path != .none { transmitter.setUsesTunnel(path == .tunnel) }
            }
        })
        tasks.append(Task {
            for await active in transmitter.transmitStates {
                guard let own = await session.state.ownSession else { continue }
                await session.setTalking(own, active, context: AudioContext.normal)
            }
        })
    }

    private func startPinging() {
        let interval = configuration.pingInterval
        let voice = self.voice
        let control = self.control
        pingTask = Task {
            // Erste UDP-Pings schneller, damit der Weg früh feststeht.
            var delays: [Duration] = [.seconds(1), .seconds(2)]
            while !Task.isCancelled {
                let delay = delays.isEmpty ? interval : delays.removeFirst()
                do { try await Task.sleep(for: delay) } catch { return }
                await voice.sendUDPPing()
                if delays.isEmpty || delay == interval {
                    do { try await control.send(.ping(await voice.makeControlPing())) } catch { return }
                }
            }
        }
        guard let timeout = configuration.pingTimeout else { return }
        lastReceived = .now
        let check = min(timeout / 4, .seconds(1))
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: check) } catch { return }
                guard let self, await self.checkPingTimeout(timeout) else { continue }
                return
            }
        }
    }

    /// Beendet die Verbindung, wenn seit `timeout` nichts vom Server kam.
    /// Liefert `true`, wenn sie beendet wurde.
    private func checkPingTimeout(_ timeout: Duration) async -> Bool {
        guard ContinuousClock.now - lastReceived > timeout else { return false }
        if case .disconnected = connectionState { return true }
        connectionEnded(reason: "Zeitüberschreitung: keine Antwort vom Server", cause: .pingTimeout)
        await control.close()
        return true
    }

    private func handle(_ message: ControlMessage) async {
        lastReceived = .now
        switch message {
        case .udpTunnel(let bytes):
            await voice.handleTunnel(bytes)
            return
        case .version(let version):
            await voice.setFormat(UDPPacketFormat(client: .client, server: MumbleVersion(message: version)))
        case .cryptSetup(let setup):
            await voice.handleCryptSetup(setup)
            // Neuer Schlüssel während der Verbindung: UDP ggf. erst jetzt starten.
            if connectionState == .connected { await voice.startUDP() }
        case .ping(let ping):
            await voice.handleServerPing(ping)
        case .userRemove(let remove):
            await receiver.removeSpeaker(remove.session)
        default:
            break
        }

        let events = await session.handle(message)
        switch message {
        case .serverSync, .serverConfig:
            // Bandbreitengrenze des Servers: Bitrate ggf. senken.
            let limit = await session.state.configuration.maxBandwidth
            transmitter.setBandwidthLimit(limit.map { Int($0) })
        default:
            break
        }
        if case .userState(let state) = message, let own = await session.state.ownUser,
           state.session == own.session {
            // Stumm (selbst, vom Server oder unterdrückt): nichts senden.
            transmitter.setMuted(own.isSelfMuted || own.isMuted || own.isSuppressed)
        }
        for event in events {
            switch event {
            case .synchronized:
                if let own = await session.state.ownUser {
                    transmitter.setMuted(own.isSelfMuted || own.isMuted || own.isSuppressed)
                }
                setState(.connected)
                await receiver.start()
                await voice.startUDP()
            case .rejected(let type, let reason):
                let text = reason ?? type.map { "\($0)" } ?? "abgelehnt"
                connectionEnded(reason: text, cause: .rejected(type, reason: reason))
            case .ownUserRemoved(_, let reason, let banned):
                connectionEnded(reason: reason ?? (banned ? "gebannt" : "vom Server entfernt"),
                                cause: .removed(reason: reason, banned: banned))
            default:
                break
            }
        }
    }

    private func connectionEnded(reason: String?, cause: DisconnectCause) {
        if case .disconnected = connectionState { return }
        pingTask?.cancel()
        watchdogTask?.cancel()
        disconnectCause = cause
        setState(.disconnected(reason: reason))
    }
}

/// Fehler der Fassade.
public enum ClientError: Error, Sendable, Equatable {
    case notSynchronized
    case timeout
    case disconnected(String?)
    case emptyMessage
    /// Nachricht länger als vom Server erlaubt (Bytes).
    case messageTooLong(limit: Int)
}

#if canImport(Network)
extension MumbleClient {
    /// Client über das Netz (TLS über TCP und UDP mit Network.framework).
    ///
    /// Selbstsignierte Serverzertifikate verlangen eine Richtlinie, etwa
    /// `.askUser { chain in print(chain.sha256Fingerprint ?? "?"); return accept }`
    /// oder `.pinned(["AB:CD:…"])`.
    public static func network(
        host: String,
        port: UInt16 = NetworkTransport.defaultPort,
        configuration: ClientConfiguration,
        identity: TLSClientIdentity? = nil,
        trustPolicy: ServerTrustPolicy = .system
    ) -> MumbleClient {
        MumbleClient(
            controlTransport: NetworkTransport(host: host, port: port, identity: identity, trustPolicy: trustPolicy),
            datagramTransport: NetworkDatagramTransport(host: host, port: port),
            configuration: configuration
        )
    }
}
#endif
