// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Drag payload for a user row: a plain string with the session.
enum UserDrag {
    private static let prefix = "mumble-user:"

    static func payload(for session: UInt32) -> String { "\(prefix)\(session)" }

    static func session(from payload: String) -> UInt32? {
        guard payload.hasPrefix(prefix) else { return nil }
        return UInt32(payload.dropFirst(prefix.count))
    }
}

/// Channel picker for moving another user.
struct MoveUserView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let session: UInt32
    /// Name when the sheet was opened; a different user with the same
    /// session number is not moved.
    let name: String

    private var user: User? {
        model.server.users[session].flatMap { $0.name == name ? $0 : nil }
    }

    var body: some View {
        NavigationStack {
            List {
                if let user, let tree = model.server.tree() {
                    Section {
                        ForEach(Self.channels(in: tree), id: \.channel.id) { entry in
                            row(entry.channel, depth: entry.depth, user: user)
                        }
                    } header: {
                        Text("Move \(user.name) to")
                    }
                } else {
                    Text("The user has left the server.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Move to…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onChange(of: user == nil) { _, left in
                if left { dismiss() }
            }
            .task(id: model.permissionsGeneration) {
                if let channel = user?.channelID { model.requestPermissions(in: channel) }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ channel: Channel, depth: Int, user: User) -> some View {
        let isCurrent = channel.id == user.channelID
        let isOwn = channel.id == model.server.ownUser?.channelID
        let name = channel.name.isEmpty ? String(localized: "Channel \(Int(channel.id))") : channel.name
        return Button {
            model.move(session, to: channel.id)
            dismiss()
        } label: {
            HStack {
                Image(systemName: isCurrent ? "checkmark.circle.fill" : "bubble.left.and.bubble.right")
                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                Text(name)
                    .fontWeight(isCurrent ? .semibold : .regular)
                Spacer()
                if isOwn {
                    Text("My Channel")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, CGFloat(depth) * 16)
        }
        .disabled(isCurrent || !model.canMove(session, to: channel.id))
        .accessibilityLabel(name)
        .accessibilityValue(isCurrent ? Text("current channel") : (isOwn ? Text("My Channel") : Text(verbatim: "")))
    }

    static func channels(in node: ChannelNode, depth: Int = 0) -> [(channel: Channel, depth: Int)] {
        [(node.channel, depth)] + node.children.flatMap { channels(in: $0, depth: depth + 1) }
    }
}
