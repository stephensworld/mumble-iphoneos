// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleModel
import MumbleProto
import MumbleProtocol
import Testing
@testable import MumbleTransport

@Suite("Control-Verbindung über Test-Transport")
struct ControlConnectionTests {
    @Test func authenticateSendsVersionThenAuthenticate() async throws {
        let transport = InMemoryTransport()
        let connection = ControlConnection(transport: transport)
        try await connection.start()
        try await connection.authenticate(
            username: "DL4STE", password: "pw", tokens: ["ov"],
            version: .client(release: "Test", os: "iOS", osVersion: "18.0")
        )

        var decoder = ControlFrameDecoder()
        let frames = try decoder.feed(await transport.sentBytes)
        #expect(frames.map(\.type) == [.version, .authenticate])
        guard case .version(let v) = try ControlMessage(frame: frames[0]),
              case .authenticate(let a) = try ControlMessage(frame: frames[1]) else {
            Issue.record("falsche Nachrichten"); return
        }
        #expect(MumbleVersion(message: v) == .client)
        #expect(a.username == "DL4STE")
        #expect(a.password == "pw")
        #expect(a.tokens == ["ov"])
        #expect(a.opus)
        await connection.close()
    }

    @Test func incomingBytesBecomeMessages() async throws {
        let transport = InMemoryTransport()
        let connection = ControlConnection(transport: transport)
        try await connection.start()

        var sync = MumbleProto_ServerSync()
        sync.session = 3
        let wire = try ControlMessage.serverSync(sync).encoded() + ControlMessage.udpTunnel([1, 2]).encoded()
        // In ungünstigen Stücken liefern.
        await transport.deliver(Array(wire.prefix(4)))
        await transport.deliver(Array(wire.dropFirst(4).prefix(9)))
        await transport.deliver(Array(wire.dropFirst(13)))
        await transport.finish()

        var received: [ControlMessage] = []
        for try await message in connection.messages { received.append(message) }
        #expect(received.map(\.type) == [.serverSync, .udpTunnel])
    }

    @Test func framingErrorEndsStream() async throws {
        let transport = InMemoryTransport()
        let connection = ControlConnection(transport: transport)
        try await connection.start()
        await transport.deliver([0x00, 0x01, 0x7F, 0xFF, 0xFF, 0xFF])

        await #expect(throws: ControlFramingError.self) {
            for try await _ in connection.messages {}
        }
    }

    @Test func transportErrorIsPropagated() async throws {
        struct Broken: Error {}
        let transport = InMemoryTransport()
        let connection = ControlConnection(transport: transport)
        try await connection.start()
        await transport.finish(throwing: Broken())
        await #expect(throws: Broken.self) {
            for try await _ in connection.messages {}
        }
    }

    @Test func connectFailureAndSendWithoutConnect() async throws {
        let failing = ControlConnection(transport: InMemoryTransport(failConnectWith: TransportError.connectionFailed("x")))
        await #expect(throws: TransportError.connectionFailed("x")) { try await failing.start() }

        let idle = InMemoryTransport()
        await #expect(throws: TransportError.notConnected) { try await idle.send([1]) }
    }

    @Test func pingIsSentPeriodically() async throws {
        let transport = InMemoryTransport()
        let connection = ControlConnection(transport: transport)
        try await connection.start()
        await connection.startPinging(every: .milliseconds(10))

        var pings = 0
        var decoder = ControlFrameDecoder()
        for await chunk in transport.outgoing {
            pings += try decoder.feed(chunk).filter { $0.type == .ping }.count
            if pings >= 2 { break }
        }
        await connection.close()
        #expect(pings >= 2)
        #expect(await transport.isClosed)
    }

    @Test func endToEndIntoServerSession() async throws {
        let transport = InMemoryTransport()
        let connection = ControlConnection(transport: transport)
        let session = ServerSession()
        try await connection.start()

        var root = MumbleProto_ChannelState()
        root.channelID = 0
        root.name = "Root"
        var me = MumbleProto_UserState()
        me.session = 1
        me.name = "DL4STE"
        var sync = MumbleProto_ServerSync()
        sync.session = 1
        for message: ControlMessage in [.channelState(root), .userState(me), .serverSync(sync)] {
            await transport.deliver(try message.encoded())
        }
        await transport.finish()

        for try await message in connection.messages { await session.handle(message) }
        let state = await session.state
        #expect(state.isSynchronized)
        #expect(state.tree()?.users.map(\.name) == ["DL4STE"])
    }
}
