// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Observation
import os

/// Protokoll der App: geht an die Konsole (Subsystem `de.dl4ste.mumble`,
/// in Xcode und in der Konsolen-App sichtbar) und in eine Liste, die sich
/// in der App ansehen und teilen lässt.
@MainActor
@Observable
final class AppLog {
    struct Entry: Identifiable, Sendable {
        let id = UUID()
        let date: Date
        let text: String
    }

    private(set) var entries: [Entry] = []
    private let logger = Logger(subsystem: "de.dl4ste.mumble", category: "App")
    private let maximumEntries = 1_000

    func add(_ text: String) {
        logger.notice("\(text, privacy: .public)")
        entries.append(Entry(date: .now, text: text))
        if entries.count > maximumEntries {
            entries.removeFirst(entries.count - maximumEntries)
        }
    }

    /// Gesamtes Protokoll als Text zum Teilen.
    var text: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var lines = [Self.deviceSummary]
        lines += entries.map { "\(formatter.string(from: $0.date))  \($0.text)" }
        return lines.joined(separator: "\n")
    }

    static var deviceSummary: String {
        let info = ProcessInfo.processInfo
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "Mumble Test \(version) (\(build)), \(info.operatingSystemVersionString)"
    }
}
