// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleAudio
import MumbleModel
import MumbleProto
import MumbleProtocol
import MumbleTransport
import Testing
@testable import MumbleClient

@Suite("Client-Fassade")
struct MumbleClientTests {
    private func login(_ transport: InMemoryTransport, server: FakeVoiceServer) async throws {
        var version = MumbleProto_Version()
        version.versionV2 = MumbleVersion(1, 5, 517).v2
        var root = MumbleProto_ChannelState()
        root.channelID = 0
        root.name = "Root"
        var other = MumbleProto_UserState()
        other.session = 2
        other.name = "Sprecher"
        var own = MumbleProto_UserState()
        own.session = 1
        own.name = "DL4STE"
        var sync = MumbleProto_ServerSync()
        sync.session = 1
        let messages: [ControlMessage] = [
            .version(version), .cryptSetup(server.setup), .channelState(root),
            .userState(other), .userState(own), .serverSync(sync),
        ]
        for message in messages { await transport.deliver(try message.encoded()) }
    }

    @Test func tunnelledAudioReachesFramesAndTalkingState() async throws {
        let transport = InMemoryTransport()
        let server = FakeVoiceServer()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE"))
        try await client.connect()
        try await login(transport, server: server)
        try await client.waitUntilSynchronized()
        #expect(await client.voiceStatus().path == .tunnel)
        #expect(await client.voiceStatus().format == .protobuf)

        // Version und Authenticate wurden gesendet.
        var outgoing = transport.outgoing.makeAsyncIterator()
        var decoder = ControlFrameDecoder()
        var sentTypes: [MessageType] = []
        while sentTypes.count < 2, let chunk = await outgoing.next() {
            sentTypes += try decoder.feed(chunk).compactMap(\.type)
        }
        #expect(sentTypes == [.version, .authenticate])

        let encoder = try OpusEncoder()
        let codec = UDPPacketCodec(format: .protobuf, role: .server)
        for i in 0..<5 {
            let pcm = (0..<960).map { Float(sin(Double($0 + i * 960) * 0.05)) * 0.3 }
            let packet = AudioPacket(senderSession: 2, frameNumber: UInt64(i * 2),
                                     payload: try encoder.encode(pcm), isTerminator: i == 4)
            await transport.deliver(try ControlMessage.udpTunnel(try codec.encode(packet)).encoded())
        }

        var samples = 0
        var sawTalking = false
        for await frame in client.voiceFrames {
            #expect(frame.session == 2)
            samples += frame.samples.count
            if await client.session.state.users[2]?.isTalking == true { sawTalking = true }
            if frame.isLastFrame { break }
        }
        #expect(samples == 5 * 960)
        #expect(sawTalking)
        // Nach dem Ende spricht niemand mehr.
        let deadline = ContinuousClock.now + .seconds(2)
        while await client.session.state.users[2]?.isTalking == true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.session.state.users[2]?.isTalking == false)
        await client.disconnect()
    }

    @Test func joinChannelSendsUserState() async throws {
        let transport = InMemoryTransport()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE"))
        await #expect(throws: ClientError.notSynchronized) { try await client.joinChannel(3) }
        try await client.connect()
        try await login(transport, server: FakeVoiceServer())
        try await client.waitUntilSynchronized()
        try await client.joinChannel(3)

        var decoder = ControlFrameDecoder()
        var moves: [MumbleProto_UserState] = []
        for await chunk in transport.outgoing {
            for frame in try decoder.feed(chunk) {
                if case .userState(let state) = try ControlMessage(frame: frame) { moves.append(state) }
            }
            if !moves.isEmpty { break }
        }
        #expect(moves.first?.session == 1)
        #expect(moves.first?.channelID == 3)
        await client.disconnect()
    }

    @Test func rejectionEndsConnection() async throws {
        let transport = InMemoryTransport()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE"))
        try await client.connect()
        var reject = MumbleProto_Reject()
        reject.type = .serverFull
        reject.reason = "Server voll"
        await transport.deliver(try ControlMessage.reject(reject).encoded())
        await #expect(throws: ClientError.disconnected("Server voll")) { try await client.waitUntilSynchronized() }
        await client.disconnect()
    }

    @Test func rejectedCertificateIsVisibleInStateAndError() async throws {
        let chain = ServerCertificateChain(host: "stwo.biz", port: 8085, certificates: [Data("abc".utf8)],
                                           isTrustedBySystem: false)
        let fingerprint = try #require(chain.sha256Fingerprint)
        let client = MumbleClient(controlTransport: CertificateRejectingTransport(chain: chain),
                                  datagramTransport: nil, configuration: .init(username: "DL4STE"))
        await #expect(throws: TransportError.serverCertificateRejected(fingerprint: fingerprint)) {
            try await client.connect()
        }
        #expect(client.serverCertificate == chain)
        guard case .disconnected(let reason) = await client.connectionState else {
            Issue.record("nicht getrennt"); return
        }
        #expect(reason?.contains(fingerprint) == true)
    }

    @Test func failedAuthenticationEndsConnection() async throws {
        let transport = SendFailingTransport()
        let client = MumbleClient(controlTransport: transport, datagramTransport: nil,
                                  configuration: ClientConfiguration(username: "DL4STE"))
        await #expect(throws: TransportError.closed) { try await client.connect() }
        #expect(await client.connectionState == .disconnected(reason: String(describing: TransportError.closed)))
        await #expect(throws: ClientError.disconnected(String(describing: TransportError.closed))) {
            try await client.waitUntilSynchronized(timeout: .milliseconds(200))
        }
        #expect(await transport.isClosed)
        await client.disconnect()
    }
}

/// Verbindet, kann aber nichts senden (etwa Abbruch direkt nach dem Handshake).
private actor SendFailingTransport: ByteStreamTransport {
    nonisolated let incoming: AsyncThrowingStream<[UInt8], any Error>
    private let continuation: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private(set) var isClosed = false

    init() {
        (incoming, continuation) = AsyncThrowingStream.makeStream(of: [UInt8].self)
    }

    func connect() async throws {}

    func send(_ bytes: [UInt8]) async throws {
        throw TransportError.closed
    }

    func close() async {
        isClosed = true
        continuation.finish()
    }
}

/// Liefert eine Zertifikatskette und lehnt sie beim Verbinden ab.
private struct CertificateRejectingTransport: ByteStreamTransport {
    let chain: ServerCertificateChain
    let incoming = AsyncThrowingStream<[UInt8], any Error> { $0.finish() }

    var serverCertificate: ServerCertificateChain? { chain }

    func connect() async throws {
        throw TransportError.serverCertificateRejected(fingerprint: chain.sha256Fingerprint ?? "")
    }

    func send(_ bytes: [UInt8]) async throws { throw TransportError.notConnected }
    func close() async {}
}
