// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Observation
import os

/// Log of the app: goes to the console (subsystem `de.dl4ste.mumble`,
/// visible in Xcode and in the Console app) and into a list that can be
/// viewed and shared in the app.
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

    /// The whole log as text for sharing.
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
        return "Mumble \(version) (\(build)), \(info.operatingSystemVersionString)"
    }
}
