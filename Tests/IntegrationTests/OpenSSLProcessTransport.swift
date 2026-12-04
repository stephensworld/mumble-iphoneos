// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import MumbleKit

/// Simple TLS transport for integration tests on Linux: the byte stream
/// runs through `openssl s_client` as a subprocess. No replacement for a
/// real transport (no certificate verification), but without additional
/// dependencies. A client identity is passed as PEM files.
final class OpenSSLProcessTransport: ByteStreamTransport, @unchecked Sendable {
    let incoming: AsyncThrowingStream<[UInt8], any Error>
    private let continuation: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let lock = NSLock()
    private var closed = false
    /// Recording of all received bytes (for test data).
    private var received: [UInt8] = []

    init(host: String, port: UInt16, certificatePath: String? = nil, keyPath: String? = nil,
         opensslPath: String = "/usr/bin/openssl") {
        (incoming, continuation) = AsyncThrowingStream.makeStream(of: [UInt8].self)
        process.executableURL = URL(fileURLWithPath: opensslPath)
        var arguments = ["s_client", "-connect", "\(host):\(port)", "-quiet", "-no_ign_eof", "-nocommands"]
        if let certificatePath, let keyPath {
            arguments += ["-cert", certificatePath, "-key", keyPath]
        }
        process.arguments = arguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
    }

    var receivedBytes: [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return received
    }

    func connect() async throws {
        let continuation = self.continuation
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else {
                let bytes = [UInt8](data)
                self?.record(bytes)
                continuation.yield(bytes)
            }
        }
        // The end of the stream comes solely via EOF on stdout. Finishing in the
        // terminationHandler would race with the readabilityHandler and could
        // discard the last bytes (e.g. a `Reject` right before the connection
        // ends): the process end is often reported before the pipe content
        // has been read.
        try process.run()
    }

    func send(_ bytes: [UInt8]) async throws {
        let isClosed = lock.withLock { closed }
        guard !isClosed else { throw TransportError.closed }
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(bytes))
    }

    func close() async {
        let wasClosed = lock.withLock {
            defer { closed = true }
            return closed
        }
        guard !wasClosed else { return }
        // EOF on stdin ends s_client (-no_ign_eof). Additionally terminate it
        // hard: the test process inherits a signal mask in which SIGTERM may
        // be blocked.
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        continuation.finish()
    }

    private func record(_ bytes: [UInt8]) {
        lock.lock()
        received += bytes
        lock.unlock()
    }
}
#endif
