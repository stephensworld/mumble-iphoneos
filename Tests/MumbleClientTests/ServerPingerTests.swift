// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol
import MumbleTransport
import Testing
@testable import MumbleClient

@Suite("Server ping without login")
struct ServerPingerTests {
    /// Answers extended ping requests like a server.
    private func answer(on transport: InMemoryDatagramTransport, format: UDPPacketFormat,
                        skip: Int = 0, delay: Duration = .zero) -> Task<Int, Never> {
        Task {
            let codec = UDPPacketCodec(format: .legacy, role: .server)
            let reply = UDPPacketCodec(format: format, role: .server)
            var requests = 0
            for await datagram in transport.outgoing {
                guard case .ping(let ping)? = codec.decode(datagram, unencrypted: true),
                      ping.requestExtendedInformation else { continue }
                requests += 1
                if requests <= skip { continue }
                var response = UDPPing(timestamp: ping.timestamp)
                response.serverVersion = MumbleVersion(1, 5, 735)
                response.userCount = 7
                response.maxUserCount = 100
                response.maxBandwidthPerUser = 72_000
                try? await Task.sleep(for: delay)
                await transport.deliver(try! reply.encode(response))
            }
            return requests
        }
    }

    @Test func legacyReplyCarriesServerInfo() async throws {
        let transport = InMemoryDatagramTransport()
        let server = answer(on: transport, format: .legacy, delay: .milliseconds(30))
        let info = try await ServerPinger.ping(using: transport, timeout: .seconds(2))
        #expect(info.version == MumbleVersion(1, 5, 255))   // legacy format: patch at most 255
        #expect(info.userCount == 7)
        #expect(info.maxUserCount == 100)
        #expect(info.maxBandwidthPerUser == 72_000)
        #expect(info.latencyMilliseconds >= 25)
        #expect(info.latencyMilliseconds < 1_000)
        #expect(await transport.isClosed)
        #expect(await server.value == 1)
        // Request: 4 zero bytes and an 8-byte timestamp.
        let sent = await transport.sentDatagrams
        #expect(sent.first?.count == 12)
        #expect(sent.first?.prefix(4).allSatisfy { $0 == 0 } == true)
    }

    @Test func protobufReplyIsUnderstood() async throws {
        let transport = InMemoryDatagramTransport()
        _ = answer(on: transport, format: .protobuf)
        let info = try await ServerPinger.ping(using: transport)
        #expect(info.version == MumbleVersion(1, 5, 735))
        #expect(info.userCount == 7)
    }

    @Test func lostRequestIsRepeated() async throws {
        let transport = InMemoryDatagramTransport()
        let server = answer(on: transport, format: .legacy, skip: 1)
        let info = try await ServerPinger.ping(using: transport, timeout: .milliseconds(600), attempts: 3)
        #expect(info.maxUserCount == 100)
        #expect(await server.value == 2)
    }

    @Test func silentServerTimesOut() async {
        let transport = InMemoryDatagramTransport()
        await transport.setBlocked(true)
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: ServerPingError.timeout) {
            try await ServerPinger.ping(using: transport, timeout: .milliseconds(300), attempts: 2)
        }
        #expect(start.duration(to: clock.now) < .seconds(2))
        #expect(await transport.isClosed)
    }

    @Test func connectThatKeepsWaitingTimesOut() async {
        let transport = StuckDatagramTransport()
        let start = ContinuousClock.now
        await #expect(throws: ServerPingError.timeout) {
            try await ServerPinger.ping(using: transport, timeout: .milliseconds(200))
        }
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(await transport.isClosed)
    }
}
