// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if os(Linux)
import Foundation
import Testing

/// Starts a `mumble-server` (Ubuntu package) with its own database in a
/// temporary directory.
///
/// The process is terminated in any case: via `stop()` (with `defer` in
/// the tests), at the latest when the object is released and, if a test
/// hangs and the test program ends, via an `atexit` handler.
final class LocalMumbleServer: @unchecked Sendable {
    static let binary = "/usr/bin/mumble-server"
    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: binary)
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/openssl")
    }
    /// Time limit per test of the integration suites.
    static let testTimeLimit = TimeLimitTrait.Duration.minutes(2)

    let port: UInt16
    let superUserPassword = "geheim"
    let directory: URL
    private let process = Process()
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        port = Self.freePort()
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

        // Set the superuser password (the process exits afterwards).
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
        // In the foreground the server writes its log to stdout/stderr.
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

    /// Random free port (TCP and UDP) below the range from which Linux
    /// assigns ephemeral client ports (32768–60999). Otherwise a client
    /// socket of a test running in parallel that is just open could occupy
    /// the port, and the server does not start.
    private static func freePort() -> UInt16 {
        for _ in 0..<50 {
            let port = UInt16.random(in: 20000...32000)
            if isFree(port, type: Int32(SOCK_STREAM.rawValue)), isFree(port, type: Int32(SOCK_DGRAM.rawValue)) {
                return port
            }
        }
        return UInt16.random(in: 20000...32000)
    }

    private static func isFree(_ port: UInt16, type: Int32) -> Bool {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// Waits until the server accepts connections.
    func waitUntilReady(timeout: Duration = .seconds(10)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let log = (try? String(contentsOf: directory.appendingPathComponent("server.log"), encoding: .utf8)) ?? ""
            if log.contains("Server listening on") { return }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let log = (try? String(contentsOf: directory.appendingPathComponent("server.log"), encoding: .utf8)) ?? ""
        Issue.record("mumble-server on port \(port) not ready (running: \(process.isRunning)):\n\(log.suffix(2000))")
        throw CancellationError()
    }

    /// Stops the server and cleans up; calling it more than once does no harm.
    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        if process.isRunning {
            // SIGKILL instead of terminate(): SIGTERM may be blocked in the
            // inherited signal mask.
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        if process.processIdentifier != 0 { ProcessRegistry.remove(process.processIdentifier) }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Running server processes that still have to be terminated when the
/// test program ends (e.g. after a timeout).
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
