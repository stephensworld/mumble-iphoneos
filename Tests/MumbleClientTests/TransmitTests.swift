// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleAudio
import MumbleModel
import MumbleProto
import MumbleProtocol
import MumbleTransport
import Testing
@testable import MumbleClient

@Suite("Client: transmitting")
struct TransmitTests {
    private func connectedClient(serverVersion: MumbleVersion,
                                 settings: TransmitSettings = .init(),
                                 maxBandwidth: UInt32? = nil) async throws -> (MumbleClient, InMemoryTransport) {
        let transport = InMemoryTransport()
        let server = FakeVoiceServer()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE"),
                                  transmitSettings: settings)
        try await client.connect()
        var version = MumbleProto_Version()
        version.versionV1 = serverVersion.v1
        if serverVersion >= .v1_5_0 { version.versionV2 = serverVersion.v2 }
        var root = MumbleProto_ChannelState()
        root.channelID = 0
        root.name = "Root"
        var own = MumbleProto_UserState()
        own.session = 1
        own.name = "DL4STE"
        var sync = MumbleProto_ServerSync()
        sync.session = 1
        if let maxBandwidth { sync.maxBandwidth = maxBandwidth }
        for message: ControlMessage in [.version(version), .cryptSetup(server.setup), .channelState(root),
                                        .userState(own), .serverSync(sync)] {
            await transport.deliver(try message.encoded())
        }
        try await client.waitUntilSynchronized()
        return (client, transport)
    }

    /// Reads sent control messages until `done` is satisfied.
    private func collect(_ transport: InMemoryTransport, timeout: Duration = .seconds(3),
                         until done: @escaping @Sendable ([ControlMessage]) -> Bool) async throws -> [ControlMessage] {
        let outgoing = transport.outgoing
        let reader = Task { () -> [ControlMessage] in
            var decoder = ControlFrameDecoder()
            var messages: [ControlMessage] = []
            for await chunk in outgoing {
                for frame in (try? decoder.feed(chunk)) ?? [] {
                    if let message = try? ControlMessage(frame: frame) { messages.append(message) }
                }
                if done(messages) || Task.isCancelled { break }
            }
            return messages
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            reader.cancel()
        }
        let result = await reader.value
        timer.cancel()
        return result
    }

    private static func tunnelled(_ messages: [ControlMessage], format: UDPPacketFormat) -> [AudioPacket] {
        let codec = UDPPacketCodec(format: format, role: .server)
        return messages.compactMap { message in
            guard case .udpTunnel(let bytes) = message, case .audio(let packet)? = codec.decode(bytes) else { return nil }
            return packet
        }
    }

    @Test(arguments: [(MumbleVersion(1, 3, 4), UDPPacketFormat.legacy), (MumbleVersion(1, 5, 735), .protobuf)])
    func pushToTalkSendsThroughTunnel(_ version: MumbleVersion, _ format: UDPPacketFormat) async throws {
        let (client, transport) = try await connectedClient(serverVersion: version)
        #expect(await client.voiceStatus().format == format)

        let talking = Task { () -> [Bool] in
            var seen: [Bool] = []
            for await snapshot in await client.session.snapshots() {
                let value = snapshot.users[1]?.isTalking ?? false
                if seen.last != value { seen.append(value) }
                if seen == [false, true, false] || seen == [true, false] { break }
            }
            return seen
        }

        client.setTransmitting(true)
        for i in 0..<10 {
            client.processMicrophone((0..<480).map { 0.3 * Float(sin(Double(i * 480 + $0) * 0.0576)) })
        }
        client.setTransmitting(false)
        client.processMicrophone([Float](repeating: 0, count: 480))

        let messages = try await collect(transport) { messages in
            Self.tunnelled(messages, format: format).contains(where: \.isTerminator)
        }
        let packets = Self.tunnelled(messages, format: format)
        #expect(packets.count == 6)
        #expect(packets.map(\.frameNumber) == [0, 2, 4, 6, 8, 10])
        #expect(packets.last?.isTerminator == true)
        #expect(packets.allSatisfy { $0.targetOrContext == AudioContext.normal })
        let decoder = try OpusDecoder()
        for packet in packets { #expect(try decoder.decode(packet.payload).count == 960) }

        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            talking.cancel()
        }
        #expect(await talking.value.suffix(2) == [true, false])
        timeout.cancel()
        await client.disconnect()
    }

    @Test func serverBandwidthLimitLowersBitrate() async throws {
        let (client, transport) = try await connectedClient(serverVersion: MumbleVersion(1, 5, 735),
                                                            settings: .init(mode: .continuous, bitrate: 40_000),
                                                            maxBandwidth: 32_000)
        #expect(client.transmitSettings.bitrate == 40_000)
        #expect(client.effectiveBitrate == 24_000)
        #expect(client.effectiveTransmitSettings.framesPerPacket == 4)

        // Without UDP it goes through the tunnel: more overhead, lower bitrate.
        client.processMicrophone((0..<480 * 8).map { 0.3 * Float(sin(Double($0) * 0.0576)) })
        let messages = try await collect(transport) { Self.tunnelled($0, format: .protobuf).count >= 2 }
        let packets = Self.tunnelled(messages, format: .protobuf)
        #expect(packets.count == 2)
        #expect(packets.allSatisfy { OpusDecoder.sampleCount(of: $0.payload) == 1_920 })
        let deadline = ContinuousClock.now + .seconds(2)
        while client.effectiveBitrate != 21_000 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(client.effectiveBitrate == 21_000)

        // ServerConfig raises the limit.
        var config = MumbleProto_ServerConfig()
        config.maxBandwidth = 558_000
        await transport.deliver(try ControlMessage.serverConfig(config).encoded())
        while client.effectiveBitrate != 40_000 && ContinuousClock.now < deadline + .seconds(2) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(client.effectiveBitrate == 40_000)
        #expect(client.effectiveTransmitSettings.framesPerPacket == 2)
        await client.disconnect()
    }

    @Test func voiceActivationAndContinuousModes() async throws {
        let (client, transport) = try await connectedClient(serverVersion: MumbleVersion(1, 5, 735),
                                                            settings: .init(mode: .continuous))
        client.processMicrophone([Float](repeating: 0, count: 480 * 4))
        var messages = try await collect(transport) { Self.tunnelled($0, format: .protobuf).count >= 2 }
        #expect(Self.tunnelled(messages, format: .protobuf).count == 2)

        // Voice activation: silence ends the transmission after the hold time.
        client.setTransmitMode(.voiceActivation)
        #expect(client.transmitSettings.mode == .voiceActivation)
        let optionalClient: MumbleClient? = client
        optionalClient?.transmitSettings.voiceActivation.holdFrames = 20
        #expect(client.transmitSettings.voiceActivation.holdFrames == 20)
        client.processMicrophone([Float](repeating: 0, count: 480 * 40))
        messages = try await collect(transport) { Self.tunnelled($0, format: .protobuf).contains(where: \.isTerminator) }
        #expect(Self.tunnelled(messages, format: .protobuf).last?.isTerminator == true)
        await client.disconnect()
    }

    @Test func restoredDeafReturnsToTheMuteStateFromBefore() async throws {
        let (client, transport) = try await connectedClient(serverVersion: MumbleVersion(1, 5, 735),
                                                            settings: .init(mode: .continuous))
        // After reconnecting: deafened again, muted before deafening.
        try await client.setSelfDeaf(true, mutedBeforeDeaf: true)
        var echo = MumbleProto_UserState()
        echo.session = 1
        echo.selfDeaf = true
        echo.selfMute = true
        await transport.deliver(try ControlMessage.userState(echo).encoded())
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.session.state.ownUser?.isSelfDeafened != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await client.setSelfDeaf(false)

        let messages = try await collect(transport) { messages in
            messages.filter { if case .userState = $0 { true } else { false } }.count >= 2
        }
        let states = messages.compactMap { message -> MumbleProto_UserState? in
            if case .userState(let state) = message { return state }
            return nil
        }
        #expect(states.count == 2)
        #expect(states.last.map { $0.hasSelfDeaf && !$0.selfDeaf && $0.hasSelfMute && $0.selfMute } == true)
        #expect(client.transmitter.isMuted)
        await client.disconnect()
    }

    @Test func selfMuteAndDeafSendUserStateAndStopSending() async throws {
        let (client, transport) = try await connectedClient(serverVersion: MumbleVersion(1, 5, 735),
                                                            settings: .init(mode: .continuous))
        try await client.setSelfMute(true)
        #expect(client.transmitter.isMuted)
        client.processMicrophone([Float](repeating: 0.1, count: 480 * 10))
        #expect(!client.transmitter.isTransmitting)

        try await client.setSelfDeaf(true)
        try await client.setSelfDeaf(false)
        try await client.setSelfMute(false)
        #expect(!client.transmitter.isMuted)

        let messages = try await collect(transport) { messages in
            messages.filter { if case .userState = $0 { true } else { false } }.count >= 4
        }
        let states = messages.compactMap { message -> MumbleProto_UserState? in
            if case .userState(let state) = message { return state }
            return nil
        }
        #expect(states.count == 4)
        #expect(states.allSatisfy { $0.session == 1 })
        #expect(states[0].hasSelfMute && states[0].selfMute)
        #expect(states[1].selfDeaf && states[1].selfMute)
        #expect(states[2].hasSelfDeaf && !states[2].selfDeaf)
        #expect(states[3].hasSelfMute && !states[3].selfMute)

        // The server reports us as muted: no transmitting, even if not self-muted.
        var muted = MumbleProto_UserState()
        muted.session = 1
        muted.mute = true
        await transport.deliver(try ControlMessage.userState(muted).encoded())
        let deadline = ContinuousClock.now + .seconds(2)
        while !client.transmitter.isMuted, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(client.transmitter.isMuted)
        await client.disconnect()
    }
}
