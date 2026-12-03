// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol
import Testing
@testable import MumbleModel

@Suite("Aufgezeichnete Anmeldung (mumble-server 1.5.517)")
struct RecordedLoginTests {
    @Test func decodesAllFrames() throws {
        let messages = try decodeMessages(Recordings.login1_5_517)
        #expect(messages.map(\.type) == [
            .version, .cryptSetup, .codecVersion,
            .channelState, .channelState, .channelState, .permissionQuery,
            .userState, .userState, .serverSync, .serverConfig, .permissionQuery,
            .userState,
        ])
    }

    @Test func buildsChannelTreeAndUsers() throws {
        var state = ServerState()
        let events = state.apply(try decodeMessages(Recordings.login1_5_517))

        #expect(state.serverVersion == MumbleVersion(1, 5, 517))
        #expect(state.isSynchronized)
        #expect(state.configuration.welcomeText == "Testserver")
        #expect(state.configuration.opus == true)
        #expect(state.configuration.allowHTML == true)

        let tree = try #require(state.tree())
        #expect(tree.channel.name == "Root")
        #expect(tree.children.map(\.channel.name) == ["Relais"])
        let relais = try #require(tree.children.first)
        #expect(relais.children.map(\.channel.name) == ["Ortsverband"])
        #expect(tree.totalUserCount == 2)

        let own = try #require(state.ownUser)
        #expect(own.name == "DL4STE")
        #expect(own.isRegistered == false)
        #expect(own.channelID == relais.channel.id, "letzte Nachricht verschiebt DL4STE")
        #expect(tree.users.map(\.name) == ["SuperUser"])
        #expect(state.path(to: own.channelID).map(\.name) == ["Root", "Relais"])

        #expect(events.contains(.synchronized(ownSession: own.session)))
        #expect(events.contains(.userMoved(own.session, from: 0, to: relais.channel.id, actor: own.session)))
        #expect(events.filter { if case .channelAdded = $0 { true } else { false } }.count == 3)
    }

    @Test(arguments: [1, 3, 6, 7, 50])
    func chunkingDoesNotMatter(chunkSize: Int) throws {
        var whole = ServerState()
        whole.apply(try decodeMessages(Recordings.login1_5_517))
        var chunked = ServerState()
        chunked.apply(try decodeMessages(Recordings.login1_5_517, chunkSize: chunkSize))
        #expect(whole == chunked)
    }

    @Test func sessionActorPublishesSnapshot() async throws {
        let session = ServerSession()
        let snapshots = await session.snapshots()
        var iterator = snapshots.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial?.isSynchronized == false)

        await session.handle(try decodeMessages(Recordings.login1_5_517))
        let after = await iterator.next()
        #expect(after?.isSynchronized == true)
        #expect(after?.users.count == 2)
    }
}
