// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Ruft das Kommandozeilenwerkzeug `openssl` als Gegenprobe auf (nur wenn
/// vorhanden, etwa unter Linux).
enum OpenSSL {
    static let path = "/usr/bin/openssl"
    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: path) }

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
