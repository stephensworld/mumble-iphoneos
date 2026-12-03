// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation

/// Startet einen `mumble-server` (Ubuntu-Paket) mit eigener Datenbank in
/// einem temporären Verzeichnis.
final class LocalMumbleServer: @unchecked Sendable {
    static let binary = "/usr/bin/mumble-server"
    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: binary)
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl")
    }

    let port: UInt16
    let superUserPassword = "geheim"
    let directory: URL
    private let process = Process()

    init() throws {
        port = UInt16.random(in: 40000...59000)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumble-server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ini = """
        database=\(directory.path)/server.sqlite
        host=127.0.0.1
        port=\(port)
        welcometext="Testserver"
        uname=\(ProcessInfo.processInfo.environment["USER"] ?? "root")
        """
        let iniURL = directory.appendingPathComponent("server.ini")
        try ini.write(to: iniURL, atomically: true, encoding: .utf8)

        // Superuser-Passwort setzen (Prozess beendet sich danach).
        let setup = Process()
        setup.executableURL = URL(fileURLWithPath: Self.binary)
        setup.arguments = ["-ini", iniURL.path, "-supw", superUserPassword]
        setup.standardOutput = FileHandle.nullDevice
        setup.standardError = FileHandle.nullDevice
        try setup.run()
        setup.waitUntilExit()

        process.executableURL = URL(fileURLWithPath: Self.binary)
        // Im Vordergrund schreibt der Server sein Protokoll nach stdout/stderr.
        let logURL = directory.appendingPathComponent("server.log")
        _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        process.arguments = ["-ini", iniURL.path, "-fg"]
        process.standardOutput = log
        process.standardError = log
        try process.run()
    }

    /// Wartet, bis der Server Verbindungen annimmt.
    func waitUntilReady(timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let log = (try? String(contentsOf: directory.appendingPathComponent("server.log"), encoding: .utf8)) ?? ""
            if log.contains("Server listening on") { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CancellationError()
    }

    func stop() {
        if process.isRunning {
            // SIGKILL statt terminate(): SIGTERM kann in der geerbten
            // Signalmaske blockiert sein.
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: directory)
    }
}
#endif
