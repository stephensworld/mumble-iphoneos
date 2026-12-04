// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Angaben zu einem Kanal mit Beschreibung; lange Beschreibungen werden
/// beim Öffnen vom Server angefordert.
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
                                Text("Beschreibung wird geladen …")
                            }
                        } else {
                            Text("Keine Beschreibung").foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("Beschreibung")
                    }
                    Section {
                        LabeledContent("Pfad", value: model.server.path(to: channelID).map(\.name).joined(separator: " / "))
                        LabeledContent("Benutzer", value: "\(model.server.users(in: channelID).count)"
                                       + (channel.maxUsers > 0 ? " von \(channel.maxUsers)" : ""))
                        if channel.isTemporary { LabeledContent("Temporär", value: "ja") }
                        if !channel.links.isEmpty {
                            LabeledContent("Verknüpft mit", value: channel.links.compactMap { model.server.channels[$0]?.name }
                                .sorted().joined(separator: ", "))
                        }
                        if channel.isEnterRestricted && !channel.canEnter {
                            Label("Betreten nicht erlaubt", systemImage: "lock")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if channel.id != model.server.ownUser?.channelID {
                        Section {
                            Button("Kanal betreten") {
                                model.join(channel)
                                dismiss()
                            }
                            .disabled(channel.isEnterRestricted && !channel.canEnter)
                        }
                    }
                } else {
                    ContentUnavailableView("Kanal nicht mehr vorhanden", systemImage: "questionmark.folder")
                }
            }
            .navigationTitle(model.server.channels[channelID]?.name ?? "Kanal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
            .task {
                if let channel = model.server.channels[channelID] { model.loadDescription(of: channel) }
            }
        }
    }
}
