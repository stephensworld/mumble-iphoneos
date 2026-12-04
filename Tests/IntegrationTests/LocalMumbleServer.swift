// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import Testing

/// Startet einen `mumble-server` (Ubuntu-Paket) mit eigener Datenbank in
/// einem temporären Verzeichnis.
///
/// Der Prozess wird in jedem Fall beendet: über `stop()` (per `defer` in
/// den Tests), spätestens beim Freigeben des Objekts und, falls ein Test
/// hängen bleibt und das Testprogramm endet, über einen `atexit`-Handler.
final class LocalMumbleServer: @unchecked Sendable {
    static let binary = "/usr/bin/mumble-server"
    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: binary)
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl")
    }
    /// Zeitlimit je Test der Integrations-Suiten.
    static let testTimeLimit = TimeLimitTrait.Duration.minutes(2)

    let port: UInt16
    let superUserPassword = "geheim"
    let directory: URL
    private let process = Process()
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        port = UInt16.random(in: 40000...59000)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumble-server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try start()
        } catch {
            stop()
            throw error
        }
    }

    private func start() throws {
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
        ProcessRegistry.add(setup.processIdentifier)
        defer { ProcessRegistry.remove(setup.processIdentifier) }
        let deadline = Date().addingTimeInterval(30)
        while setup.isRunning && Date() < deadline { usleep(20_000) }
        if setup.isRunning {
            kill(setup.processIdentifier, SIGKILL)
            setup.waitUntilExit()
            throw CancellationError()
        }

        process.executableURL = URL(fileURLWithPath: Self.binary)
        // Im Vordergrund schreibt der Server sein Protokoll nach stdout/stderr.
        let logURL = directory.appendingPathComponent("server.log")
        _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        process.arguments = ["-ini", iniURL.path, "-fg"]
        process.standardOutput = log
        process.standardError = log
        try process.run()
        ProcessRegistry.add(process.processIdentifier)
    }

    deinit { stop() }

    /// Wartet, bis der Server Verbindungen annimmt.
    func waitUntilReady(timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let log = (try? String(contentsOf: directory.appendingPathComponent("server.log"), encoding: .utf8)) ?? ""
            if log.contains("Server listening on") { return }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let log = (try? String(contentsOf: directory.appendingPathComponent("server.log"), encoding: .utf8)) ?? ""
        Issue.record("mumble-server auf Port \(port) nicht bereit (läuft: \(process.isRunning)):\n\(log.suffix(2000))")
        throw CancellationError()
    }

    /// Beendet den Server und räumt auf; mehrfacher Aufruf schadet nicht.
    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        if process.isRunning {
            // SIGKILL statt terminate(): SIGTERM kann in der geerbten
            // Signalmaske blockiert sein.
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        if process.processIdentifier != 0 { ProcessRegistry.remove(process.processIdentifier) }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Laufende Serverprozesse, die beim Ende des Testprogramms noch beendet
/// werden müssen (etwa nach einer Zeitüberschreitung).
private enum ProcessRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pids: Set<pid_t> = []
    private static let installHandler: Void = {
        atexit {
            ProcessRegistry.killAll()
        }
    }()

    static func add(_ pid: pid_t) {
        _ = installHandler
        lock.lock(); defer { lock.unlock() }
        pids.insert(pid)
    }

    static func remove(_ pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        pids.remove(pid)
    }

    static func killAll() {
        lock.lock(); defer { lock.unlock() }
        for pid in pids { kill(pid, SIGKILL) }
        pids.removeAll()
    }
}
#endif
