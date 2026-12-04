// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Details of a channel with its description; long descriptions are
/// requested from the server when opened.
struct ChannelInfoView: View {
    let channelID: UInt32
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let channel = model.server.channels[channelID] {
                    Section {
                        if let description = channel.description, !description.isEmpty {
                            Text(verbatim: TextMessageFormatter.plainText(fromHTML: description))
                                .textSelection(.enabled)
                        } else if channel.descriptionHash != nil {
                            HStack {
                                ProgressView()
                                Text("Loading description…")
                            }
                        } else {
                            Text("No Description").foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Description")
                    }
                    Section {
                        LabeledContent("Path", value: model.server.path(to: channelID).map(\.name).joined(separator: " / "))
                        LabeledContent("Users", value: userCount(of: channel))
                        if channel.isTemporary { LabeledContent("Temporary", value: String(localized: "yes")) }
                        if !channel.links.isEmpty {
                            LabeledContent("Linked to", value: channel.links.compactMap { model.server.channels[$0]?.name }
                                .sorted().joined(separator: ", "))
                        }
                        if channel.isEnterRestricted && !channel.canEnter {
                            Label("Entering not allowed", systemImage: "lock")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if channel.id != model.server.ownUser?.channelID {
                        Section {
                            Button("Enter Channel") {
                                model.join(channel)
                                dismiss()
                            }
                            .disabled(channel.isEnterRestricted && !channel.canEnter)
                        }
                    }
                } else {
                    ContentUnavailableView("Channel No Longer Exists", systemImage: "questionmark.folder")
                }
            }
            .navigationTitle(model.server.channels[channelID]?.name ?? String(localized: "Channel"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                if let channel = model.server.channels[channelID] { model.loadDescription(of: channel) }
            }
        }
    }

    private func userCount(of channel: Channel) -> String {
        let count = model.server.users(in: channelID).count
        guard channel.maxUsers > 0 else { return "\(count)" }
        return String(localized: "\(count) of \(Int(channel.maxUsers))")
    }
}
