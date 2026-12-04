// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleModel
import MumbleProto
import MumbleProtocol
import MumbleTransport
import Testing
@testable import MumbleClient

@Suite("Disconnect cause and ping timeout")
struct DisconnectCauseTests {
    private func synchronize(_ transport: InMemoryTransport) async throws {
        var own = MumbleProto_UserState()
        own.session = 1
        own.name = "DL4STE"
        var root = MumbleProto_ChannelState()
        root.channelID = 0
        root.name = "Root"
        var sync = MumbleProto_ServerSync()
        sync.session = 1
        for message: ControlMessage in [.channelState(root), .userState(own), .serverSync(sync)] {
            await transport.deliver(try message.encoded())
        }
    }

    @Test func silentServerEndsConnectionWithPingTimeout() async throws {
        let transport = InMemoryTransport()
        let configuration = ClientConfiguration(username: "DL4STE", pingInterval: .milliseconds(50),
                                                pingTimeout: .milliseconds(300))
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil, configuration: configuration)
        try await client.connect()
        try await synchronize(transport)
        try await client.waitUntilSynchronized()

        let deadline = ContinuousClock.now + .seconds(5)
        while await client.disconnectCause == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await client.disconnectCause == .pingTimeout)
        guard case .disconnected(let reason) = await client.connectionState else {
            Issue.record("not disconnected"); return
        }
        #expect(matchesLocalized(reason, en: "Timeout: no response from the server",
                             de: "Zeitüberschreitung: keine Antwort vom Server"))
        #expect(await transport.isClosed)
        await client.disconnect()
        // Disconnecting ourselves afterwards no longer changes the reason.
        #expect(await client.disconnectCause == .pingTimeout)
    }

    @Test func answeringServerKeepsConnection() async throws {
        let transport = InMemoryTransport()
        let configuration = ClientConfiguration(username: "DL4STE", pingInterval: .milliseconds(50),
                                                pingTimeout: .milliseconds(300))
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil, configuration: configuration)
        try await client.connect()
        try await synchronize(transport)
        try await client.waitUntilSynchronized()
        // The server responds regularly (here: pings without content).
        for _ in 0..<12 {
            await transport.deliver(try ControlMessage.ping(MumbleProto_Ping()).encoded())
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await client.connectionState == .connected)
        #expect(await client.disconnectCause == nil)
        await client.disconnect()
        #expect(await client.disconnectCause == .requested)
    }

    @Test func rejectionAndRemovalAreRecorded() async throws {
        let transport = InMemoryTransport()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE", pingTimeout: nil))
        try await client.connect()
        var reject = MumbleProto_Reject()
        reject.type = .wrongUserPw
        reject.reason = "Wrong password"
        await transport.deliver(try ControlMessage.reject(reject).encoded())
        await #expect(throws: ClientError.disconnected("Wrong password")) {
            try await client.waitUntilSynchronized()
        }
        #expect(await client.disconnectCause == .rejected(.wrongUserPw, reason: "Wrong password"))
        #expect(await client.disconnectCause?.allowsReconnect == false)
        await client.disconnect()

        let second = InMemoryTransport()
        let kicked = MumbleClient(controlTransport: second, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE", pingTimeout: nil))
        try await kicked.connect()
        try await synchronize(second)
        try await kicked.waitUntilSynchronized()
        var remove = MumbleProto_UserRemove()
        remove.session = 1
        remove.reason = "Quiet"
        await second.deliver(try ControlMessage.userRemove(remove).encoded())
        let deadline = ContinuousClock.now + .seconds(2)
        while await kicked.disconnectCause == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await kicked.disconnectCause == .removed(reason: "Quiet", banned: false))
        await kicked.disconnect()
    }

    @Test func closedConnectionIsLost() async throws {
        let transport = InMemoryTransport()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE", pingTimeout: nil))
        try await client.connect()
        try await synchronize(transport)
        try await client.waitUntilSynchronized()
        await transport.finish(throwing: TransportError.connectionFailed("Netz weg"))
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.disconnectCause == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cause = try #require(await client.disconnectCause)
        guard case .connectionLost = cause else { Issue.record("\(cause)"); return }
        #expect(cause.allowsReconnect)
        await client.disconnect()
    }

    @Test func failedConnectIsRecorded() async throws {
        let client = MumbleClient(controlTransport: InMemoryTransport(failConnectWith: TransportError.connectionFailed("gone")),
                                  datagramTransport: nil, configuration: ClientConfiguration(username: "DL4STE"))
        await #expect(throws: TransportError.connectionFailed("gone")) { try await client.connect() }
        #expect(await client.disconnectCause == .connectFailed(String(describing: TransportError.connectionFailed("gone"))))
        #expect(DisconnectCause(connectError: TransportError.serverCertificateRejected(fingerprint: "AB"))
                == .certificateRejected)
    }

    @Test(arguments: [
        (DisconnectCause.requested, false),
        (.connectFailed("x"), true),
        (.connectionLost(nil), true),
        (.pingTimeout, true),
        (.certificateRejected, false),
        (.removed(reason: nil, banned: false), false),
        (.removed(reason: nil, banned: true), false),
        (.rejected(.usernameInUse, reason: nil), true),
        (.rejected(.serverFull, reason: nil), true),
        (.rejected(.noNewConnections, reason: nil), true),
        (.rejected(.authenticatorFail, reason: nil), true),
        (.rejected(nil, reason: "?"), true),
        (.rejected(.wrongUserPw, reason: nil), false),
        (.rejected(.wrongServerPw, reason: nil), false),
        (.rejected(.wrongVersion, reason: nil), false),
        (.rejected(.invalidUsername, reason: nil), false),
        (.rejected(.noCertificate, reason: nil), false),
    ])
    func reconnectAllowed(cause: DisconnectCause, expected: Bool) {
        #expect(cause.allowsReconnect == expected)
    }
}
