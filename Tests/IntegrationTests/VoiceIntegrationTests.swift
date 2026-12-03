// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import MumbleKit
import Testing

@Suite("Sprache über lokalen mumble-server", .serialized, .enabled(if: LocalMumbleServer.isAvailable))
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
        Issue.record("Weg \(path) nicht erreicht: \(await client.voiceStatus())")
        throw CancellationError()
    }

    /// Sender spricht 1 s (50 Opus-Pakete à 20 ms) einen Sinuston; der
    /// Empfänger dekodiert ihn. Ergebnis: Samples und Effektivwert.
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

        // Hörer ohne UDP, Sprecher mit UDP, dessen Antworten verloren gehen.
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
