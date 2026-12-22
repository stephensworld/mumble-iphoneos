// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleCrypto
import MumbleProto
import MumbleProtocol
import MumbleTransport
import Testing
@testable import MumbleClient

/// Server side of the voice channel for tests.
struct FakeVoiceServer {
    let crypt = CryptState()
    let setup: MumbleProto_CryptSetup
    let codec: UDPPacketCodec

    init(format: UDPPacketFormat = .protobuf) {
        crypt.generateKey()
        // From the server's point of view, the client nonce is the decryption nonce.
        var setup = MumbleProto_CryptSetup()
        setup.key = Data(crypt.rawKey)
        setup.clientNonce = Data(crypt.decryptIV)
        setup.serverNonce = Data(crypt.encryptIV)
        self.setup = setup
        codec = UDPPacketCodec(format: format, role: .server)
    }

    func encrypt(_ message: UDPMessage) throws -> [UInt8] {
        try #require(crypt.encrypt(try codec.encode(message)))
    }

    func decrypt(_ datagram: [UInt8]) throws -> UDPMessage {
        let plain = try #require(crypt.decrypt(datagram))
        return try #require(codec.decode(plain))
    }
}

@Suite("Voice channel")
struct VoiceChannelTests {
    private let audio = AudioPacket(senderSession: 7, frameNumber: 4, payload: [0xF8, 0xFF, 0xFE])

    @Test func pathFollowsKeyAndPingReplies() async throws {
        let udp = InMemoryDatagramTransport()
        let channel = VoiceChannel(datagram: udp, udpTimeout: .seconds(10))
        #expect(await channel.path() == .none)

        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        #expect(await channel.path() == .tunnel)

        await channel.startUDP()
        var outgoing = udp.outgoing.makeAsyncIterator()
        let pingDatagram = try #require(await outgoing.next())
        guard case .ping(let ping) = try server.decrypt(pingDatagram) else {
            Issue.record("no ping")
            return
        }
        // The server sends the ping back.
        let now = ContinuousClock.now
        await channel.receiveDatagram(try server.encrypt(.ping(ping)), now: now)
        #expect(await channel.path(now: now) == .udp)
        #expect(await channel.status().udpPingMilliseconds != nil)
        // Without further responses the path falls back to the tunnel.
        #expect(await channel.path(now: now + .seconds(11)) == .tunnel)
    }

    @Test func receivesAudioOverUDPAndTunnel() async throws {
        let udp = InMemoryDatagramTransport()
        let channel = VoiceChannel(datagram: udp)
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        await channel.startUDP()

        await channel.receiveDatagram(try server.encrypt(.audio(audio)))
        var tunnelled = audio
        tunnelled.frameNumber = 6
        await channel.handleTunnel(try server.codec.encode(tunnelled))

        var iterator = channel.audio.makeAsyncIterator()
        #expect(await iterator.next() == audio)
        #expect(await iterator.next() == tunnelled)
        let status = await channel.status()
        #expect(status.udpPacketsReceived == 1)
        #expect(status.tunnelPacketsReceived == 1)
        #expect(status.local.good == 1)
    }

    @Test func legacyFormatAfterOldServerVersion() async throws {
        let channel = VoiceChannel(datagram: nil)
        await channel.setFormat(UDPPacketFormat(client: .client, server: MumbleVersion(1, 4, 0)))
        let server = FakeVoiceServer(format: .legacy)
        await channel.handleCryptSetup(server.setup)
        await channel.handleTunnel(try server.codec.encode(audio))
        var iterator = channel.audio.makeAsyncIterator()
        #expect(await iterator.next() == audio)
    }

    @Test func legacyAudioOf24BytesOverUDPIsAudio() async throws {
        let udp = InMemoryDatagramTransport()
        let channel = VoiceChannel(datagram: udp)
        await channel.setFormat(UDPPacketFormat(client: .client, server: MumbleVersion(1, 4, 0)))
        let server = FakeVoiceServer(format: .legacy)
        await channel.handleCryptSetup(server.setup)
        await channel.startUDP()

        let packet = AudioPacket(senderSession: 7, frameNumber: 4, payload: Array(repeating: 0x5A, count: 20))
        #expect(try server.codec.encode(packet).count == 24)
        let now = ContinuousClock.now
        await channel.receiveDatagram(try server.encrypt(.audio(packet)), now: now)
        var iterator = channel.audio.makeAsyncIterator()
        #expect(await iterator.next() == packet)
        #expect(await channel.status().udpPacketsReceived == 1)
        // Audio is not a ping response: UDP does not count as reachable yet.
        #expect(await channel.path(now: now) == .tunnel)
    }

    @Test func requestsResyncAfterRepeatedFailures() async throws {
        let udp = InMemoryDatagramTransport()
        let channel = VoiceChannel(datagram: udp)
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        await channel.startUDP()

        let start = ContinuousClock.now
        await channel.receiveDatagram(try server.encrypt(.audio(audio)), now: start)
        // Broken packets shortly after: no resync yet.
        await channel.receiveDatagram([1, 2, 3, 4, 5, 6], now: start + .seconds(1))
        // After more than 5 s without a valid packet: request a resync.
        await channel.receiveDatagram([1, 2, 3, 4, 5, 6], now: start + .seconds(7))
        await channel.close()

        var requests: [ControlMessage] = []
        for await request in channel.controlRequests { requests.append(request) }
        #expect(requests.count == 1)
        guard case .cryptSetup(let setup)? = requests.first else {
            Issue.record("no CryptSetup")
            return
        }
        #expect(!setup.hasKey && !setup.hasClientNonce && !setup.hasServerNonce)
    }

    @Test func serverResyncAndNonceRequest() async throws {
        let channel = VoiceChannel(datagram: nil)
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)

        // The server sends a new server nonce: counts as resync.
        var resync = MumbleProto_CryptSetup()
        resync.serverNonce = Data(server.crypt.encryptIV)
        await channel.handleCryptSetup(resync)
        #expect(await channel.status().local.resync == 1)

        // The server asks for our nonce.
        await channel.handleCryptSetup(MumbleProto_CryptSetup())
        await channel.close()
        var requests: [ControlMessage] = []
        for await request in channel.controlRequests { requests.append(request) }
        guard case .cryptSetup(let reply)? = requests.first else {
            Issue.record("no response")
            return
        }
        #expect([UInt8](reply.clientNonce) == server.crypt.decryptIV)
    }

    @Test func sendUsesTunnelUntilUDPWorks() async throws {
        let udp = InMemoryDatagramTransport()
        let channel = VoiceChannel(datagram: udp)
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        await channel.startUDP()

        var outgoing = udp.outgoing.makeAsyncIterator()
        let ping = try #require(await outgoing.next())
        var requests = channel.controlRequests.makeAsyncIterator()

        var packet = audio
        packet.senderSession = 0
        await channel.send(packet)
        guard case .udpTunnel(let bytes)? = await requests.next() else {
            Issue.record("not tunneled")
            return
        }
        #expect(UDPPacketCodec(format: .protobuf, role: .server).decode(bytes) == .audio(packet))

        // After the ping response, audio goes encrypted via UDP.
        await channel.receiveDatagram(try server.encrypt(try server.decrypt(ping)))
        await channel.send(packet)
        let datagram = try #require(await outgoing.next())
        #expect(try server.decrypt(datagram) == .audio(packet))
    }

    @Test func controlPingCarriesStatistics() async throws {
        let channel = VoiceChannel(datagram: InMemoryDatagramTransport())
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        await channel.receiveDatagram(try server.encrypt(.audio(audio)))
        var serverPing = MumbleProto_Ping()
        serverPing.good = 12
        serverPing.lost = 2
        await channel.handleServerPing(serverPing)

        let ping = await channel.makeControlPing()
        #expect(ping.good == 1)
        #expect(ping.udpPackets == 1)
        let status = await channel.status()
        #expect(status.remote == PacketStats(good: 12, late: 0, lost: 2, resync: 0))
    }
}

@Suite("Voice channel UDP retry")
struct VoiceChannelUDPRetryTests {
    @Test func failedUDPIsRetriedWithAFreshTransport() async throws {
        let working = InMemoryDatagramTransport()
        let channel = VoiceChannel(datagram: StuckDatagramTransport(failing: true), udpRetryInterval: .seconds(10),
                                   makeDatagram: { working })
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        let start = ContinuousClock.now
        await channel.startUDP(now: start)
        #expect(await !working.isConnected)

        // Before the interval nothing happens, afterwards the fresh
        // transport is connected and pinged.
        await channel.sendUDPPing(now: start + .seconds(5))
        #expect(await !working.isConnected)
        await channel.startUDP(now: start + .seconds(11))
        #expect(await working.isConnected)
        var outgoing = working.outgoing.makeAsyncIterator()
        let datagram = try #require(await outgoing.next())
        guard case .ping = try server.decrypt(datagram) else {
            Issue.record("no ping")
            return
        }
    }

    @Test func pingStartsTheRetryAfterTheInterval() async throws {
        let working = InMemoryDatagramTransport()
        let channel = VoiceChannel(datagram: StuckDatagramTransport(failing: true), udpRetryInterval: .zero,
                                   makeDatagram: { working })
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        await channel.startUDP()
        await channel.sendUDPPing()
        var outgoing = working.outgoing.makeAsyncIterator()
        let datagram = try #require(await outgoing.next())
        guard case .ping = try server.decrypt(datagram) else {
            Issue.record("no ping")
            return
        }
        await channel.close()
    }

    @Test func withoutFactoryUDPStaysOff() async {
        let channel = VoiceChannel(datagram: StuckDatagramTransport(failing: true))
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        await channel.startUDP()
        await channel.startUDP()
        #expect(await channel.path() == .tunnel)
    }

    @Test func closeEndsAWaitingAttempt() async {
        let stuck = StuckDatagramTransport()
        let channel = VoiceChannel(datagram: stuck)
        let server = FakeVoiceServer()
        await channel.handleCryptSetup(server.setup)
        let attempt = Task { await channel.startUDP() }
        try? await Task.sleep(for: .milliseconds(50))
        await channel.close()
        await attempt.value
        #expect(await stuck.isClosed)
    }
}
