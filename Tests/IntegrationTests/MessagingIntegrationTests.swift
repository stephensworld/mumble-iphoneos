// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import MumbleKit
import Testing

@Suite("Text messages, ping and certificate against a local mumble-server", .serialized,
       .enabled(if: LocalMumbleServer.isAvailable), .timeLimit(LocalMumbleServer.testTimeLimit))
struct MessagingIntegrationTests {
    private func makeClient(server: LocalMumbleServer, name: String,
                            identity: (certificate: String, key: String)? = nil) -> MumbleClient {
        MumbleClient(
            controlTransport: OpenSSLProcessTransport(host: "127.0.0.1", port: server.port,
                                                      certificatePath: identity?.certificate, keyPath: identity?.key),
            datagramTransport: nil,
            configuration: ClientConfiguration(username: name, release: "MumbleKit-Swift Tests")
        )
    }

    /// Waits for the first text message in the event stream.
    private func nextTextMessage(_ events: AsyncStream<ServerEvent>, timeout: Duration = .seconds(3)) async -> ReceivedTextMessage? {
        let reader = Task { () -> ReceivedTextMessage? in
            for await event in events {
                if case .textMessage(let message) = event { return message }
            }
            return nil
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            reader.cancel()
        }
        let result = await reader.value
        timer.cancel()
        return result
    }

    @Test func channelAndPrivateMessages() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let alice = makeClient(server: server, name: "Alice")
        let bob = makeClient(server: server, name: "Bob")
        try await alice.connect()
        try await alice.waitUntilSynchronized()
        try await bob.connect()
        try await bob.waitUntilSynchronized()
        let aliceSession = try #require(await alice.session.state.ownSession)
        let bobSession = try #require(await bob.session.state.ownSession)
        let bobEvents = await bob.session.events()

        // Channel message to the shared root channel.
        let sent = try await alice.sendTextMessage("73 & <gute> Nacht\nzweite Zeile", to: .channel(Channel.rootID))
        #expect(sent.isOwn)
        let channelMessage = try #require(await nextTextMessage(bobEvents))
        #expect(channelMessage.actor == aliceSession)
        #expect(channelMessage.targetChannels == [Channel.rootID])
        let chat = ChatMessage(received: channelMessage, state: await bob.session.state)
        #expect(chat.senderName == "Alice")
        #expect(chat.text == "73 & <gute> Nacht\nzweite Zeile")
        #expect(chat.kind == .channel(Channel.rootID))

        // Private message.
        try await alice.sendTextMessage("just for you", to: .users([bobSession]))
        let privateMessage = try #require(await nextTextMessage(bobEvents))
        #expect(privateMessage.targetSessions == [bobSession])
        #expect(ChatMessage(received: privateMessage, state: await bob.session.state).kind == .privateMessage(peer: aliceSession))

        // Reply in the opposite direction.
        let aliceEvents = await alice.session.events()
        try await bob.sendTextMessage("thanks", to: .users([aliceSession]))
        let reply = try #require(await nextTextMessage(aliceEvents))
        #expect(TextMessageFormatter.plainText(fromHTML: reply.message) == "thanks")

        await alice.disconnect()
        await bob.disconnect()
    }

    @Test func pingReportsServerInfo() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        let empty = try await ServerPinger.ping(using: POSIXDatagramTransport(host: "127.0.0.1", port: server.port))
        #expect(empty.version >= MumbleVersion(1, 3, 0))
        #expect(empty.userCount == 0)
        #expect(empty.maxUserCount > 0)
        #expect(empty.maxBandwidthPerUser > 0)
        #expect(empty.latencyMilliseconds < 500)

        let client = makeClient(server: server, name: "Zaehler")
        try await client.connect()
        try await client.waitUntilSynchronized()
        let one = try await ServerPinger.ping(using: POSIXDatagramTransport(host: "127.0.0.1", port: server.port))
        #expect(one.userCount == 1)
        await client.disconnect()
    }

    @Test func registeredCertificateIsRecognizedAgain() async throws {
        let server = try LocalMumbleServer()
        defer { server.stop() }
        try await server.waitUntilReady()

        // Generated certificate as PEM for openssl s_client.
        let material = try ClientIdentityMaterial.generate(commonName: "DL4STE")
        let directory = server.directory
        let certificatePath = directory.appendingPathComponent("client-cert.pem").path
        let keyPath = directory.appendingPathComponent("client-key.pem").path
        try pem(material.certificate, label: "CERTIFICATE").write(to: URL(fileURLWithPath: certificatePath))
        try pem(material.privateKey, label: "RSA PRIVATE KEY").write(to: URL(fileURLWithPath: keyPath))
        let identity = (certificate: certificatePath, key: keyPath)
        let hash = try material.info().hashIdentifier

        let first = makeClient(server: server, name: "DL4STE", identity: identity)
        try await first.connect()
        try await first.waitUntilSynchronized()
        let own = try #require(await first.session.state.ownUser)
        #expect(own.certificateHash == hash)
        #expect(!own.isRegistered)
        try await first.registerSelf()
        let deadline = ContinuousClock.now + .seconds(3)
        while await first.session.state.ownUser?.isRegistered != true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let registeredID = try #require(await first.session.state.ownUser?.userID)
        await first.disconnect()

        // New connection with the same certificate: recognized as registered.
        let second = makeClient(server: server, name: "DL4STE", identity: identity)
        try await second.connect()
        try await second.waitUntilSynchronized()
        #expect(await second.session.state.ownUser?.userID == registeredID)
        await second.disconnect()

        // Without a certificate the name is taken.
        let stranger = makeClient(server: server, name: "DL4STE")
        try await stranger.connect()
        await #expect(throws: ClientError.self) { try await stranger.waitUntilSynchronized() }
        await stranger.disconnect()
    }

    private func pem(_ der: Data, label: String) -> Data {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n".utf8)
    }
}
#endif
