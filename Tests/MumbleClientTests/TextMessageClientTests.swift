// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleModel
import MumbleProto
import MumbleProtocol
import MumbleTransport
import Testing
@testable import MumbleClient

@Suite("Client: Textnachrichten, Beschreibungen, Registrieren")
struct TextMessageClientTests {
    private func connectedClient(messageLength: UInt32? = nil) async throws -> (MumbleClient, InMemoryTransport) {
        let transport = InMemoryTransport()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE"))
        try await client.connect()
        var root = MumbleProto_ChannelState()
        root.channelID = 0
        root.name = "Root"
        var other = MumbleProto_UserState()
        other.session = 2
        other.name = "DB0XYZ"
        var own = MumbleProto_UserState()
        own.session = 1
        own.name = "DL4STE"
        var sync = MumbleProto_ServerSync()
        sync.session = 1
        var messages: [ControlMessage] = [.channelState(root), .userState(other), .userState(own), .serverSync(sync)]
        if let messageLength {
            var config = MumbleProto_ServerConfig()
            config.messageLength = messageLength
            messages.append(.serverConfig(config))
        }
        for message in messages { await transport.deliver(try message.encoded()) }
        try await client.waitUntilSynchronized()
        if messageLength != nil {
            while await client.session.state.configuration.messageLength == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        return (client, transport)
    }

    /// Liest gesendete Nachrichten, bis `count` passende da sind.
    private func sent<T: Sendable>(_ transport: InMemoryTransport, count: Int = 1,
                                   _ extract: @Sendable (ControlMessage) -> T?) async throws -> [T] {
        var decoder = ControlFrameDecoder()
        var result: [T] = []
        for await chunk in transport.outgoing {
            for frame in try decoder.feed(chunk) {
                if let value = extract(try ControlMessage(frame: frame)) { result.append(value) }
            }
            if result.count >= count { break }
        }
        return result
    }

    @Test func sendsEscapedChannelAndPrivateMessages() async throws {
        let (client, transport) = try await connectedClient()
        let chat = try await client.sendTextMessage("73 & <gute> Nacht\nbis morgen", to: .channel(0))
        #expect(chat.isOwn)
        #expect(chat.kind == .channel(0))
        #expect(chat.text == "73 & <gute> Nacht\nbis morgen")
        try await client.sendTextMessage("psst", to: .users([2]))
        try await client.sendTextMessage("alle", to: .tree(0))

        let messages = try await sent(transport, count: 3) { message -> MumbleProto_TextMessage? in
            if case .textMessage(let m) = message { return m }
            return nil
        }
        #expect(messages[0].message == "73 &amp; &lt;gute&gt; Nacht<br />bis morgen")
        #expect(messages[0].channelID == [0])
        #expect(messages[1].session == [2])
        #expect(messages[1].channelID.isEmpty)
        #expect(messages[2].treeID == [0])
        await client.disconnect()
    }

    @Test func rejectsEmptyAndOverlongMessages() async throws {
        let (client, _) = try await connectedClient(messageLength: 10)
        await #expect(throws: ClientError.emptyMessage) { try await client.sendTextMessage("  \n", to: .channel(0)) }
        await #expect(throws: ClientError.messageTooLong(limit: 10)) {
            try await client.sendTextMessage("viel zu lange Nachricht", to: .channel(0))
        }
        try await client.sendTextMessage("kurz", to: .channel(0))
        await client.disconnect()
    }

    @Test func notConnectedCannotSend() async {
        let client = MumbleClient(controlTransport: InMemoryTransport(), datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE"))
        await #expect(throws: ClientError.notSynchronized) { try await client.sendTextMessage("x", to: .channel(0)) }
    }

    @Test func blobRequestsAndRegistration() async throws {
        let (client, transport) = try await connectedClient()
        try await client.requestChannelDescription(4)
        try await client.requestUserComment(2)
        try await client.registerSelf()
        let blobs = try await sent(transport, count: 3) { message -> String? in
            switch message {
            case .requestBlob(let m): "blob c\(m.channelDescription) s\(m.sessionComment)"
            case .userState(let m): "user \(m.session) id \(m.hasUserID ? Int(m.userID) : -1)"
            default: nil
            }
        }
        #expect(blobs == ["blob c[4] s[]", "blob c[] s[2]", "user 1 id 0"])
        await client.disconnect()
    }

    @Test func receivedMessageAppearsAsEvent() async throws {
        let (client, transport) = try await connectedClient()
        let events = await client.session.events()
        var m = MumbleProto_TextMessage()
        m.actor = 2
        m.session = [1]
        m.message = "Hallo <b>du</b>"
        await transport.deliver(try ControlMessage.textMessage(m).encoded())
        for await event in events {
            if case .textMessage(let received) = event {
                let chat = ChatMessage(received: received, state: await client.session.state)
                #expect(chat.text == "Hallo du")
                #expect(chat.kind == .privateMessage(peer: 2))
                #expect(chat.senderName == "DB0XYZ")
                break
            }
        }
        await client.disconnect()
    }
}
