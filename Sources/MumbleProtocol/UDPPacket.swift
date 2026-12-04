// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// Copyright The Mumble Developers (packet format after MumbleProtocol.cpp)
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto
import SwiftProtobuf

/// Packet format of the voice channel (UDP and `UDPTunnel`).
public enum UDPPacketFormat: Sendable, Equatable {
    /// Since Mumble 1.5: one header byte (0 = audio, 1 = ping), then protobuf
    /// (`MumbleUDP.Audio` or `MumbleUDP.Ping`).
    case protobuf
    /// Up to Mumble 1.4: type in the upper 3 bits of the header byte, target/context
    /// in the lower 5 bits, followed by varints in the `PacketDataStream` format.
    case legacy

    /// Format for the negotiated version: both sides must be 1.5 or newer,
    /// otherwise the legacy format applies.
    public init(negotiated version: MumbleVersion) {
        self = version >= .v1_5_0 ? .protobuf : .legacy
    }

    /// Format for a connection between a client and a server version.
    public init(client: MumbleVersion, server: MumbleVersion?) {
        guard let server else {
            self = .legacy
            return
        }
        self.init(negotiated: min(client, server))
    }
}

/// Voice codec of an audio packet.
public enum AudioCodec: UInt8, Sendable, Equatable {
    case celtAlpha = 0
    case speex = 2
    case celtBeta = 3
    case opus = 4
}

/// Target (client to server) or context (server to client) of an audio packet.
public enum AudioContext {
    /// Normal talking in the own channel (target and context).
    public static let normal: UInt32 = 0
    /// Target: server loopback for self-testing.
    public static let serverLoopback: UInt32 = 31
    /// Context: shouting into a channel.
    public static let shout: UInt32 = 1
    /// Context: whispering to a user.
    public static let whisper: UInt32 = 2
    /// Context: received through a channel listener.
    public static let listen: UInt32 = 3
}

/// An audio packet of the voice channel.
public struct AudioPacket: Sendable, Equatable {
    public var codec: AudioCodec
    /// Target when sending, context when receiving (see `AudioContext`).
    public var targetOrContext: UInt32
    /// Session of the speaker; only set in packets from the server.
    public var senderSession: UInt32
    /// Sequence number of the first contained frame (in 10 ms steps).
    public var frameNumber: UInt64
    /// Codec payload (exactly one Opus packet for Opus).
    public var payload: [UInt8]
    /// Position of the speaker (x, y, z), if sent along.
    public var position: [Float]?
    /// Volume factor from the server; `nil` means unchanged.
    public var volumeAdjustment: Float?
    /// Last packet of a transmission.
    public var isTerminator: Bool

    public init(
        codec: AudioCodec = .opus,
        targetOrContext: UInt32 = AudioContext.normal,
        senderSession: UInt32 = 0,
        frameNumber: UInt64,
        payload: [UInt8],
        position: [Float]? = nil,
        volumeAdjustment: Float? = nil,
        isTerminator: Bool = false
    ) {
        self.codec = codec
        self.targetOrContext = targetOrContext
        self.senderSession = senderSession
        self.frameNumber = frameNumber
        self.payload = payload
        self.position = position
        self.volumeAdjustment = volumeAdjustment
        self.isTerminator = isTerminator
    }
}

/// UDP ping for checking the connection and measuring round-trip time.
public struct UDPPing: Sendable, Equatable {
    /// Timestamp freely chosen by the client, which the server sends back.
    public var timestamp: UInt64
    public var requestExtendedInformation: Bool
    /// Only in extended responses of the server.
    public var serverVersion: MumbleVersion?
    public var userCount: UInt32?
    public var maxUserCount: UInt32?
    public var maxBandwidthPerUser: UInt32?

    public init(timestamp: UInt64, requestExtendedInformation: Bool = false) {
        self.timestamp = timestamp
        self.requestExtendedInformation = requestExtendedInformation
    }
}

/// Content of a (decrypted) UDP packet or of a `UDPTunnel`.
public enum UDPMessage: Sendable, Equatable {
    case audio(AudioPacket)
    case ping(UDPPing)
}

/// Error while encoding a UDP packet.
public enum UDPPacketError: Error, Sendable, Equatable {
    case payloadTooLarge
    case unsupportedCodec
    case serializationFailed
}

/// Encodes and decodes voice channel packets in both formats.
///
/// The role determines which fields occur: packets from the server carry the
/// session of the speaker and a context, packets from the client a target.
/// Modeled after `MumbleProtocol.cpp` of the desktop client.
public struct UDPPacketCodec: Sendable {
    public enum Role: Sendable { case client, server }

    /// Largest packet size the desktop client accepts.
    public static let maxPacketSize = 1024

    /// Header bytes in the protobuf format.
    static let protobufAudioHeader: UInt8 = 0
    static let protobufPingHeader: UInt8 = 1
    /// Type identifiers in the legacy format (upper 3 bits).
    static let legacyPingType: UInt8 = 1

    public var format: UDPPacketFormat
    public var role: Role

    public init(format: UDPPacketFormat, role: Role = .client) {
        self.format = format
        self.role = role
    }

    // MARK: Encoding

    public func encode(_ message: UDPMessage) throws -> [UInt8] {
        switch message {
        case .audio(let audio): try encode(audio)
        case .ping(let ping): try encode(ping)
        }
    }

    public func encode(_ audio: AudioPacket) throws -> [UInt8] {
        switch format {
        case .protobuf:
            guard audio.codec == .opus else { throw UDPPacketError.unsupportedCodec }
            var message = MumbleUDP_Audio()
            switch role {
            case .client: message.target = audio.targetOrContext
            case .server:
                message.context = audio.targetOrContext
                message.senderSession = audio.senderSession
            }
            message.frameNumber = audio.frameNumber
            message.opusData = Data(audio.payload)
            if let position = audio.position { message.positionalData = position }
            if let volume = audio.volumeAdjustment { message.volumeAdjustment = volume }
            message.isTerminator = audio.isTerminator
            let body: [UInt8]
            do { body = try message.serializedBytes() } catch { throw UDPPacketError.serializationFailed }
            return [Self.protobufAudioHeader] + body

        case .legacy:
            var buffer: [UInt8] = [audio.codec.rawValue << 5 | UInt8(audio.targetOrContext & 0x1F)]
            if role == .server {
                LegacyVarint.encode(UInt64(audio.senderSession), into: &buffer)
            }
            LegacyVarint.encode(audio.frameNumber, into: &buffer)
            switch audio.codec {
            case .opus:
                guard audio.payload.count < 0x2000 else { throw UDPPacketError.payloadTooLarge }
                let size = UInt64(audio.payload.count) | (audio.isTerminator ? 0x2000 : 0)
                LegacyVarint.encode(size, into: &buffer)
                buffer += audio.payload
            case .celtAlpha, .celtBeta, .speex:
                // Payload already contains the length bytes of the frames.
                buffer += audio.payload
            }
            if let position = audio.position, position.count == 3 {
                for value in position {
                    let bits = value.bitPattern
                    buffer += [UInt8(truncatingIfNeeded: bits), UInt8(truncatingIfNeeded: bits >> 8),
                               UInt8(truncatingIfNeeded: bits >> 16), UInt8(truncatingIfNeeded: bits >> 24)]
                }
            }
            guard buffer.count <= Self.maxPacketSize else { throw UDPPacketError.payloadTooLarge }
            return buffer
        }
    }

    public func encode(_ ping: UDPPing) throws -> [UInt8] {
        switch format {
        case .protobuf:
            var message = MumbleUDP_Ping()
            message.timestamp = ping.timestamp
            if ping.requestExtendedInformation {
                message.requestExtendedInformation = true
            } else if role == .server, let version = ping.serverVersion {
                message.serverVersionV2 = version.v2
                message.userCount = ping.userCount ?? 0
                message.maxUserCount = ping.maxUserCount ?? 0
                message.maxBandwidthPerUser = ping.maxBandwidthPerUser ?? 0
            }
            let body: [UInt8]
            do { body = try message.serializedBytes() } catch { throw UDPPacketError.serializationFailed }
            return [Self.protobufPingHeader] + body

        case .legacy:
            if ping.requestExtendedInformation {
                // 4 zero bytes, then the timestamp in host byte order
                // (the server returns it unchanged).
                var buffer = [UInt8](repeating: 0, count: 4)
                withUnsafeBytes(of: ping.timestamp.littleEndian) { buffer += $0 }
                return buffer
            }
            if role == .server, let version = ping.serverVersion {
                // Response with server data: version (legacy), timestamp,
                // users, maximum users, bandwidth; numbers in big endian.
                func bigEndian(_ value: UInt32) -> [UInt8] {
                    [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
                }
                var buffer = bigEndian(version.v1)
                withUnsafeBytes(of: ping.timestamp.littleEndian) { buffer += $0 }
                buffer += bigEndian(ping.userCount ?? 0)
                buffer += bigEndian(ping.maxUserCount ?? 0)
                buffer += bigEndian(ping.maxBandwidthPerUser ?? 0)
                return buffer
            }
            var buffer: [UInt8] = [Self.legacyPingType << 5]
            LegacyVarint.encode(ping.timestamp, into: &buffer)
            return buffer
        }
    }

    // MARK: Decoding

    /// Decodes a decrypted packet; `nil` for invalid content.
    ///
    /// - Parameter unencrypted: `true` only for unencrypted datagrams.
    ///   Extended pings in the legacy format (12 or 24 bytes without a header
    ///   byte) only exist there; encrypted or in the tunnel, a packet of this
    ///   length could not be told apart from audio.
    public func decode(_ bytes: [UInt8], unencrypted: Bool = false) -> UDPMessage? {
        guard bytes.count > 1 else { return nil }
        let header = bytes[0]
        switch format {
        case .protobuf:
            switch header {
            case Self.protobufAudioHeader: return decodeProtobufAudio(bytes[1...])
            case Self.protobufPingHeader: return decodeProtobufPing(bytes[1...])
            default: return nil
            }
        case .legacy:
            // A ping in the new format can arrive even when the peer version is unknown.
            if header == Self.protobufPingHeader {
                return decodeProtobufPing(bytes[1...])
            }
            // Extended pings in the legacy format have no header byte.
            if unencrypted, bytes.count == 12 || bytes.count == 24,
               let ping = decodeLegacyExtendedPing(bytes) {
                return .ping(ping)
            }
            let type = (header >> 5) & 0x7
            if type == Self.legacyPingType {
                var reader = LegacyPacketReader(bytes, offset: 1)
                let timestamp = reader.readVarint()
                return reader.isValid ? .ping(UDPPing(timestamp: timestamp)) : nil
            }
            guard let codec = AudioCodec(rawValue: type) else { return nil }
            return decodeLegacyAudio(bytes, codec: codec)
        }
    }

    private func decodeProtobufAudio(_ body: ArraySlice<UInt8>) -> UDPMessage? {
        guard let message = try? MumbleUDP_Audio(serializedBytes: Array(body)) else { return nil }
        // Without Opus data only valid as an end marker.
        guard !message.opusData.isEmpty || message.isTerminator else { return nil }
        if !message.positionalData.isEmpty && message.positionalData.count != 3 { return nil }
        let targetOrContext: UInt32 = switch role {
        case .client: message.context
        case .server: message.target
        }
        return .audio(AudioPacket(
            codec: .opus,
            targetOrContext: targetOrContext,
            senderSession: message.senderSession,
            frameNumber: message.frameNumber,
            payload: [UInt8](message.opusData),
            position: message.positionalData.isEmpty ? nil : message.positionalData,
            volumeAdjustment: message.volumeAdjustment == 0 ? nil : message.volumeAdjustment,
            isTerminator: message.isTerminator
        ))
    }

    private func decodeProtobufPing(_ body: ArraySlice<UInt8>) -> UDPMessage? {
        guard let message = try? MumbleUDP_Ping(serializedBytes: Array(body)) else { return nil }
        var ping = UDPPing(timestamp: message.timestamp,
                           requestExtendedInformation: message.requestExtendedInformation)
        if message.serverVersionV2 != 0 {
            ping.serverVersion = MumbleVersion(v2: message.serverVersionV2)
            ping.userCount = message.userCount
            ping.maxUserCount = message.maxUserCount
            ping.maxBandwidthPerUser = message.maxBandwidthPerUser
        }
        return .ping(ping)
    }

    private func decodeLegacyExtendedPing(_ bytes: [UInt8]) -> UDPPing? {
        func bigEndian32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
                | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        }
        func timestamp() -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<8 { value |= UInt64(bytes[4 + i]) << (8 * UInt64(i)) }
            return UInt64(littleEndian: value)
        }
        switch (role, bytes.count) {
        case (.client, 24):
            var ping = UDPPing(timestamp: timestamp())
            ping.serverVersion = MumbleVersion(v1: bigEndian32(0))
            ping.userCount = bigEndian32(12)
            ping.maxUserCount = bigEndian32(16)
            ping.maxBandwidthPerUser = bigEndian32(20)
            return ping
        case (.server, 12) where bytes[0..<4].allSatisfy({ $0 == 0 }):
            return UDPPing(timestamp: timestamp(), requestExtendedInformation: true)
        default:
            return nil
        }
    }

    private func decodeLegacyAudio(_ bytes: [UInt8], codec: AudioCodec) -> UDPMessage? {
        guard bytes.count >= 3 else { return nil }
        var reader = LegacyPacketReader(bytes, offset: 1)
        let targetOrContext = UInt32(bytes[0] & 0x1F)
        var senderSession: UInt32 = 0
        if role == .client {
            senderSession = UInt32(truncatingIfNeeded: reader.readVarint())
        }
        let frameNumber = reader.readVarint()

        var payload: [UInt8]
        var isTerminator = false
        switch codec {
        case .opus:
            let header = reader.readVarint()
            let size = Int(header & 0x1FFF)
            isTerminator = header & 0x2000 != 0
            payload = reader.read(count: size)
        case .celtAlpha, .celtBeta, .speex:
            // Frames with one length byte each (7 bits length, bit 7 = another
            // frame follows); an empty frame ends the transmission.
            let start = reader.offset
            var tocByte: UInt8
            repeat {
                tocByte = reader.nextByte()
                let frameSize = Int(tocByte & 0x7F)
                if frameSize == 0 { isTerminator = true }
                _ = reader.read(count: frameSize)
            } while tocByte & 0x80 != 0 && reader.isValid
            payload = Array(bytes[start..<min(reader.offset, bytes.count)])
        }
        guard reader.isValid else { return nil }

        var position: [Float]?
        if reader.remaining == 12 {
            position = [reader.readFloat(), reader.readFloat(), reader.readFloat()]
        } else if reader.remaining > 0 {
            return nil
        }

        return .audio(AudioPacket(
            codec: codec,
            targetOrContext: targetOrContext,
            senderSession: senderSession,
            frameNumber: frameNumber,
            payload: payload,
            position: position,
            volumeAdjustment: nil,
            isTerminator: isTerminator
        ))
    }
}
