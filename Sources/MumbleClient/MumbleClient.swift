// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleAudio
import MumbleModel
import MumbleProto
import MumbleProtocol
import MumbleTransport

/// Login data and identification of the client.
public struct ClientConfiguration: Sendable {
    public var username: String
    public var password: String?
    public var tokens: [String]
    public var release: String
    public var os: String
    public var osVersion: String
    /// Interval of the TCP and UDP pings.
    public var pingInterval: Duration
    /// If nothing arrives from the server for this long (it answers every
    /// ping), the connection is considered dead and is ended with
    /// `DisconnectCause.pingTimeout`. `nil` disables the check.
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

/// Connection state for display.
public enum ConnectionState: Sendable, Equatable {
    case idle
    case connecting
    /// Logged in, the server is sending channels and users.
    case synchronizing
    case connected
    /// Disconnected; `reason` is set on an error or a rejection.
    case disconnected(reason: String?)
}

/// Why a connection ended; decides whether reconnecting automatically
/// is allowed.
public enum DisconnectCause: Sendable, Equatable {
    /// Disconnected by ourselves (`disconnect()`).
    case requested
    /// Connection setup or login failed (network, TLS, server gone).
    case connectFailed(String)
    /// Existing connection aborted or closed by the server.
    case connectionLost(String?)
    /// Nothing heard from the server for too long.
    case pingTimeout
    /// Server certificate rejected (by the user or the policy).
    case certificateRejected
    /// Login rejected.
    case rejected(MumbleProto_Reject.RejectType?, reason: String?)
    /// Removed by the server (kicked or banned).
    case removed(reason: String?, banned: Bool)

    /// Reconnecting makes sense: network and server problems yes; own
    /// disconnect, kick, ban, wrong password or rejected certificate
    /// no. "Name in use" counts as temporary, because after a network
    /// change the old session still exists until the server's timeout.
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

    /// Cause from an error during connection setup.
    public init(connectError error: any Error) {
        if case TransportError.serverCertificateRejected = error {
            self = .certificateRejected
        } else {
            self = .connectFailed(String(describing: error))
        }
    }
}

/// Facade for the app: control connection, server state, voice channel and
/// receiving in one object.
///
/// ```swift
/// let client = MumbleClient(controlTransport: tls, datagramTransport: udp,
///                           configuration: .init(username: "DL4STE"))
/// try await client.connect()
/// for await state in await client.session.snapshots() { … }
/// for await frame in client.voiceFrames { … }   // PCM per speaker
/// client.processMicrophone(samples)              // 48 kHz mono
/// client.setTransmitting(true)                   // push-to-talk
/// ```
public actor MumbleClient {
    public let session = ServerSession()
    public let receiver: VoiceReceiver
    public let voice: VoiceChannel
    public let configuration: ClientConfiguration
    /// Encoding and transmit decision for the microphone.
    public nonisolated let transmitter: VoiceTransmitter

    /// Decoded speech of all speakers at a 10 ms pace.
    public nonisolated var voiceFrames: AsyncStream<DecodedVoiceFrame> { receiver.frames }
    /// Changes of the connection state.
    public nonisolated let connectionStates: AsyncStream<ConnectionState>

    public private(set) var connectionState: ConnectionState = .idle
    /// Reason for the disconnect, once `connectionState` is `.disconnected`.
    public private(set) var disconnectCause: DisconnectCause?

    /// Certificate chain presented by the server (with fingerprints), once
    /// the TLS handshake has delivered it.
    public nonisolated var serverCertificate: ServerCertificateChain? { controlTransport.serverCertificate }

    private let control: ControlConnection
    private nonisolated let controlTransport: any ByteStreamTransport
    private let statesContinuation: AsyncStream<ConnectionState>.Continuation
    private var tasks: [Task<Void, Never>] = []
    private var pingTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    /// Last message from the server (for `pingTimeout`).
    private var lastReceived = ContinuousClock.now
    /// Own mute state before "self-deafened".
    private var mutedBeforeDeaf = false
    /// Keeps talking indicators a moment after the end of speech.
    private var talkHangover = TalkHangover()
    private var talkEndTask: Task<Void, Never>?

    /// - Parameter makeDatagramTransport: fresh UDP transport for a new
    ///   attempt after UDP could not be opened.
    public init(controlTransport: any ByteStreamTransport,
                datagramTransport: (any DatagramTransport)?,
                configuration: ClientConfiguration,
                jitterConfiguration: JitterBuffer.Configuration = .init(),
                transmitSettings: TransmitSettings = .init(),
                makeDatagramTransport: (@Sendable () -> any DatagramTransport)? = nil) {
        do {
            transmitter = try VoiceTransmitter(settings: transmitSettings)
        } catch {
            preconditionFailure("Opus encoder not available: \(error)")
        }
        control = ControlConnection(transport: controlTransport)
        self.controlTransport = controlTransport
        voice = VoiceChannel(datagram: datagramTransport, makeDatagram: makeDatagramTransport)
        receiver = VoiceReceiver(configuration: jitterConfiguration)
        self.configuration = configuration
        (connectionStates, statesContinuation) = AsyncStream.makeStream(
            of: ConnectionState.self, bufferingPolicy: .bufferingNewest(16))
    }

    // MARK: Connecting

    /// Establishes the connection and logs in. Returns after the login has
    /// been sent; `connected` follows with `ServerSync`.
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

    /// Waits until the server has completed or rejected the login.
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

    /// Disconnects.
    public func disconnect() async {
        // Record the reason before the first `await`: otherwise the reading
        // task reports a connection loss instead of our own disconnect when the
        // message stream ends (actor reentrancy).
        if case .disconnected = connectionState {} else {
            disconnectCause = .requested
            setState(.disconnected(reason: nil))
        }
        transmitter.close()
        pingTask?.cancel()
        watchdogTask?.cancel()
        talkEndTask?.cancel()
        talkEndTask = nil
        talkHangover.reset()
        for task in tasks { task.cancel() }
        tasks.removeAll()
        await control.close()
        await voice.close()
        await receiver.finish()
        statesContinuation.finish()
    }

    // MARK: Actions

    /// Moves the own user into a channel.
    public func joinChannel(_ channelID: UInt32) async throws {
        guard let own = await session.state.ownSession else { throw ClientError.notSynchronized }
        try await control.send(.userState(UserMove.message(session: own, to: channelID)))
    }

    /// Moves another user into a channel (needs the Move permission; the
    /// server answers with `PermissionDenied` otherwise).
    public func moveUser(_ userSession: UInt32, to channelID: UInt32) async throws {
        guard await session.state.isSynchronized else { throw ClientError.notSynchronized }
        try await control.send(.userState(UserMove.message(session: userSession, to: channelID)))
    }

    /// Asks the server for the own permissions in a channel; the answer
    /// arrives as `PermissionQuery` and ends up in `Channel.permissions`.
    public func queryPermissions(_ channelID: UInt32) async throws {
        var query = MumbleProto_PermissionQuery()
        query.channelID = channelID
        try await control.send(.permissionQuery(query))
    }

    /// Sends a text message (plain text, escaped as HTML) and returns it as
    /// an entry for the own chat history. The server does not send own
    /// messages back.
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

    /// Requests a channel description that was too long; it arrives as
    /// `ChannelState` and is then available in `Channel.description`.
    public func requestChannelDescription(_ channelID: UInt32) async throws {
        var request = MumbleProto_RequestBlob()
        request.channelDescription = [channelID]
        try await control.send(.requestBlob(request))
    }

    /// Requests a user comment that was too long.
    public func requestUserComment(_ session: UInt32) async throws {
        var request = MumbleProto_RequestBlob()
        request.sessionComment = [session]
        try await control.send(.requestBlob(request))
    }

    /// Registers the own user on the server (with the certificate of the
    /// connection), like "Register" in the desktop client.
    public func registerSelf() async throws {
        guard let own = await session.state.ownSession else { throw ClientError.notSynchronized }
        var state = MumbleProto_UserState()
        state.session = own
        state.userID = 0
        try await control.send(.userState(state))
    }

    /// Sends an arbitrary control message.
    public func send(_ message: ControlMessage) async throws {
        try await control.send(message)
    }

    /// Sends an audio packet (Opus) via UDP or the tunnel.
    public func sendAudio(_ packet: AudioPacket, forceTunnel: Bool = false) async {
        await voice.send(packet, forceTunnel: forceTunnel)
    }

    public func voiceStatus() async -> VoiceStatus {
        await voice.status()
    }

    // MARK: Transmitting

    /// Recorded samples (48 kHz mono, -1…1) from recording. May be called
    /// from any thread, intended for the serial queue of the recording.
    /// Packets go out via UDP or the tunnel.
    public nonisolated func processMicrophone(_ samples: [Float]) {
        transmitter.process(samples)
    }

    /// Push-to-talk button pressed (`true`) or released. Effective in
    /// `pushToTalk` mode.
    public nonisolated func setTransmitting(_ pressed: Bool) {
        transmitter.setPushToTalk(pressed)
    }

    /// Press the push-to-talk button.
    public nonisolated func pressPushToTalk() { setTransmitting(true) }

    /// Release the push-to-talk button.
    public nonisolated func releasePushToTalk() { setTransmitting(false) }

    /// Transmit values actually used: `transmitSettings`, adapted to the
    /// bandwidth limit of the server (`ServerSync.max_bandwidth`) and the
    /// path (UDP or tunnel).
    public nonisolated var effectiveTransmitSettings: TransmitSettings { transmitter.effectiveSettings }

    /// Opus bitrate actually used in bit/s.
    public nonisolated var effectiveBitrate: Int { transmitter.effectiveBitrate }

    /// Transmit mode, bitrate, packet length, voice activation thresholds.
    public nonisolated var transmitSettings: TransmitSettings {
        get { transmitter.settings }
        set { transmitter.settings = newValue }
    }

    /// Changes the transmit mode.
    public nonisolated func setTransmitMode(_ mode: TransmitMode) {
        transmitter.settings.mode = mode
    }

    /// Ends an ongoing own transmission with an end marker, e.g. when
    /// recording is interrupted.
    public nonisolated func endTransmission() {
        transmitter.finish()
    }

    /// Self-mute or unmute. As in the desktop client, unmuting also
    /// lifts "self-deafened".
    public func setSelfMute(_ muted: Bool) async throws {
        guard let own = await session.state.ownUser else { throw ClientError.notSynchronized }
        var state = MumbleProto_UserState()
        state.session = own.session
        state.selfMute = muted
        if !muted && own.isSelfDeafened { state.selfDeaf = false }
        try await control.send(.userState(state))
        transmitter.setMuted(muted || own.isMuted || own.isSuppressed)
    }

    /// Self-deafen or undeafen. Deafened implies muted; when undeafening,
    /// the previous mute state applies again.
    /// - Parameter mutedBeforeDeaf: mute state to return to when
    ///   undeafening, e.g. restored after reconnecting; by default the
    ///   current one.
    public func setSelfDeaf(_ deafened: Bool, mutedBeforeDeaf mutedBefore: Bool? = nil) async throws {
        guard let own = await session.state.ownUser else { throw ClientError.notSynchronized }
        var state = MumbleProto_UserState()
        state.session = own.session
        state.selfDeaf = deafened
        if deafened {
            if let mutedBefore {
                mutedBeforeDeaf = mutedBefore
            } else if !own.isSelfDeafened {
                mutedBeforeDeaf = own.isSelfMuted
            }
            state.selfMute = true
        } else if own.isSelfDeafened {
            state.selfMute = mutedBeforeDeaf
        }
        try await control.send(.userState(state))
        transmitter.setMuted(state.selfMute || own.isMuted || own.isSuppressed)
    }

    // MARK: Internal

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
        tasks.append(Task { [weak self] in
            for await change in receiver.talkStateChanges {
                await self?.talkStateChanged(change.session, change.isTalking, context: change.context)
            }
        })
        tasks.append(Task {
            for await request in voice.controlRequests { try? await control.send(request) }
        })
        let transmitter = self.transmitter
        tasks.append(Task {
            for await packet in transmitter.packets {
                // The overhead is larger in the tunnel; the bitrate follows the path.
                let path = await voice.send(packet)
                if path != .none { transmitter.setUsesTunnel(path == .tunnel) }
            }
        })
        tasks.append(Task { [weak self] in
            for await active in transmitter.transmitStates {
                guard let own = await session.state.ownSession else { continue }
                await self?.talkStateChanged(own, active, context: AudioContext.normal)
            }
        })
    }

    /// Shows a start of talking at once; an end only after the hangover,
    /// unless talking starts again before.
    private func talkStateChanged(_ user: UInt32, _ isTalking: Bool, context: UInt32) async {
        if isTalking {
            talkHangover.started(user)
            await session.setTalking(user, true, context: context)
            return
        }
        talkHangover.ended(user)
        guard talkEndTask == nil else { return }
        talkEndTask = Task { [weak self] in
            while let deadline = await self?.nextTalkEndOrFinish() {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                await self?.applyDueTalkEnds()
            }
        }
    }

    private func applyDueTalkEnds() async {
        for user in talkHangover.due() {
            await session.setTalking(user, false)
        }
    }

    /// Next pending end; without one the end task is done (in one step,
    /// so that no end gets lost in between).
    private func nextTalkEndOrFinish() -> ContinuousClock.Instant? {
        guard let deadline = talkHangover.nextDeadline else {
            talkEndTask = nil
            return nil
        }
        return deadline
    }

    private func startPinging() {
        let interval = configuration.pingInterval
        let voice = self.voice
        let control = self.control
        pingTask = Task {
            // First UDP pings faster, so that the path is settled early.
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

    /// Ends the connection if nothing came from the server since `timeout`.
    /// Returns `true` if it was ended.
    private func checkPingTimeout(_ timeout: Duration) async -> Bool {
        guard ContinuousClock.now - lastReceived > timeout else { return false }
        if case .disconnected = connectionState { return true }
        connectionEnded(reason: String(localized: "Timeout: no response from the server", bundle: .module), cause: .pingTimeout)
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
            // New key during the connection: start UDP now if necessary.
            if connectionState == .connected { startUDP() }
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
            // Bandwidth limit of the server: lower the bitrate if necessary.
            let limit = await session.state.configuration.maxBandwidth
            transmitter.setBandwidthLimit(limit.map { Int($0) })
        default:
            break
        }
        if case .userState(let state) = message, let own = await session.state.ownUser,
           state.session == own.session {
            // Muted (by ourselves, by the server or suppressed): transmit nothing.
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
                startUDP()
            case .rejected(let type, let reason):
                let text = reason ?? type.map { "\($0)" } ?? String(localized: "rejected", bundle: .module)
                connectionEnded(reason: text, cause: .rejected(type, reason: reason))
            case .ownUserRemoved(_, let reason, let banned):
                let fallback = banned ? String(localized: "banned", bundle: .module)
                    : String(localized: "removed by the server", bundle: .module)
                connectionEnded(reason: reason ?? fallback,
                                cause: .removed(reason: reason, banned: banned))
            default:
                break
            }
        }
    }

    /// Opens UDP without holding up the message handling: connecting may
    /// wait (no network yet, Local Network permission).
    private func startUDP() {
        let voice = self.voice
        Task { await voice.startUDP() }
    }

    private func connectionEnded(reason: String?, cause: DisconnectCause) {
        if case .disconnected = connectionState { return }
        pingTask?.cancel()
        watchdogTask?.cancel()
        disconnectCause = cause
        setState(.disconnected(reason: reason))
    }
}

/// Errors of the facade.
public enum ClientError: Error, Sendable, Equatable {
    case notSynchronized
    case timeout
    case disconnected(String?)
    case emptyMessage
    /// Message longer than the server allows (bytes).
    case messageTooLong(limit: Int)
}

extension ClientError: CustomStringConvertible, LocalizedError {
    public var description: String {
        switch self {
        case .notSynchronized: String(localized: "not connected to the server yet", bundle: .module)
        case .timeout: String(localized: "no answer from the server in time", bundle: .module)
        case .disconnected(let reason?): String(localized: "disconnected: \(reason)", bundle: .module)
        case .disconnected(nil): String(localized: "disconnected", bundle: .module)
        case .emptyMessage: String(localized: "the message is empty", bundle: .module)
        case .messageTooLong(let limit):
            String(localized: "the message is longer than \(limit) characters", bundle: .module)
        }
    }

    public var errorDescription: String? { description }
}

#if canImport(Network)
extension MumbleClient {
    /// Client over the network (TLS over TCP and UDP with Network.framework).
    ///
    /// Self-signed server certificates require a policy, such as
    /// `.askUser { chain in print(chain.sha256Fingerprint ?? "?"); return accept }`
    /// or `.pinned(["AB:CD:…"])`.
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
            configuration: configuration,
            makeDatagramTransport: { NetworkDatagramTransport(host: host, port: port) }
        )
    }
}
#endif
