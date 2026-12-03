// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Transport ohne Netz: was der Client sendet, landet in `outgoing`; was der
/// Server schicken soll, wird mit `deliver(_:)` eingespeist.
///
/// Für Unit-Tests und SwiftUI-Vorschauen.
public actor InMemoryTransport: ByteStreamTransport {
    public nonisolated let incoming: AsyncThrowingStream<[UInt8], any Error>
    /// Alle vom Client gesendeten Bytes in Sendereihenfolge.
    public nonisolated let outgoing: AsyncStream<[UInt8]>

    private let incomingContinuation: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private let outgoingContinuation: AsyncStream<[UInt8]>.Continuation
    private var connectError: (any Error)?

    public private(set) var isConnected = false
    public private(set) var isClosed = false
    /// Alle bisher gesendeten Bytes, aneinandergehängt.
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

    // MARK: Serverseite

    /// Speist Bytes ein, als kämen sie vom Server.
    public func deliver(_ bytes: [UInt8]) {
        incomingContinuation.yield(bytes)
    }

    /// Beendet den Empfangsstrom, optional mit Fehler (Verbindungsabbruch).
    public func finish(throwing error: (any Error)? = nil) {
        incomingContinuation.finish(throwing: error)
    }
}
