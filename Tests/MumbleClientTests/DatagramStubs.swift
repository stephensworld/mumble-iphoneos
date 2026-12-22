// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleTransport

/// Datagram transport whose `connect()` never succeeds: it waits until
/// `close()` (like a connection waiting for a network or a permission), or
/// fails right away with `failing`.
actor StuckDatagramTransport: DatagramTransport {
    nonisolated let incoming: AsyncStream<[UInt8]>
    private let continuation: AsyncStream<[UInt8]>.Continuation
    private let failing: Bool
    private var waiter: CheckedContinuation<Void, any Error>?
    private(set) var isClosed = false

    init(failing: Bool = false) {
        self.failing = failing
        (incoming, continuation) = AsyncStream.makeStream(of: [UInt8].self)
    }

    func connect() async throws {
        if failing || isClosed { throw TransportError.closed }
        try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func send(_ datagram: [UInt8]) async throws {
        throw TransportError.notConnected
    }

    func close() async {
        isClosed = true
        waiter?.resume(throwing: TransportError.closed)
        waiter = nil
        continuation.finish()
    }
}
