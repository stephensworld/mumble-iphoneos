// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleCrypto
import MumbleProto
import MumbleProtocol
import MumbleTransport

/// Weg, über den Sprache gerade läuft.
public enum VoicePath: Sendable, Equatable {
    /// Noch kein Schlüssel vom Server.
    case none
    /// Verschlüsseltes UDP; der Server beantwortet unsere UDP-Pings.
    case udp
    /// Über die TLS-Verbindung (`UDPTunnel`), weil UDP nicht durchkommt.
    case tunnel
}

/// Zustand des Sprachkanals für Anzeige und Diagnose.
public struct VoiceStatus: Sendable, Equatable {
    public var path: VoicePath
    /// Laufzeit des letzten UDP-Pings in Millisekunden.
    public var udpPingMilliseconds: Double?
    /// Statistik der empfangenen UDP-Pakete.
    public var local: PacketStats
    /// Statistik laut Server über unsere UDP-Pakete.
    public var remote: PacketStats
    public var format: UDPPacketFormat
    public var udpPacketsReceived: Int
    public var tunnelPacketsReceived: Int
}

/// Sprachkanal einer Verbindung: OCB2-Verschlüsselung, UDP-Ping, Wahl
/// zwischen UDP und Tunnel, Dekodieren der Pakete.
///
/// Nachrichten, die über TCP gehen müssen (Antworten auf `CryptSetup`,
/// Resync-Anforderungen, getunnelte Audiopakete), erscheinen in
/// `controlRequests`; der Besitzer sendet sie über die Control-Verbindung.
/// Empfangene Audiopakete (aus UDP und Tunnel) erscheinen in `audio`.
///
/// Wahl des Wegs wie im Desktop-Client: Solange keine UDP-Ping-Antwort
/// kam oder die letzte älter als `udpTimeout` ist, wird getunnelt. Der
/// Server entscheidet für seine Richtung selbst: Er sendet per UDP, sobald
/// er von uns gültige UDP-Pakete bekommt, sonst über den Tunnel.
public actor VoiceChannel {
    public nonisolated let audio: AsyncStream<AudioPacket>
    public nonisolated let controlRequests: AsyncStream<ControlMessage>

    private let audioContinuation: AsyncStream<AudioPacket>.Continuation
    private let controlContinuation: AsyncStream<ControlMessage>.Continuation
    private let datagram: (any DatagramTransport)?
    private let crypt = CryptState()
    private var codec: UDPPacketCodec
    private var readerTask: Task<Void, Never>?
    private var udpStarted = false
    private let epoch = ContinuousClock.now
    private var lastUDPPingReply: ContinuousClock.Instant?
    private var udpPing: Duration?
    private var udpPacketsReceived = 0
    private var tunnelPacketsReceived = 0
    private var closed = false

    /// Nach so langer Zeit ohne UDP-Ping-Antwort wird getunnelt.
    public let udpTimeout: Duration

    public init(datagram: (any DatagramTransport)?, format: UDPPacketFormat = .protobuf,
                udpTimeout: Duration = .seconds(12)) {
        self.datagram = datagram
        self.codec = UDPPacketCodec(format: format, role: .client)
        self.udpTimeout = udpTimeout
        (audio, audioContinuation) = AsyncStream.makeStream(of: AudioPacket.self, bufferingPolicy: .bufferingNewest(500))
        (controlRequests, controlContinuation) = AsyncStream.makeStream(of: ControlMessage.self)
    }

    // MARK: Zustand

    public var format: UDPPacketFormat { codec.format }

    public func setFormat(_ format: UDPPacketFormat) {
        codec.format = format
    }

    public var hasKey: Bool { crypt.isValid }

    /// Aktueller Weg für ausgehende Sprache.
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

    // MARK: Control-Nachrichten

    /// Verarbeitet `CryptSetup` wie der Desktop-Client: vollständiger
    /// Schlüssel, Resync der Server-Nonce, oder Anfrage nach unserer Nonce.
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

    /// Übernimmt die Statistik, die der Server im TCP-Ping meldet.
    public func handleServerPing(_ ping: MumbleProto_Ping) {
        crypt.remoteStats = PacketStats(good: ping.good, late: ping.late, lost: ping.lost, resync: ping.resync)
    }

    /// TCP-Ping mit unserer Empfangsstatistik.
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

    /// Getunneltes Sprachpaket aus der TCP-Verbindung (unverschlüsselt).
    public func handleTunnel(_ bytes: [UInt8]) {
        guard case .audio(let packet)? = codec.decode(bytes) else { return }
        tunnelPacketsReceived += 1
        audioContinuation.yield(packet)
    }

    // MARK: UDP

    /// Öffnet den UDP-Kanal und sendet einen ersten Ping. Ohne Datagramm-
    /// Transport oder Schlüssel geschieht nichts.
    public func startUDP() async {
        guard let datagram, !udpStarted, !closed, crypt.isValid else { return }
        udpStarted = true
        do {
            try await datagram.connect()
        } catch {
            // UDP nicht verfügbar: es bleibt beim Tunnel.
            return
        }
        let incoming = datagram.incoming
        readerTask = Task { [weak self] in
            for await bytes in incoming {
                guard let self else { return }
                await self.receiveDatagram(bytes)
            }
        }
        await sendUDPPing()
    }

    /// Sendet einen verschlüsselten UDP-Ping.
    public func sendUDPPing(now: ContinuousClock.Instant = .now) async {
        guard let datagram, udpStarted, !closed else { return }
        let ping = UDPPing(timestamp: microseconds(since: epoch, until: now))
        guard let plain = try? codec.encode(ping), let encrypted = crypt.encrypt(plain) else { return }
        try? await datagram.send(encrypted)
    }

    /// Verarbeitet ein empfangenes (verschlüsseltes) Datagramm.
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

    // MARK: Senden

    /// Sendet ein Audiopaket über UDP oder den Tunnel, je nach `path()`.
    /// Liefert den genommenen Weg (`.none`: nicht gesendet).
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

    /// Schließt UDP und beendet beide Ströme.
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
