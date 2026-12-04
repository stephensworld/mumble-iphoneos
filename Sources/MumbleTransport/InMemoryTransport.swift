// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Transport without a network: what the client sends ends up in `outgoing`;
/// what the server should send is fed in with `deliver(_:)`.
///
/// For unit tests and SwiftUI previews.
public actor InMemoryTransport: ByteStreamTransport {
    public nonisolated let incoming: AsyncThrowingStream<[UInt8], any Error>
    /// All bytes sent by the client, in sending order.
    public nonisolated let outgoing: AsyncStream<[UInt8]>

    private let incomingContinuation: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private let outgoingContinuation: AsyncStream<[UInt8]>.Continuation
    private var connectError: (any Error)?

    public private(set) var isConnected = false
    public private(set) var isClosed = false
    /// All bytes sent so far, concatenated.
    public private(set) var sentBytes: [UInt8] = []

    public init(failConnectWith error: (any Error)? = nil) {
        (incoming, incomingContinuation) = AsyncThrowingStream.makeStream(of: [UInt8].self)
        (outgoing, outgoingContinuation) = AsyncStream.makeStream(of: [UInt8].self)
        connectError = error
    }

    public func connect() async throws {
        if let connectError { throw connectError }
        guard !isClosed else { throw TransportError.closed }
        guard !isConnected else { throw TransportError.alreadyConnected }
        isConnected = true
    }

    public func send(_ bytes: [UInt8]) async throws {
        guard isConnected, !isClosed else { throw TransportError.notConnected }
        sentBytes += bytes
        outgoingContinuation.yield(bytes)
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        isConnected = false
        incomingContinuation.finish()
        outgoingContinuation.finish()
    }

    // MARK: Server side

    /// Feeds in bytes as if they came from the server.
    public func deliver(_ bytes: [UInt8]) {
        incomingContinuation.yield(bytes)
    }

    /// Ends the receive stream, optionally with an error (connection abort).
    public func finish(throwing error: (any Error)? = nil) {
        incomingContinuation.finish(throwing: error)
    }
}
