// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import MumbleKit
import Testing

/// Client for tests: control connection plus state.
private final class TestClient: Sendable {
    let transport: OpenSSLProcessTransport
    let connection: ControlConnection
    let session = ServerSession()
    /// Events from the start of the connection. The stream ends as soon as the
    /// connection ends, so that no test waits for an event that never comes.
    let events: AsyncStream<ServerEvent>
    private let pump: Task<Void, Never>

    init(port: UInt16, username: String, password: String? = nil) async throws {
        transport = OpenSSLProcessTransport(host: "127.0.0.1", port: port)
        connection = ControlConnection(transport: transport)
        try await connection.start()
        let messages = connection.messages
        let session = self.session
        let (events, eventsContinuation) = AsyncStream.makeStream(of: ServerEvent.self)
        self.events = events
        pump = Task {
            do {
                for try await message in messages {
                    for event in await session.handle(message) { eventsContinuation.yield(event) }
                }
            } catch {}
            eventsContinuation.finish()
        }
        try await connection.authenticate(
            username: username,
            password: password,
            version: .client(release: "MumbleKit-Swift Tests", os: "Linux", osVersion: "")
        )
    }

    /// Waits until `condition` is satisfied on the state.
    func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable (ServerState) -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(await session.state) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("timed out waiting for the server state")
        throw CancellationError()
    }

    func close() async {
        await connection.close()
        pump.cancel()
    }
}

@Suite("Local mumble-server", .serialized, .enabled(if: LocalMumbleServer.isAvailable),
       .timeLimit(LocalMumbleServer.testTimeLimit))
struct LocalServerTests {
    @Test func loginChannelTreeAndChannelSwitch() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        // The superuser creates two channels.
        let admin = try await TestClient(port: server.port, username: "SuperUser", password: server.superUserPassword)
        try await admin.waitUntil { $0.isSynchronized }
        let adminState = await admin.session.state
        #expect(adminState.serverVersion.map { $0 >= .v1_5_0 } == true)
        #expect(adminState.configuration.welcomeText == "Testserver")

        var relais = MumbleProto_ChannelState()
        relais.parent = Channel.rootID
        relais.name = "Relais"
        try await admin.connection.send(.channelState(relais))
        try await admin.waitUntil { state in state.channels.values.contains { $0.name == "Relais" } }
        let relaisID = try #require(await admin.session.state.channels.values.first { $0.name == "Relais" }?.id)

        var ov = MumbleProto_ChannelState()
        ov.parent = relaisID
        ov.name = "Ortsverband"
        try await admin.connection.send(.channelState(ov))
        try await admin.waitUntil { state in state.channels.values.contains { $0.name == "Ortsverband" } }

        // A second client sees the complete tree when logging in.
        let client = try await TestClient(port: server.port, username: "DL4STE")
        try await client.waitUntil { $0.isSynchronized }
        let state = await client.session.state
        let tree = try #require(state.tree())
        #expect(tree.channel.isRoot)
        #expect(tree.children.map(\.channel.name) == ["Relais"])
        #expect(tree.children.first?.children.map(\.channel.name) == ["Ortsverband"])
        #expect(Set(tree.users.map(\.name)) == ["SuperUser", "DL4STE"])
        #expect(state.ownUser?.name == "DL4STE")
        #expect(state.configuration.opus == true)

        // Channel change: both clients see the change within one second.
        let own = try #require(state.ownSession)
        var move = MumbleProto_UserState()
        move.session = own
        move.channelID = relaisID
        try await client.connection.send(.userState(move))
        try await client.waitUntil(timeout: .seconds(1)) { $0.users[own]?.channelID == relaisID }
        try await admin.waitUntil(timeout: .seconds(1)) { $0.users[own]?.channelID == relaisID }

        // The client logging off shows up at the superuser.
        await client.close()
        try await admin.waitUntil(timeout: .seconds(2)) { $0.users[own] == nil }

        // Optional: save a recording of the login as test data.
        if let path = ProcessInfo.processInfo.environment["MUMBLE_RECORD_LOGIN"] {
            try Data(client.transport.receivedBytes).write(to: URL(fileURLWithPath: path))
        }
        await admin.close()
    }

    @Test func wrongSuperUserPasswordIsRejected() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let client = try await TestClient(port: server.port, username: "SuperUser", password: "falsch")
        // Own time limit: if the connection ends without `Reject`, the event
        // stream ends too; if both fail to happen, the clock aborts.
        let rejection = await withTaskGroup(of: MumbleProto_Reject.RejectType?.self) { group in
            group.addTask {
                for await event in client.events {
                    if case .rejected(let type, _) = event { return type }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
        #expect(rejection == .wrongUserPw)
        await client.close()
    }
}
#endif
