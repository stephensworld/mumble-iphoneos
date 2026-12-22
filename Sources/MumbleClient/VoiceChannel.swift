// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleCrypto
import MumbleProto
import MumbleProtocol
import MumbleTransport

/// Path voice is currently taking.
public enum VoicePath: Sendable, Equatable {
    /// No key from the server yet.
    case none
    /// Encrypted UDP; the server answers our UDP pings.
    case udp
    /// Through the TLS connection (`UDPTunnel`), because UDP does not get through.
    case tunnel
}

/// State of the voice channel for display and diagnostics.
public struct VoiceStatus: Sendable, Equatable {
    public var path: VoicePath
    /// Round-trip time of the last UDP ping in milliseconds.
    public var udpPingMilliseconds: Double?
    /// Statistics of the received UDP packets.
    public var local: PacketStats
    /// Statistics according to the server about our UDP packets.
    public var remote: PacketStats
    public var format: UDPPacketFormat
    public var udpPacketsReceived: Int
    public var tunnelPacketsReceived: Int
}

/// Voice channel of a connection: OCB2 encryption, UDP ping, choice
/// between UDP and tunnel, decoding of the packets.
///
/// Messages that must go via TCP (responses to `CryptSetup`, resync
/// requests, tunneled audio packets) appear in `controlRequests`; the
/// owner sends them over the control connection.
/// Received audio packets (from UDP and the tunnel) appear in `audio`.
///
/// Path selection as in the desktop client: as long as no UDP ping response
/// has arrived or the last one is older than `udpTimeout`, voice is tunneled.
/// The server decides for its direction itself: it sends via UDP as soon as
/// it receives valid UDP packets from us, otherwise through the tunnel.
public actor VoiceChannel {
    public nonisolated let audio: AsyncStream<AudioPacket>
    public nonisolated let controlRequests: AsyncStream<ControlMessage>

    private let audioContinuation: AsyncStream<AudioPacket>.Continuation
    private let controlContinuation: AsyncStream<ControlMessage>.Continuation
    private var datagram: (any DatagramTransport)?
    /// Creates a fresh transport for a new attempt after a failed one
    /// (a transport can only be connected once).
    private let makeDatagram: (@Sendable () -> any DatagramTransport)?
    private let crypt = CryptState()
    private var codec: UDPPacketCodec
    private var readerTask: Task<Void, Never>?
    private var udpState = UDPState.idle
    /// Start of the last UDP attempt.
    private var lastUDPAttempt: ContinuousClock.Instant?
    /// Counts UDP attempts, so that a reader of an earlier one is ignored.
    private var udpAttempt = 0
    private let epoch = ContinuousClock.now
    private var lastUDPPingReply: ContinuousClock.Instant?
    private var udpPing: Duration?
    private var udpPacketsReceived = 0
    private var tunnelPacketsReceived = 0
    private var closed = false

    /// After this long without a UDP ping response, voice is tunneled.
    public let udpTimeout: Duration
    /// After a failed UDP attempt, the next ping tries again after this long
    /// with a fresh transport (if `makeDatagram` is given).
    public let udpRetryInterval: Duration

    private enum UDPState {
        case idle, connecting, ready
        /// The last attempt failed.
        case failed
    }

    public init(datagram: (any DatagramTransport)?, format: UDPPacketFormat = .protobuf,
                udpTimeout: Duration = .seconds(12), udpRetryInterval: Duration = .seconds(10),
                makeDatagram: (@Sendable () -> any DatagramTransport)? = nil) {
        self.datagram = datagram
        self.makeDatagram = datagram == nil ? nil : makeDatagram
        self.udpRetryInterval = udpRetryInterval
        self.codec = UDPPacketCodec(format: format, role: .client)
        self.udpTimeout = udpTimeout
        (audio, audioContinuation) = AsyncStream.makeStream(of: AudioPacket.self, bufferingPolicy: .bufferingNewest(500))
        (controlRequests, controlContinuation) = AsyncStream.makeStream(of: ControlMessage.self)
    }

    // MARK: State

    public var format: UDPPacketFormat { codec.format }

    public func setFormat(_ format: UDPPacketFormat) {
        codec.format = format
    }

    public var hasKey: Bool { crypt.isValid }

    /// Current path for outgoing voice.
    public func path(now: ContinuousClock.Instant = .now) -> VoicePath {
        guard crypt.isValid else { return .none }
        if datagram != nil, let lastUDPPingReply, now - lastUDPPingReply < udpTimeout {
            return .udp
        }
        return .tunnel
    }

    public func status() -> VoiceStatus {
        VoiceStatus(
            path: path(),
            udpPingMilliseconds: udpPing.map { Double($0.components.attoseconds) / 1e15 + Double($0.components.seconds) * 1000 },
            local: crypt.localStats,
            remote: crypt.remoteStats,
            format: codec.format,
            udpPacketsReceived: udpPacketsReceived,
            tunnelPacketsReceived: tunnelPacketsReceived
        )
    }

    // MARK: Control messages

    /// Handles `CryptSetup` like the desktop client: complete key, resync of
    /// the server nonce, or a request for our nonce.
    public func handleCryptSetup(_ message: MumbleProto_CryptSetup) {
        if message.hasKey && message.hasClientNonce && message.hasServerNonce {
            crypt.setKey([UInt8](message.key), clientNonce: [UInt8](message.clientNonce),
                         serverNonce: [UInt8](message.serverNonce))
        } else if message.hasServerNonce {
            if message.serverNonce.count == CryptState.nonceSize {
                crypt.localStats.resync &+= 1
                crypt.setDecryptIV([UInt8](message.serverNonce))
            }
        } else {
            var reply = MumbleProto_CryptSetup()
            reply.clientNonce = Data(crypt.encryptIV)
            controlContinuation.yield(.cryptSetup(reply))
        }
    }

    /// Takes over the statistics the server reports in the TCP ping.
    public func handleServerPing(_ ping: MumbleProto_Ping) {
        crypt.remoteStats = PacketStats(good: ping.good, late: ping.late, lost: ping.lost, resync: ping.resync)
    }

    /// TCP ping with our receive statistics.
    public func makeControlPing(now: ContinuousClock.Instant = .now) -> MumbleProto_Ping {
        var ping = MumbleProto_Ping()
        ping.timestamp = microseconds(since: epoch, until: now)
        ping.good = crypt.localStats.good
        ping.late = crypt.localStats.late
        ping.lost = crypt.localStats.lost
        ping.resync = crypt.localStats.resync
        ping.udpPackets = UInt32(clamping: udpPacketsReceived)
        ping.tcpPackets = UInt32(clamping: tunnelPacketsReceived)
        if let udpPing {
            ping.udpPingAvg = Float(Double(udpPing.components.attoseconds) / 1e15
                + Double(udpPing.components.seconds) * 1000)
        }
        return ping
    }

    /// Tunneled voice packet from the TCP connection (unencrypted).
    public func handleTunnel(_ bytes: [UInt8]) {
        guard case .audio(let packet)? = codec.decode(bytes) else { return }
        tunnelPacketsReceived += 1
        audioContinuation.yield(packet)
    }

    // MARK: UDP

    /// Opens the UDP channel and sends a first ping. Without a datagram
    /// transport or key, nothing happens. After a failed attempt, a fresh
    /// transport is used (with `makeDatagram`; otherwise UDP stays off).
    public func startUDP(now: ContinuousClock.Instant = .now) async {
        guard var datagram, udpState == .idle || udpState == .failed, !closed, crypt.isValid else { return }
        if udpState == .failed {
            guard let makeDatagram else { return }
            datagram = makeDatagram()
            self.datagram = datagram
        }
        udpState = .connecting
        lastUDPAttempt = now
        udpAttempt += 1
        let attempt = udpAttempt
        do {
            try await datagram.connect()
        } catch {
            // UDP not available: stay with the tunnel, try again later.
            udpState = .failed
            await datagram.close()
            return
        }
        guard !closed else { return }
        udpState = .ready
        let incoming = datagram.incoming
        readerTask?.cancel()
        readerTask = Task { [weak self] in
            for await bytes in incoming {
                guard let self else { return }
                await self.receiveDatagram(bytes)
            }
            await self?.udpEnded(attempt: attempt)
        }
        await sendUDPPing()
    }

    /// The UDP transport ended by itself (e.g. failed after a network
    /// change): try again later.
    private func udpEnded(attempt: Int) {
        guard !closed, attempt == udpAttempt, udpState == .ready else { return }
        udpState = .failed
    }

    /// Sends an encrypted UDP ping. If the last UDP attempt failed and
    /// `udpRetryInterval` has passed, starts a new attempt instead (without
    /// waiting for it).
    public func sendUDPPing(now: ContinuousClock.Instant = .now) async {
        guard let datagram, !closed else { return }
        guard udpState == .ready else {
            if udpState == .failed, makeDatagram != nil, crypt.isValid,
               let last = lastUDPAttempt, now - last >= udpRetryInterval {
                Task { await self.startUDP() }
            }
            return
        }
        let ping = UDPPing(timestamp: microseconds(since: epoch, until: now))
        guard let plain = try? codec.encode(ping), let encrypted = crypt.encrypt(plain) else { return }
        try? await datagram.send(encrypted)
    }

    /// Handles a received (encrypted) datagram.
    public func receiveDatagram(_ bytes: [UInt8], now: ContinuousClock.Instant = .now) {
        guard crypt.isValid, bytes.count >= 5 else { return }
        guard let plain = crypt.decrypt(bytes, now: now) else {
            if crypt.shouldRequestResync(now: now) {
                controlContinuation.yield(.cryptSetup(MumbleProto_CryptSetup()))
            }
            return
        }
        switch codec.decode(plain) {
        case .ping(let ping)?:
            lastUDPPingReply = now
            let sent = epoch + .microseconds(Int64(clamping: ping.timestamp))
            if sent <= now { udpPing = now - sent }
        case .audio(let packet)?:
            udpPacketsReceived += 1
            audioContinuation.yield(packet)
        case nil:
            break
        }
    }

    // MARK: Transmitting

    /// Sends an audio packet via UDP or the tunnel, depending on `path()`.
    /// Returns the path taken (`.none`: not sent).
    @discardableResult
    public func send(_ packet: AudioPacket, forceTunnel: Bool = false) async -> VoicePath {
        guard !closed, let bytes = try? codec.encode(packet) else { return .none }
        if !forceTunnel, path() == .udp, let datagram, let encrypted = crypt.encrypt(bytes) {
            try? await datagram.send(encrypted)
            return .udp
        } else if crypt.isValid || forceTunnel {
            controlContinuation.yield(.udpTunnel(bytes))
            return .tunnel
        }
        return .none
    }

    /// Closes UDP and finishes both streams.
    public func close() async {
        guard !closed else { return }
        closed = true
        readerTask?.cancel()
        await datagram?.close()
        audioContinuation.finish()
        controlContinuation.finish()
    }

    private func microseconds(since start: ContinuousClock.Instant, until now: ContinuousClock.Instant) -> UInt64 {
        let elapsed = now - start
        let micros = elapsed.components.seconds * 1_000_000 + elapsed.components.attoseconds / 1_000_000_000_000
        return UInt64(max(0, micros))
    }
}
