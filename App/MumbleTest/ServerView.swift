// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Kanalbaum mit Benutzern; Tippen auf einen Kanal wechselt hinein.
struct ServerView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section {
                StatusRow()
            }
            if let tree = model.server.tree() {
                Section("Kanäle") {
                    ForEach(Self.rows(for: tree)) { row in
                        switch row.kind {
                        case .channel(let channel, let depth, let count):
                            ChannelRow(channel: channel, depth: depth, userCount: count,
                                       isOwnChannel: channel.id == model.server.ownUser?.channelID)
                                .contentShape(Rectangle())
                                .onTapGesture { model.join(channel) }
                        case .user(let user, let depth):
                            UserRow(user: user, depth: depth, isSelf: user.session == model.server.ownSession)
                        }
                    }
                }
            } else {
                Section {
                    HStack {
                        ProgressView()
                        Text("Warte auf Kanalliste …")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.connectionState == .connected { TransmitPanel() }
        }
        .navigationTitle(model.server.rootChannel?.name ?? "Verbinde …")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Trennen", role: .destructive) { model.disconnect() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink { LogView() } label: { Image(systemName: "doc.text") }
                    .accessibilityLabel("Protokoll")
            }
        }
    }

    // MARK: Baum als flache Liste

    struct Row: Identifiable {
        enum Kind {
            case channel(Channel, depth: Int, userCount: Int)
            case user(User, depth: Int)
        }

        let id: String
        let kind: Kind
    }

    static func rows(for node: ChannelNode, depth: Int = 0) -> [Row] {
        var rows = [Row(id: "c\(node.channel.id)",
                        kind: .channel(node.channel, depth: depth, userCount: node.totalUserCount))]
        rows += node.users.map { Row(id: "u\($0.session)", kind: .user($0, depth: depth + 1)) }
        for child in node.children {
            rows += self.rows(for: child, depth: depth + 1)
        }
        return rows
    }
}

/// Verbindungs- und Sprachstatus.
private struct StatusRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(stateText, systemImage: stateIcon)
                .font(.headline)
            if let status = model.voiceStatus {
                Text("Sprache: \(AppModel.describe(status.path))"
                     + (status.udpPingMilliseconds.map { String(format: ", Ping %.0f ms", $0) } ?? ""))
                    .font(.subheadline)
                Text("Pakete UDP \(status.udpPacketsReceived), Tunnel \(status.tunnelPacketsReceived), "
                     + "verloren \(status.local.lost), spät \(status.local.late)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            let talking = model.server.talkingUsers.map(\.name)
            if !talking.isEmpty {
                Label(talking.joined(separator: ", "), systemImage: "waveform")
                    .foregroundStyle(.green)
                    .font(.subheadline)
            }
            if let error = model.audioError {
                Text("Audio: \(error)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let fingerprint = model.certificateFingerprint {
                Text("Zertifikat SHA-256: \(fingerprint)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
    }

    private var stateText: String {
        switch model.connectionState {
        case .idle: "Bereit"
        case .connecting: "Verbinde …"
        case .synchronizing: "Anmeldung …"
        case .connected: "Verbunden"
        case .disconnected(let reason): "Getrennt" + (reason.map { ": \($0)" } ?? "")
        }
    }

    private var stateIcon: String {
        switch model.connectionState {
        case .connected: "checkmark.circle.fill"
        case .disconnected: "xmark.circle"
        default: "arrow.triangle.2.circlepath"
        }
    }
}

private struct ChannelRow: View {
    let channel: Channel
    let depth: Int
    let userCount: Int
    let isOwnChannel: Bool

    var body: some View {
        HStack {
            Image(systemName: isOwnChannel ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                .foregroundStyle(isOwnChannel ? Color.accentColor : .secondary)
            Text(channel.name.isEmpty ? "Kanal \(channel.id)" : channel.name)
                .fontWeight(isOwnChannel ? .semibold : .regular)
            Spacer()
            if userCount > 0 {
                Text("\(userCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Tippen, um in diesen Kanal zu wechseln")
    }
}

private struct UserRow: View {
    let user: User
    let depth: Int
    let isSelf: Bool

    var body: some View {
        HStack {
            Image(systemName: user.isTalking ? "waveform.circle.fill" : "person.circle")
                .foregroundStyle(user.isTalking ? .green : .secondary)
                .symbolEffect(.pulse, isActive: user.isTalking)
            Text(user.name)
                .fontWeight(isSelf ? .semibold : .regular)
            Spacer()
            if user.isSelfDeafened || user.isDeafened {
                Image(systemName: "speaker.slash").foregroundStyle(.secondary)
            } else if user.isSelfMuted || user.isMuted || user.isSuppressed {
                Image(systemName: "mic.slash").foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
        .accessibilityLabel("\(user.name)\(user.isTalking ? ", spricht" : "")")
    }
}
