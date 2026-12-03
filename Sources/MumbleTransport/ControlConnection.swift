// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import MumbleProtocol

/// Control-Kanal einer Mumble-Verbindung: Framing und Nachrichten über
/// einem beliebigen `ByteStreamTransport`.
public actor ControlConnection {
    public nonisolated let messages: AsyncThrowingStream<ControlMessage, any Error>

    private let transport: any ByteStreamTransport
    private let messagesContinuation: AsyncThrowingStream<ControlMessage, any Error>.Continuation
    private var readerTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var started = false

    public init(transport: any ByteStreamTransport) {
        self.transport = transport
        (messages, messagesContinuation) = AsyncThrowingStream.makeStream(of: ControlMessage.self)
    }

    /// Verbindet den Transport und beginnt mit dem Lesen.
    public func start() async throws {
        guard !started else { throw TransportError.alreadyConnected }
        started = true
        try await transport.connect()
        let transport = self.transport
        let continuation = messagesContinuation
        readerTask = Task {
            var decoder = ControlFrameDecoder()
            do {
                for try await chunk in transport.incoming {
                    for frame in try decoder.feed(chunk) {
                        continuation.yield(try ControlMessage(frame: frame))
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    /// Sendet eine Nachricht.
    public func send(_ message: ControlMessage) async throws {
        try await transport.send(message.encoded())
    }

    /// Sendet `Version` und `Authenticate`, wie es ein Client direkt nach dem
    /// TLS-Handshake tut. Der Server antwortet mit `CryptSetup`, den Kanälen,
    /// Benutzern und schließlich `ServerSync` (oder `Reject`).
    public func authenticate(
        username: String,
        password: String? = nil,
        tokens: [String] = [],
        version: MumbleProto_Version
    ) async throws {
        try await send(.version(version))
        var auth = MumbleProto_Authenticate()
        auth.username = username
        if let password { auth.password = password }
        auth.tokens = tokens
        auth.opus = true
        try await send(.authenticate(auth))
    }

    /// Sendet regelmäßig `Ping`. Der Server trennt nach 30 s ohne Ping.
    public func startPinging(every interval: Duration = .seconds(5),
                             clock: any Clock<Duration> = ContinuousClock()) {
        pingTask?.cancel()
        let start = ContinuousClock.now
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await clock.sleep(for: interval) } catch { return }
                var ping = MumbleProto_Ping()
                let elapsed = ContinuousClock.now - start
                ping.timestamp = UInt64(elapsed.components.seconds) * 1_000_000
                    + UInt64(elapsed.components.attoseconds / 1_000_000_000_000)
                do { try await self?.send(.ping(ping)) } catch { return }
            }
        }
    }

    public func stopPinging() {
        pingTask?.cancel()
        pingTask = nil
    }

    /// Schließt die Verbindung und beendet den Nachrichtenstrom.
    public func close() async {
        stopPinging()
        await transport.close()
        readerTask?.cancel()
        messagesContinuation.finish()
    }
}
