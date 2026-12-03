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

    public init(username: String, password: String? = nil, tokens: [String] = [],
                release: String = "MumbleKit-Swift", os: String = ClientConfiguration.defaultOS,
                osVersion: String = "", pingInterval: Duration = .seconds(5)) {
        self.username = username
        self.password = password
        self.tokens = tokens
        self.release = release
        self.os = os
        self.osVersion = osVersion
        self.pingInterval = pingInterval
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

/// Fassade für die App: Control-Verbindung, Server-Zustand, Sprachkanal und
/// Empfang in einem Objekt.
///
/// ```swift
/// let client = MumbleClient(controlTransport: tls, datagramTransport: udp,
///                           configuration: .init(username: "DL4STE"))
/// try await client.connect()
/// for await state in await client.session.snapshots() { … }
/// for await frame in client.voiceFrames { … }   // PCM pro Sprecher
/// ```
public actor MumbleClient {
    public let session = ServerSession()
    public let receiver: VoiceReceiver
    public let voice: VoiceChannel
    public let configuration: ClientConfiguration

    /// Dekodierte Sprache aller Sprecher im 10-ms-Takt.
    public nonisolated var voiceFrames: AsyncStream<DecodedVoiceFrame> { receiver.frames }
    /// Änderungen des Verbindungszustands.
    public nonisolated let connectionStates: AsyncStream<ConnectionState>

    public private(set) var connectionState: ConnectionState = .idle

    /// Vom Server vorgelegte Zertifikatskette (mit Fingerabdrücken), sobald
    /// der TLS-Handshake sie geliefert hat.
    public nonisolated var serverCertificate: ServerCertificateChain? { controlTransport.serverCertificate }

    private let control: ControlConnection
    private nonisolated let controlTransport: any ByteStreamTransport
    private let statesContinuation: AsyncStream<ConnectionState>.Continuation
    private var tasks: [Task<Void, Never>] = []
    private var pingTask: Task<Void, Never>?

    public init(controlTransport: any ByteStreamTransport,
                datagramTransport: (any DatagramTransport)?,
                configuration: ClientConfiguration,
                jitterConfiguration: JitterBuffer.Configuration = .init()) {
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
        pingTask?.cancel()
        for task in tasks { task.cancel() }
        tasks.removeAll()
        await control.close()
        await voice.close()
        await receiver.finish()
        if case .disconnected = connectionState {} else {
            setState(.disconnected(reason: nil))
        }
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
                await self?.connectionEnded(reason: nil)
            } catch {
                await self?.connectionEnded(reason: String(describing: error))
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
    }

    private func handle(_ message: ControlMessage) async {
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
        for event in events {
            switch event {
            case .synchronized:
                setState(.connected)
                await receiver.start()
                await voice.startUDP()
            case .rejected(let type, let reason):
                let text = reason ?? type.map { "\($0)" } ?? "abgelehnt"
                connectionEnded(reason: text)
            case .ownUserRemoved(_, let reason, let banned):
                connectionEnded(reason: reason ?? (banned ? "gebannt" : "vom Server entfernt"))
            default:
                break
            }
        }
    }

    private func connectionEnded(reason: String?) {
        if case .disconnected = connectionState { return }
        pingTask?.cancel()
        setState(.disconnected(reason: reason))
    }
}

/// Fehler der Fassade.
public enum ClientError: Error, Sendable, Equatable {
    case notSynchronized
    case timeout
    case disconnected(String?)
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
