// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import Testing
@testable import MumbleProtocol

@Suite("Varints in the legacy UDP format")
struct LegacyVarintTests {
    static let cases: [(UInt64, [UInt8])] = [
        (UInt64(0), [0x00]),
        (0x7F, [0x7F]),
        (0x80, [0x80, 0x80]),
        (0x3FFF, [0xBF, 0xFF]),
        (0x4000, [0xC0, 0x40, 0x00]),
        (0x1F_FFFF, [0xDF, 0xFF, 0xFF]),
        (0x20_0000, [0xE0, 0x20, 0x00, 0x00]),
        (0x0FFF_FFFF, [0xEF, 0xFF, 0xFF, 0xFF]),
        (0x1000_0000, [0xF0, 0x10, 0x00, 0x00, 0x00]),
        (0x1_0000_0000, [0xF4, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]),
        (UInt64.max, [0xFC]),             // -1
        (UInt64.max - 3, [0xFF]),         // -4
        (UInt64.max - 4, [0xF8, 0x04]),   // -5
    ]

    @Test(arguments: cases)
    func roundTrip(value: UInt64, encoded: [UInt8]) {
        #expect(LegacyVarint.encode(value) == encoded)
        var reader = LegacyPacketReader(encoded)
        #expect(reader.readVarint() == value)
        #expect(reader.isValid)
        #expect(reader.remaining == 0)
    }

    @Test func truncatedInputIsInvalid() {
        var reader = LegacyPacketReader([0xF0, 0x01])
        _ = reader.readVarint()
        #expect(!reader.isValid)
    }
}

@Suite("UDP packet formats")
struct UDPPacketTests {
    @Test func formatFollowsNegotiatedVersion() {
        #expect(UDPPacketFormat(negotiated: MumbleVersion(1, 5, 0)) == .protobuf)
        #expect(UDPPacketFormat(negotiated: MumbleVersion(1, 4, 287)) == .legacy)
        #expect(UDPPacketFormat(client: .client, server: MumbleVersion(1, 5, 517)) == .protobuf)
        #expect(UDPPacketFormat(client: .client, server: MumbleVersion(1, 3, 4)) == .legacy)
        #expect(UDPPacketFormat(client: .client, server: nil) == .legacy)
    }

    private let sample = AudioPacket(
        targetOrContext: AudioContext.whisper,
        senderSession: 42,
        frameNumber: 1234,
        payload: [0xF8, 0x01, 0x02, 0x03],
        position: [1.5, -2, 3.25],
        isTerminator: true
    )

    @Test(arguments: [UDPPacketFormat.protobuf, .legacy])
    func audioRoundTripServerToClient(format: UDPPacketFormat) throws {
        let server = UDPPacketCodec(format: format, role: .server)
        let client = UDPPacketCodec(format: format, role: .client)
        let bytes = try server.encode(sample)
        #expect(client.decode(bytes) == .audio(sample))
    }

    @Test(arguments: [UDPPacketFormat.protobuf, .legacy])
    func audioRoundTripClientToServer(format: UDPPacketFormat) throws {
        var packet = sample
        packet.senderSession = 0
        packet.position = nil
        packet.isTerminator = false
        let client = UDPPacketCodec(format: format, role: .client)
        let server = UDPPacketCodec(format: format, role: .server)
        #expect(server.decode(try client.encode(packet)) == .audio(packet))
    }

    /// Byte sequence as from the desktop server (legacy, Opus, session 5, frame 2,
    /// 3 bytes payload, context 0, last packet).
    @Test func legacyOpusBytes() throws {
        let bytes: [UInt8] = [0x80, 0x05, 0x02, 0xA0, 0x03, 0xAA, 0xBB, 0xCC]
        let message = UDPPacketCodec(format: .legacy, role: .client).decode(bytes)
        let expected = AudioPacket(senderSession: 5, frameNumber: 2, payload: [0xAA, 0xBB, 0xCC], isTerminator: true)
        #expect(message == .audio(expected))
        #expect(try UDPPacketCodec(format: .legacy, role: .server).encode(expected) == bytes)
    }

    @Test func protobufAudioBytes() throws {
        var message = MumbleUDP_Audio()
        message.context = 1
        message.senderSession = 7
        message.frameNumber = 99
        message.opusData = .init([1, 2, 3])
        message.volumeAdjustment = 0.5
        let bytes: [UInt8] = [0] + (try message.serializedBytes() as [UInt8])
        let decoded = UDPPacketCodec(format: .protobuf, role: .client).decode(bytes)
        #expect(decoded == .audio(AudioPacket(targetOrContext: 1, senderSession: 7, frameNumber: 99,
                                              payload: [1, 2, 3], volumeAdjustment: 0.5)))
    }

    @Test func legacySpeexFramesAreKeptWhole() {
        // Speex, session 1, frame 0, two frames (2 and 1 bytes), then an empty frame.
        let bytes: [UInt8] = [0x40, 0x01, 0x00, 0x82, 0x11, 0x22, 0x81, 0x33, 0x00]
        guard case .audio(let audio)? = UDPPacketCodec(format: .legacy, role: .client).decode(bytes) else {
            Issue.record("not an audio packet")
            return
        }
        #expect(audio.codec == .speex)
        #expect(audio.payload == [0x82, 0x11, 0x22, 0x81, 0x33, 0x00])
        #expect(audio.isTerminator)
    }

    @Test(arguments: [UDPPacketFormat.protobuf, .legacy])
    func pingRoundTrip(format: UDPPacketFormat) throws {
        let codec = UDPPacketCodec(format: format, role: .client)
        let ping = UDPPing(timestamp: 0x1234_5678_9ABC)
        #expect(codec.decode(try codec.encode(ping)) == .ping(ping))
    }

    @Test func legacyPingBytes() throws {
        let codec = UDPPacketCodec(format: .legacy, role: .client)
        #expect(try codec.encode(UDPPing(timestamp: 5)) == [0x20, 0x05])
    }

    @Test func protobufPingIsUnderstoodInLegacyMode() throws {
        let ping = UDPPing(timestamp: 77)
        let bytes = try UDPPacketCodec(format: .protobuf).encode(ping)
        #expect(bytes.first == 1)
        #expect(UDPPacketCodec(format: .legacy).decode(bytes) == .ping(ping))
    }

    @Test func extendedPingRoundTrip() throws {
        for format in [UDPPacketFormat.protobuf, .legacy] {
            let request = UDPPing(timestamp: 1000, requestExtendedInformation: true)
            let clientCodec = UDPPacketCodec(format: format, role: .client)
            let serverCodec = UDPPacketCodec(format: format, role: .server)
            #expect(serverCodec.decode(try clientCodec.encode(request), unencrypted: true) == .ping(request))

            var reply = UDPPing(timestamp: 1000)
            reply.serverVersion = MumbleVersion(1, 4, 0)
            reply.userCount = 3
            reply.maxUserCount = 100
            reply.maxBandwidthPerUser = 72000
            #expect(clientCodec.decode(try serverCodec.encode(reply), unencrypted: true) == .ping(reply),
                    "\(format)")
        }
    }

    @Test func legacyAudioOf24BytesIsNotAnExtendedPing() throws {
        // Opus packet in the legacy format that happens to be 24 bytes long.
        let packet = AudioPacket(senderSession: 7, frameNumber: 4, payload: Array(repeating: 0x5A, count: 20))
        let server = UDPPacketCodec(format: .legacy, role: .server)
        let client = UDPPacketCodec(format: .legacy, role: .client)
        let bytes = try server.encode(packet)
        #expect(bytes.count == 24)
        // Encrypted and in the tunnel: audio.
        #expect(client.decode(bytes) == .audio(packet))
        // Unencrypted, it can only be a ping response.
        guard case .ping? = client.decode(bytes, unencrypted: true) else {
            Issue.record("expected when unencrypted: extended ping")
            return
        }
        // Extended pings are not valid when encrypted.
        var reply = UDPPing(timestamp: 1000)
        reply.serverVersion = MumbleVersion(1, 4, 0)
        reply.userCount = 3
        reply.maxUserCount = 100
        reply.maxBandwidthPerUser = 72000
        let legacyReply = try server.encode(reply)
        #expect(legacyReply.count == 24)
        #expect(client.decode(legacyReply) != .ping(reply))
    }

    @Test(arguments: [UDPPacketFormat.protobuf, .legacy])
    func terminatorWithoutAudioIsAccepted(format: UDPPacketFormat) throws {
        let packet = AudioPacket(senderSession: 3, frameNumber: 40, payload: [], isTerminator: true)
        let server = UDPPacketCodec(format: format, role: .server)
        let client = UDPPacketCodec(format: format, role: .client)
        #expect(client.decode(try server.encode(packet)) == .audio(packet))
    }

    @Test func invalidPacketsAreRejected() {
        let protobuf = UDPPacketCodec(format: .protobuf)
        let legacy = UDPPacketCodec(format: .legacy)
        #expect(protobuf.decode([]) == nil)
        #expect(protobuf.decode([0]) == nil)
        #expect(protobuf.decode([7, 1, 2]) == nil)
        #expect(protobuf.decode([0, 0xFF, 0xFF]) == nil)
        // Audio without payload is invalid.
        #expect(protobuf.decode([0, 0x18, 0x01]) == nil)
        // Opus length larger than the packet.
        #expect(legacy.decode([0x80, 0x01, 0x00, 0x10, 0x01]) == nil)
        // Excess bytes that are not a position.
        #expect(legacy.decode([0x80, 0x01, 0x00, 0x01, 0xAA, 0x01, 0x02]) == nil)
    }
}
