// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Ruft das Kommandozeilenwerkzeug `openssl` als Gegenprobe auf. Gesucht wird
/// in `OPENSSL_BIN`, den üblichen Homebrew-Pfaden und `PATH`; nur OpenSSL 3
/// zählt (das LibreSSL von macOS kann die PKCS#12-Varianten nicht). Fehlt es,
/// werden die Gegenproben übersprungen.
enum OpenSSL {
    static let path: String? = locate()
    static var isAvailable: Bool { path != nil }

    private static func locate() -> String? {
        let environment = ProcessInfo.processInfo.environment
        var candidates: [String] = []
        if let explicit = environment["OPENSSL_BIN"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        candidates += ["/opt/homebrew/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl"]
        for directory in (environment["PATH"] ?? "").split(separator: ":") where !directory.isEmpty {
            candidates.append("\(directory)/openssl")
        }
        return candidates.first { isExecutable($0) && isOpenSSL3($0) }
    }

    private static func isExecutable(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    private static func isOpenSSL3(_ path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0
            && String(decoding: output, as: UTF8.self).hasPrefix("OpenSSL 3")
    }

    struct Result {
        let status: Int32
        let output: String
    }

    /// Führt `openssl` in einem temporären Verzeichnis aus; `files` werden
    /// vorher dort abgelegt, die Datei `out` danach zurückgegeben.
    static func run(_ arguments: [String], files: [String: Data] = [:]) throws -> (Result, Data?) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("openssl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, data) in files {
            try data.write(to: directory.appendingPathComponent(name))
        }
        guard let path else { throw CocoaError(.fileNoSuchFile) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let out = try? Data(contentsOf: directory.appendingPathComponent("out"))
        return (Result(status: process.terminationStatus, output: String(decoding: output, as: UTF8.self)), out)
    }

    static func pem(_ der: Data, label: String) -> Data {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n".utf8)
    }
}
