// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Unreliable datagram channel to the server (UDP) for voice and ping.
///
/// Implementations: `NetworkDatagramTransport` (Network.framework, Apple
/// only), `InMemoryDatagramTransport` (tests). Encryption and packet
/// format sit on top of it; a transport only knows datagrams.
public protocol DatagramTransport: Sendable {
    /// Prepares the channel. UDP has no handshake; the method returns as
    /// soon as sending is possible.
    func connect() async throws

    /// Sends a datagram. Losses are not reported.
    func send(_ datagram: [UInt8]) async throws

    /// Received datagrams. Ends on close. Single reader only.
    var incoming: AsyncStream<[UInt8]> { get }

    /// Closes the channel. Calling it more than once is allowed.
    func close() async
}

/// Datagram channel without a network for tests: sent datagrams end up in
/// `outgoing`, received ones are fed in with `deliver(_:)`. `isBlocked`
/// simulates a blocked UDP path.
public actor InMemoryDatagramTransport: DatagramTransport {
    public nonisolated let incoming: AsyncStream<[UInt8]>
    public nonisolated let outgoing: AsyncStream<[UInt8]>

    private let incomingContinuation: AsyncStream<[UInt8]>.Continuation
    private let outgoingContinuation: AsyncStream<[UInt8]>.Continuation
    public private(set) var isConnected = false
    public private(set) var isClosed = false
    /// Discards everything in both directions.
    public var isBlocked = false
    public private(set) var sentDatagrams: [[UInt8]] = []

    public init() {
        (incoming, incomingContinuation) = AsyncStream.makeStream(of: [UInt8].self)
        (outgoing, outgoingContinuation) = AsyncStream.makeStream(of: [UInt8].self)
    }

    public func connect() async throws {
        guard !isClosed else { throw TransportError.closed }
        isConnected = true
    }

    public func send(_ datagram: [UInt8]) async throws {
        guard isConnected, !isClosed else { throw TransportError.notConnected }
        guard !isBlocked else { return }
        sentDatagrams.append(datagram)
        outgoingContinuation.yield(datagram)
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        isConnected = false
        incomingContinuation.finish()
        outgoingContinuation.finish()
    }

    public func setBlocked(_ blocked: Bool) {
        isBlocked = blocked
    }

    /// Feeds in a datagram as if it came from the server.
    public func deliver(_ datagram: [UInt8]) {
        guard !isBlocked else { return }
        incomingContinuation.yield(datagram)
    }
}
