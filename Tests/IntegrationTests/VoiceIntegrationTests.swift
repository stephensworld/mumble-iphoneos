// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import MumbleKit
import Testing

@Suite("Voice via a local mumble-server", .serialized, .enabled(if: LocalMumbleServer.isAvailable),
       .timeLimit(LocalMumbleServer.testTimeLimit))
struct VoiceIntegrationTests {
    private func makeClient(server: LocalMumbleServer, name: String, udp: Bool) -> (MumbleClient, POSIXDatagramTransport?) {
        let datagram = udp ? POSIXDatagramTransport(host: "127.0.0.1", port: server.port) : nil
        let client = MumbleClient(
            controlTransport: OpenSSLProcessTransport(host: "127.0.0.1", port: server.port),
            datagramTransport: datagram,
            configuration: ClientConfiguration(username: name, release: "MumbleKit-Swift Tests",
                                               pingInterval: .seconds(1))
        )
        return (client, datagram)
    }

    private func waitForPath(_ client: MumbleClient, _ path: VoicePath, timeout: Duration = .seconds(8)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await client.voiceStatus().path == path { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("path \(path) not reached: \(await client.voiceStatus())")
        throw CancellationError()
    }

    /// The sender speaks a sine tone for 1 s (50 Opus packets of 20 ms); the
    /// receiver decodes it. Result: samples and RMS.
    private func transmit(from sender: MumbleClient, to receiver: MumbleClient,
                          senderSession: UInt32) async throws -> (samples: Int, rms: Float, talking: Bool) {
        let frames = receiver.voiceFrames
        let collector = Task { () -> (Int, Float, Bool) in
            var count = 0
            var energy: Float = 0
            var talking = false
            for await frame in frames where frame.session == senderSession {
                count += frame.samples.count
                energy += frame.samples.reduce(0) { $0 + $1 * $1 }
                if await receiver.session.state.users[senderSession]?.isTalking == true { talking = true }
                if frame.isLastFrame { break }
            }
            return (count, count > 0 ? (energy / Float(count)).squareRoot() : 0, talking)
        }

        let encoder = try OpusEncoder()
        encoder.bitrate = 40_000
        let clock = ContinuousClock()
        var next = clock.now
        for i in 0..<50 {
            let pcm = (0..<960).map { n in
                0.5 * Float(sin(2 * Double.pi * 440 * Double(i * 960 + n) / 48_000))
            }
            let packet = AudioPacket(targetOrContext: AudioContext.normal, frameNumber: UInt64(i * 2),
                                     payload: try encoder.encode(pcm), isTerminator: i == 49)
            await sender.sendAudio(packet)
            next += .milliseconds(20)
            try await clock.sleep(until: next)
        }

        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            collector.cancel()
        }
        let result = await collector.value
        timeout.cancel()
        return result
    }

    /// The sender holds the push-to-talk button for 1 s and feeds a 440 Hz tone
    /// in 10 ms chunks through the client's transmit path (like the microphone);
    /// the receiver decodes it. Result: samples, RMS, estimated frequency,
    /// whether the sender counted as talking at the receiver, and whether it
    /// saw itself as talking.
    private func transmitWithPushToTalk(from sender: MumbleClient, to receiver: MumbleClient,
                                        senderSession: UInt32)
        async throws -> (samples: Int, rms: Float, frequency: Double, talking: Bool, ownTalking: Bool)
    {
        let frames = receiver.voiceFrames
        let collector = Task { () -> ([Float], Bool) in
            var samples: [Float] = []
            var talking = false
            for await frame in frames where frame.session == senderSession {
                samples += frame.samples
                if await receiver.session.state.users[senderSession]?.isTalking == true { talking = true }
                if frame.isLastFrame { break }
            }
            return (samples, talking)
        }

        let clock = ContinuousClock()
        var next = clock.now
        var ownTalking = false
        sender.setTransmitting(true)
        for i in 0..<100 {
            sender.processMicrophone((0..<480).map { n in
                0.5 * Float(sin(2 * Double.pi * 440 * Double(i * 480 + n) / 48_000))
            })
            if i == 50 { ownTalking = await sender.session.state.users[senderSession]?.isTalking == true }
            next += .milliseconds(10)
            try await clock.sleep(until: next)
        }
        sender.setTransmitting(false)
        sender.processMicrophone([Float](repeating: 0, count: 480))

        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            collector.cancel()
        }
        let (samples, talking) = await collector.value
        timeout.cancel()

        // RMS and frequency from the middle (without attack and decay).
        let middle = samples.count > 9_600 ? Array(samples[4_800..<(samples.count - 4_800)]) : samples
        let rms = middle.isEmpty ? 0 : (middle.reduce(0) { $0 + $1 * $1 } / Float(middle.count)).squareRoot()
        var crossings = 0
        for i in middle.indices.dropFirst() where (middle[i - 1] < 0) != (middle[i] < 0) { crossings += 1 }
        let frequency = middle.isEmpty ? 0 : Double(crossings) / 2 / (Double(middle.count) / 48_000)
        return (samples.count, rms, frequency, talking, ownTalking)
    }

    @Test func pushToTalkSineOverUDP() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let (listener, _) = makeClient(server: server, name: "Hoerer", udp: true)
        let (speaker, _) = makeClient(server: server, name: "Sprecher", udp: true)
        try await listener.connect()
        try await listener.waitUntilSynchronized()
        try await speaker.connect()
        try await speaker.waitUntilSynchronized()
        try await waitForPath(listener, .udp)
        try await waitForPath(speaker, .udp)
        let speakerSession = try #require(await speaker.session.state.ownSession)

        let result = try await transmitWithPushToTalk(from: speaker, to: listener, senderSession: speakerSession)
        #expect(result.samples >= 90 * 480)
        #expect(result.rms > 0.2)
        #expect(abs(result.frequency - 440) < 15)
        #expect(result.talking)
        #expect(result.ownTalking)
        #expect(await listener.voiceStatus().udpPacketsReceived >= 45)
        #expect(await listener.voiceStatus().tunnelPacketsReceived == 0)
        // The talking indicator ends after its hangover.
        try await Task.sleep(for: .milliseconds(600))
        #expect(await speaker.session.state.users[speakerSession]?.isTalking == false)

        await speaker.disconnect()
        await listener.disconnect()
    }

    @Test func pushToTalkSineOverTunnel() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let (listener, _) = makeClient(server: server, name: "Hoerer", udp: false)
        let (speaker, _) = makeClient(server: server, name: "Sprecher", udp: false)
        try await listener.connect()
        try await listener.waitUntilSynchronized()
        try await speaker.connect()
        try await speaker.waitUntilSynchronized()
        #expect(await speaker.voiceStatus().path == .tunnel)
        let speakerSession = try #require(await speaker.session.state.ownSession)

        let result = try await transmitWithPushToTalk(from: speaker, to: listener, senderSession: speakerSession)
        #expect(result.samples >= 90 * 480)
        #expect(result.rms > 0.2)
        #expect(abs(result.frequency - 440) < 15)
        #expect(result.talking)
        #expect(await listener.voiceStatus().tunnelPacketsReceived >= 45)

        await speaker.disconnect()
        await listener.disconnect()
    }

    @Test func selfMuteIsVisibleToOthersAndBlocksAudio() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let (listener, _) = makeClient(server: server, name: "Hoerer", udp: false)
        let (speaker, _) = makeClient(server: server, name: "Sprecher", udp: false)
        try await listener.connect()
        try await listener.waitUntilSynchronized()
        try await speaker.connect()
        try await speaker.waitUntilSynchronized()
        let speakerSession = try #require(await speaker.session.state.ownSession)

        try await speaker.setSelfDeaf(true)
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if await listener.session.state.users[speakerSession]?.isSelfDeafened == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let seen = await listener.session.state.users[speakerSession]
        #expect(seen?.isSelfDeafened == true)
        #expect(seen?.isSelfMuted == true)

        speaker.setTransmitting(true)
        for _ in 0..<20 { speaker.processMicrophone([Float](repeating: 0.2, count: 480)) }
        #expect(!speaker.transmitter.isTransmitting)
        speaker.setTransmitting(false)

        try await speaker.setSelfDeaf(false)
        let undeafDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < undeafDeadline {
            if await listener.session.state.users[speakerSession]?.isSelfDeafened == false { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await listener.session.state.users[speakerSession]?.isSelfMuted == false)

        await speaker.disconnect()
        await listener.disconnect()
    }

    @Test func audioOverUDP() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let (listener, _) = makeClient(server: server, name: "Hoerer", udp: true)
        let (speaker, _) = makeClient(server: server, name: "Sprecher", udp: true)
        try await listener.connect()
        try await listener.waitUntilSynchronized()
        try await speaker.connect()
        try await speaker.waitUntilSynchronized()
        try await waitForPath(listener, .udp)
        try await waitForPath(speaker, .udp)
        let speakerSession = try #require(await speaker.session.state.ownSession)

        let result = try await transmit(from: speaker, to: listener, senderSession: speakerSession)
        #expect(result.samples >= 45 * 960)
        #expect(result.rms > 0.2)
        #expect(result.talking)
        let status = await listener.voiceStatus()
        #expect(status.udpPacketsReceived >= 45)
        #expect(status.tunnelPacketsReceived == 0)
        #expect(status.local.good >= 45)

        await speaker.disconnect()
        await listener.disconnect()
    }

    @Test func audioOverTunnelWhenUDPIsBlocked() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        // Listener without UDP, speaker with UDP whose responses get lost.
        let (listener, _) = makeClient(server: server, name: "Hoerer", udp: false)
        let (speaker, speakerUDP) = makeClient(server: server, name: "Sprecher", udp: true)
        speakerUDP?.dropIncoming = true
        try await listener.connect()
        try await listener.waitUntilSynchronized()
        try await speaker.connect()
        try await speaker.waitUntilSynchronized()
        try await Task.sleep(for: .seconds(2))
        #expect(await listener.voiceStatus().path == .tunnel)
        #expect(await speaker.voiceStatus().path == .tunnel)
        let speakerSession = try #require(await speaker.session.state.ownSession)

        let result = try await transmit(from: speaker, to: listener, senderSession: speakerSession)
        #expect(result.samples >= 45 * 960)
        #expect(result.rms > 0.2)
        let status = await listener.voiceStatus()
        #expect(status.tunnelPacketsReceived >= 45)
        #expect(status.udpPacketsReceived == 0)

        await speaker.disconnect()
        await listener.disconnect()
    }
}
#endif
