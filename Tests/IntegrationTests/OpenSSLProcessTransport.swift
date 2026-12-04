// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import MumbleKit

/// Einfacher TLS-Transport für Integrationstests unter Linux: der Bytestrom
/// läuft über `openssl s_client` als Unterprozess. Kein Ersatz für einen
/// echten Transport (keine Zertifikatsprüfung), aber ohne zusätzliche
/// Abhängigkeiten. Eine Client-Identität wird als PEM-Dateien übergeben.
final class OpenSSLProcessTransport: ByteStreamTransport, @unchecked Sendable {
    let incoming: AsyncThrowingStream<[UInt8], any Error>
    private let continuation: AsyncThrowingStream<[UInt8], any Error>.Continuation
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let lock = NSLock()
    private var closed = false
    /// Mitschnitt aller empfangenen Bytes (für Testdaten).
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
        // Das Ende des Stroms kommt allein über EOF auf stdout. Ein Beenden im
        // terminationHandler liefe gegen den readabilityHandler und könnte die
        // letzten Bytes (z. B. ein `Reject` direkt vor dem Verbindungsende)
        // verwerfen: das Prozessende wird oft gemeldet, bevor der Pipe-Inhalt
        // gelesen ist.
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
        // EOF auf stdin beendet s_client (-no_ign_eof). Zusätzlich hart
        // beenden: der Testprozess vererbt eine Signalmaske, in der SIGTERM
        // blockiert sein kann.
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
