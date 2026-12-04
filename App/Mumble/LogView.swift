// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import SwiftUI

/// Log of the app with a share button (for bug reports).
struct LogView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(model.log.entries.reversed()) { entry in
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(entry.text)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
            }
        }
        .overlay {
            if model.log.entries.isEmpty {
                ContentUnavailableView("No Entries Yet", systemImage: "doc.text")
            }
        }
        .navigationTitle("Log")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: model.log.text, subject: Text("Mumble Log")) {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
    }
}
