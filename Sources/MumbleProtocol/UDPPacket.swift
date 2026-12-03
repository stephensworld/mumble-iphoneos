// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// Copyright The Mumble Developers (Paketformat nach MumbleProtocol.cpp)
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto
import SwiftProtobuf

/// Paketformat des Sprachkanals (UDP und `UDPTunnel`).
public enum UDPPacketFormat: Sendable, Equatable {
    /// Ab Mumble 1.5: ein Kopfbyte (0 = Audio, 1 = Ping), dann Protobuf
    /// (`MumbleUDP.Audio` bzw. `MumbleUDP.Ping`).
    case protobuf
    /// Bis Mumble 1.4: Typ in den oberen 3 Bit des Kopfbytes, Ziel/Kontext in
    /// den unteren 5 Bit, danach Varints im Format von `PacketDataStream`.
    case legacy

    /// Format für die ausgehandelte Version: beide Seiten müssen 1.5 oder
    /// neuer sein, sonst gilt das alte Format.
    public init(negotiated version: MumbleVersion) {
        self = version >= .v1_5_0 ? .protobuf : .legacy
    }

    /// Format für eine Verbindung zwischen Client- und Serverversion.
    public init(client: MumbleVersion, server: MumbleVersion?) {
        guard let server else {
            self = .legacy
            return
        }
        self.init(negotiated: min(client, server))
    }
}

/// Sprachcodec eines Audiopakets.
public enum AudioCodec: UInt8, Sendable, Equatable {
    case celtAlpha = 0
    case speex = 2
    case celtBeta = 3
    case opus = 4
}

/// Ziel (Client an Server) bzw. Kontext (Server an Client) eines Audiopakets.
public enum AudioContext {
    /// Normales Sprechen im eigenen Kanal (Ziel und Kontext).
    public static let normal: UInt32 = 0
    /// Ziel: Server-Schleife zum Selbsttest.
    public static let serverLoopback: UInt32 = 31
    /// Kontext: Rufen in einen Kanal.
    public static let shout: UInt32 = 1
    /// Kontext: Flüstern an einen Benutzer.
    public static let whisper: UInt32 = 2
    /// Kontext: empfangen über einen Kanal-Zuhörer.
    public static let listen: UInt32 = 3
}

/// Ein Audiopaket des Sprachkanals.
public struct AudioPacket: Sendable, Equatable {
    public var codec: AudioCodec
    /// Ziel beim Senden, Kontext beim Empfang (siehe `AudioContext`).
    public var targetOrContext: UInt32
    /// Sitzung des Sprechers; nur in Paketen vom Server gesetzt.
    public var senderSession: UInt32
    /// Laufende Nummer des ersten enthaltenen Frames (in 10-ms-Schritten).
    public var frameNumber: UInt64
    /// Codec-Nutzlast (bei Opus genau ein Opus-Paket).
    public var payload: [UInt8]
    /// Position des Sprechers (x, y, z), sofern mitgeschickt.
    public var position: [Float]?
    /// Lautstärkefaktor vom Server; `nil` heißt unverändert.
    public var volumeAdjustment: Float?
    /// Letztes Paket einer Übertragung.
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

/// UDP-Ping zur Prüfung der Verbindung und Laufzeitmessung.
public struct UDPPing: Sendable, Equatable {
    /// Vom Client frei gewählter Zeitstempel, den der Server zurückschickt.
    public var timestamp: UInt64
    public var requestExtendedInformation: Bool
    /// Nur in erweiterten Antworten des Servers.
    public var serverVersion: MumbleVersion?
    public var userCount: UInt32?
    public var maxUserCount: UInt32?
    public var maxBandwidthPerUser: UInt32?

    public init(timestamp: UInt64, requestExtendedInformation: Bool = false) {
        self.timestamp = timestamp
        self.requestExtendedInformation = requestExtendedInformation
    }
}

/// Inhalt eines (entschlüsselten) UDP-Pakets oder eines `UDPTunnel`.
public enum UDPMessage: Sendable, Equatable {
    case audio(AudioPacket)
    case ping(UDPPing)
}

/// Fehler beim Kodieren eines UDP-Pakets.
public enum UDPPacketError: Error, Sendable, Equatable {
    case payloadTooLarge
    case unsupportedCodec
    case serializationFailed
}

/// Kodiert und dekodiert Sprachkanal-Pakete in beiden Formaten.
///
/// Die Rolle bestimmt, welche Felder vorkommen: Pakete vom Server tragen die
/// Sitzung des Sprechers und einen Kontext, Pakete vom Client ein Ziel.
/// Nachgebildet nach `MumbleProtocol.cpp` des Desktop-Clients.
public struct UDPPacketCodec: Sendable {
    public enum Role: Sendable { case client, server }

    /// Größte Paketgröße, die der Desktop-Client annimmt.
    public static let maxPacketSize = 1024

    /// Kopfbytes im Protobuf-Format.
    static let protobufAudioHeader: UInt8 = 0
    static let protobufPingHeader: UInt8 = 1
    /// Typkennungen im alten Format (obere 3 Bit).
    static let legacyPingType: UInt8 = 1

    public var format: UDPPacketFormat
    public var role: Role

    public init(format: UDPPacketFormat, role: Role = .client) {
        self.format = format
        self.role = role
    }

    // MARK: Kodieren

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
                // Nutzlast enthält bereits die Längenbytes der Frames.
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
                // 4 Nullbytes, dann der Zeitstempel in Maschinenreihenfolge
                // (der Server gibt ihn unverändert zurück).
                var buffer = [UInt8](repeating: 0, count: 4)
                withUnsafeBytes(of: ping.timestamp.littleEndian) { buffer += $0 }
                return buffer
            }
            if role == .server, let version = ping.serverVersion {
                // Antwort mit Serverdaten: Version (alt), Zeitstempel,
                // Benutzer, Höchstzahl, Bandbreite; Zahlen in Big-Endian.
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

    // MARK: Dekodieren

    /// Dekodiert ein entschlüsseltes Paket; `nil` bei ungültigem Inhalt.
    ///
    /// - Parameter unencrypted: `true` nur für unverschlüsselte Datagramme.
    ///   Erweiterte Pings im alten Format (12 bzw. 24 Byte ohne Kopfbyte)
    ///   gibt es nur dort; verschlüsselt oder im Tunnel wäre ein Paket dieser
    ///   Länge sonst nicht von Audio zu unterscheiden.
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
            // Ein Ping im neuen Format kann auch bei unbekannter Gegenversion kommen.
            if header == Self.protobufPingHeader {
                return decodeProtobufPing(bytes[1...])
            }
            // Erweiterte Pings im alten Format haben kein Kopfbyte.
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
        // Ohne Opus-Daten nur als Endmarke gültig.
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
            // Frames mit je einem Längenbyte (7 Bit Länge, Bit 7 = weiterer
            // Frame folgt); ein leerer Frame beendet die Übertragung.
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
