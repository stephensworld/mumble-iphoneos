// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto
import MumbleProtocol
import Testing
@testable import MumbleModel

@Suite("Zustandsmodell")
struct ServerStateTests {
    private func loggedIn() -> ServerState {
        var state = ServerState()
        state.apply(basicLogin)
        return state
    }

    // MARK: Kanäle

    @Test func childrenAreOrderedByPositionThenName() {
        let state = loggedIn()
        #expect(state.children(of: 0).map(\.name) == ["Ortsverband", "Relais"])
        #expect(state.children(of: 1).map(\.name) == ["Technik"])
        #expect(state.rootChannel?.parentID == nil)
    }

    @Test func channelWithoutParentIsIgnoredUnlessRoot() {
        var state = ServerState()
        #expect(state.apply(channel(9, name: "Waise")).isEmpty)
        #expect(state.channels[9] == nil)
        #expect(state.apply(channel(0, name: "Root")) == [.channelAdded(0)])
    }

    @Test func partialUpdateKeepsOtherFields() {
        var state = loggedIn()
        let events = state.apply(channel(1) { $0.maxUsers = 4 })
        #expect(events == [.channelChanged(1)])
        #expect(state.channels[1]?.name == "Relais")
        #expect(state.channels[1]?.position == 10)
        #expect(state.channels[1]?.maxUsers == 4)
        #expect(state.apply(channel(1, name: "Relais")).isEmpty, "keine Änderung, kein Ereignis")
    }

    @Test func channelMoveAndCyclePrevention() {
        var state = loggedIn()
        #expect(state.apply(channel(3, parent: 2)) == [.channelMoved(3, from: 1, to: 2)])
        #expect(state.children(of: 2).map(\.id) == [3])
        // Relais (1) unter Technik (3) wäre in Ordnung, Ortsverband (2) unter
        // seinen eigenen Unterkanal 3 nicht.
        #expect(state.apply(channel(2, parent: 3)).isEmpty)
        #expect(state.channels[2]?.parentID == 0)
        #expect(state.apply(channel(0, parent: 1)).isEmpty, "Wurzel bleibt Wurzel")
    }

    @Test func linksAreSymmetric() {
        var state = loggedIn()
        state.apply(channel(1) { $0.links = [2, 3] })
        #expect(state.channels[1]?.links == [2, 3])
        #expect(state.channels[2]?.links == [1])
        #expect(state.channels[3]?.links == [1])

        state.apply(channel(2) { $0.linksRemove = [1]; $0.linksAdd = [3] })
        #expect(state.channels[1]?.links == [3])
        #expect(state.channels[2]?.links == [3])
        #expect(state.channels[3]?.links == [1, 2])

        // Vollständige Liste ersetzt die bisherigen Verknüpfungen.
        let events = state.apply(channel(3) { $0.links = [2] })
        #expect(events == [.channelLinksChanged(3)])
        #expect(state.channels[3]?.links == [2])
        #expect(state.channels[1]?.links == [])
    }

    @Test func descriptionHashInvalidatesCachedDescription() {
        var state = loggedIn()
        state.apply(channel(1) { $0.description_p = "Kurz" })
        #expect(state.channels[1]?.description == "Kurz")
        state.apply(channel(1) { $0.descriptionHash = Data([1, 2, 3]) })
        #expect(state.channels[1]?.description == nil)
        #expect(state.channels[1]?.descriptionHash == Data([1, 2, 3]))
        // Nachgeladene Beschreibung mit gleichem Hash.
        state.apply(channel(1) { $0.description_p = "Lang"; $0.descriptionHash = Data([1, 2, 3]) })
        #expect(state.channels[1]?.description == "Lang")
    }

    @Test func removingChannelRemovesSubtreeAndRelocatesUsers() {
        var state = loggedIn()
        state.apply(user(8, name: "DO1ABC", channel: 3))
        state.apply(channel(2) { $0.links = [3] })
        let events = state.apply(channelRemove(1))
        #expect(state.channels[1] == nil)
        #expect(state.channels[3] == nil)
        #expect(state.channels[2]?.links == [])
        #expect(state.users[7]?.channelID == 0)
        #expect(state.users[8]?.channelID == 0)
        #expect(events.contains(.channelRemoved(3)))
        #expect(events.last == .channelRemoved(1))
        #expect(state.apply(channelRemove(0)).isEmpty, "Wurzel wird nie entfernt")
    }

    // MARK: Benutzer

    @Test func loginSequence() {
        var state = ServerState()
        let events = state.apply(basicLogin)
        #expect(state.isSynchronized)
        #expect(state.ownUser?.name == "DL4STE")
        #expect(state.configuration.welcomeText == "Willkommen")
        #expect(events.last == .synchronized(ownSession: 5))
        #expect(state.users(in: 1).map(\.name) == ["DB0XYZ"])
    }

    @Test func unknownSessionWithoutNameIsIgnored() {
        var state = loggedIn()
        #expect(state.apply(user(99, channel: 1)).isEmpty)
        #expect(state.users[99] == nil)
    }

    @Test func userFlagsAndMoves() {
        var state = loggedIn()
        #expect(state.apply(user(5) { $0.selfMute = true; $0.actor = 5 }) == [.userChanged(5)])
        #expect(state.users[5]?.isSelfMuted == true)
        #expect(state.users[5]?.name == "DL4STE")

        #expect(state.apply(user(5, channel: 2) { $0.actor = 1 }) == [.userMoved(5, from: 0, to: 2, actor: 1)])
        #expect(state.ownUser?.channelID == 2)

        let both = state.apply(user(5, channel: 1) { $0.selfDeaf = true })
        #expect(both == [.userMoved(5, from: 2, to: 1, actor: nil), .userChanged(5)])
        #expect(state.apply(user(5) { $0.selfDeaf = true }).isEmpty)
    }

    @Test func registrationCommentAndListening() {
        var state = loggedIn()
        state.apply(user(7) {
            $0.userID = 12
            $0.comment = "73 de DB0XYZ"
            $0.hash = "abcdef"
            $0.listeningChannelAdd = [2, 3]
        })
        var u = state.users[7]
        #expect(u?.isRegistered == true)
        #expect(u?.comment == "73 de DB0XYZ")
        #expect(u?.certificateHash == "abcdef")
        #expect(u?.listeningChannels == [2, 3])

        state.apply(user(7) { $0.commentHash = Data([9]); $0.listeningChannelRemove = [2] })
        u = state.users[7]
        #expect(u?.comment == nil)
        #expect(u?.listeningChannels == [3])
    }

    @Test func userRemoveAndKick() {
        var state = loggedIn()
        #expect(state.apply(userRemove(7)) == [.userLeft(7, actor: nil, reason: nil, banned: false)])
        #expect(state.users[7] == nil)
        #expect(state.apply(userRemove(7)).isEmpty)

        let events = state.apply(userRemove(5, actor: 1, reason: "Test", ban: true))
        #expect(events == [
            .userLeft(5, actor: 1, reason: "Test", banned: true),
            .ownUserRemoved(actor: 1, reason: "Test", banned: true),
        ])
    }

    // MARK: Sonstiges

    @Test func permissionsAndConfig() {
        var state = loggedIn()
        var pq = MumbleProto_PermissionQuery()
        pq.channelID = 1
        pq.permissions = 0x0F
        state.apply(.permissionQuery(pq))
        #expect(state.channels[1]?.permissions == 0x0F)

        var flush = MumbleProto_PermissionQuery()
        flush.flush = true
        #expect(state.apply(.permissionQuery(flush)) == [.permissionsChanged(channel: nil)])
        #expect(state.channels[1]?.permissions == nil)

        var cfg = MumbleProto_ServerConfig()
        cfg.messageLength = 5000
        cfg.allowHtml = false
        state.apply(.serverConfig(cfg))
        #expect(state.configuration.messageLength == 5000)
        #expect(state.configuration.allowHTML == false)
        #expect(state.configuration.welcomeText == "Willkommen")
    }

    @Test func rejectAndTextMessage() {
        var state = ServerState()
        var reject = MumbleProto_Reject()
        reject.type = .wrongServerPw
        reject.reason = "Falsches Passwort"
        #expect(state.apply(.reject(reject)) == [.rejected(.wrongServerPw, reason: "Falsches Passwort")])

        var text = MumbleProto_TextMessage()
        text.actor = 7
        text.channelID = [1]
        text.message = "CQ CQ"
        let events = state.apply(.textMessage(text))
        #expect(events == [.textMessage(ReceivedTextMessage(
            actor: 7, targetSessions: [], targetChannels: [1], targetTrees: [], message: "CQ CQ"))])
    }

    @Test func sessionActorDeliversEvents() async {
        let session = ServerSession()
        let stream = await session.events()
        await session.handle(basicLogin)
        await session.handle(userRemove(7))
        var received: [ServerEvent] = []
        for await event in stream {
            received.append(event)
            if case .userLeft = event { break }
        }
        #expect(received.first == .channelAdded(0))
        #expect(received.contains(.synchronized(ownSession: 5)))
        #expect(await session.state.users.count == 1)

        await session.reset()
        #expect(await session.state == ServerState())
    }
}

@Suite("Sprechstatus")
struct TalkingStateTests {
    @Test func talkingIsTrackedPerUser() {
        var state = ServerState()
        var user = MumbleProto_UserState()
        user.session = 3
        user.name = "DL4STE"
        state.apply(.userState(user))

        #expect(state.setTalking(3, true, context: 2) == [.talkingChanged(3, isTalking: true)])
        #expect(state.users[3]?.isTalking == true)
        #expect(state.users[3]?.talkContext == 2)
        #expect(state.talkingUsers.map(\.session) == [3])
        // Wiederholung ändert nichts.
        #expect(state.setTalking(3, true).isEmpty)
        #expect(state.setTalking(3, false) == [.talkingChanged(3, isTalking: false)])
        #expect(state.users[3]?.talkContext == 0)
        // Unbekannte Sitzung.
        #expect(state.setTalking(99, true).isEmpty)
    }

    @Test func userStateUpdateKeepsTalkingFlag() {
        var state = ServerState()
        var user = MumbleProto_UserState()
        user.session = 4
        user.name = "A"
        state.apply(.userState(user))
        state.setTalking(4, true)
        var mute = MumbleProto_UserState()
        mute.session = 4
        mute.selfMute = true
        #expect(state.apply(.userState(mute)) == [.userChanged(4)])
        #expect(state.users[4]?.isTalking == true)
    }

    @Test func sessionPublishesTalkingEvents() async {
        let session = ServerSession()
        var user = MumbleProto_UserState()
        user.session = 5
        user.name = "B"
        await session.handle(.userState(user))
        let events = await session.events()
        await session.setTalking(5, true)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .talkingChanged(5, isTalking: true))
    }
}
