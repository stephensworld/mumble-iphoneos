// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import MumbleKit
import Testing

/// Client für Tests: Control-Verbindung plus Zustand.
private final class TestClient: Sendable {
    let transport: OpenSSLProcessTransport
    let connection: ControlConnection
    let session = ServerSession()
    /// Ereignisse ab Verbindungsbeginn. Der Strom endet, sobald die
    /// Verbindung endet, damit kein Test auf ein ausbleibendes Ereignis wartet.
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

    /// Wartet, bis `condition` auf dem Zustand erfüllt ist.
    func waitUntil(timeout: Duration = .seconds(5), _ condition: @Sendable (ServerState) -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition(await session.state) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Zeitüberschreitung beim Warten auf den Serverzustand")
        throw CancellationError()
    }

    func close() async {
        await connection.close()
        pump.cancel()
    }
}

@Suite("Lokaler mumble-server", .serialized, .enabled(if: LocalMumbleServer.isAvailable),
       .timeLimit(LocalMumbleServer.testTimeLimit))
struct LocalServerTests {
    @Test func loginChannelTreeAndChannelSwitch() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        // Superuser legt zwei Kanäle an.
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

        // Zweiter Client sieht beim Anmelden den vollständigen Baum.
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

        // Kanalwechsel: beide Clients sehen die Änderung innerhalb einer Sekunde.
        let own = try #require(state.ownSession)
        var move = MumbleProto_UserState()
        move.session = own
        move.channelID = relaisID
        try await client.connection.send(.userState(move))
        try await client.waitUntil(timeout: .seconds(1)) { $0.users[own]?.channelID == relaisID }
        try await admin.waitUntil(timeout: .seconds(1)) { $0.users[own]?.channelID == relaisID }

        // Abmelden des Clients erscheint beim Superuser.
        await client.close()
        try await admin.waitUntil(timeout: .seconds(2)) { $0.users[own] == nil }

        // Optional: Mitschnitt der Anmeldung als Testdaten sichern.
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
        // Eigenes Zeitlimit: endet die Verbindung ohne `Reject`, endet auch
        // der Ereignisstrom; bleibt beides aus, bricht die Uhr ab.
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
