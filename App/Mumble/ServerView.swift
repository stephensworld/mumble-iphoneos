// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Kanalbaum mit Benutzern; Tippen auf einen Kanal wechselt hinein.
struct ServerView: View {
    @Environment(AppModel.self) private var model
    @State private var showSettings = false
    @State private var showChat = false
    @State private var chatTarget: TextMessageTarget?
    @State private var infoChannel: ChannelSelection?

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
                                .contextMenu {
                                    Button { model.join(channel) } label: {
                                        Label("Betreten", systemImage: "arrow.right.circle")
                                    }
                                    Button { infoChannel = ChannelSelection(id: channel.id) } label: {
                                        Label("Beschreibung und Infos", systemImage: "info.circle")
                                    }
                                    Button { openChat(.channel(channel.id)) } label: {
                                        Label("Nachricht an Kanal", systemImage: "text.bubble")
                                    }
                                }
                                .swipeActions(edge: .trailing) {
                                    Button { infoChannel = ChannelSelection(id: channel.id) } label: {
                                        Label("Infos", systemImage: "info.circle")
                                    }
                                    .tint(.blue)
                                }
                        case .user(let user, let depth):
                            let isSelf = user.session == model.server.ownSession
                            UserRow(user: user, depth: depth, isSelf: isSelf)
                                .contextMenu {
                                    if isSelf {
                                        if !user.isRegistered {
                                            Button { model.registerSelf() } label: {
                                                Label("Registrieren", systemImage: "person.badge.key")
                                            }
                                        }
                                    } else {
                                        Button { openChat(.users([user.session])) } label: {
                                            Label("Private Nachricht", systemImage: "envelope")
                                        }
                                    }
                                }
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
        .navigationTitle(model.server.rootChannel?.name ?? model.serverName ?? "Verbinde …")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Trennen", role: .destructive) { model.disconnect() }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { openChat(nil) } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .overlay(alignment: .topTrailing) {
                            if model.unreadCount > 0 {
                                Text("\(min(model.unreadCount, 99))")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .background(Capsule().fill(.red))
                                    .offset(x: 10, y: -8)
                            }
                        }
                }
                .accessibilityLabel("Nachrichten")
                .accessibilityValue(model.unreadCount > 0 ? "\(model.unreadCount) ungelesen" : "")
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Einstellungen")
            }
        }
        .navigationDestination(isPresented: $showChat) { ChatView(target: chatTarget) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(item: $infoChannel) { selection in ChannelInfoView(channelID: selection.id) }
    }

    private func openChat(_ target: TextMessageTarget?) {
        chatTarget = target
        showChat = true
    }

    /// Kanal für das Info-Blatt.
    struct ChannelSelection: Identifiable {
        let id: UInt32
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
            if let reconnect = model.reconnectStatus {
                ReconnectRow(status: reconnect)
            }
            if model.isAudioSuspended {
                HStack {
                    Label("Audio angehalten", systemImage: "speaker.slash")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Fortsetzen") { model.resumeAudio() }
                        .buttonStyle(.bordered)
                }
                .font(.subheadline)
            }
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
            if let own = model.server.ownUser {
                Text("\(own.name)" + (own.isRegistered ? " (registriert)" : "")
                     + (model.clientCertificateName.map { ", Zertifikat \($0)" } ?? ", ohne Zertifikat"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let fingerprint = model.certificateFingerprint {
                Text("Server SHA-256: \(fingerprint)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
    }

    private var stateText: String {
        if model.reconnectStatus != nil, model.connectionState != .connected {
            return "Verbindung verloren"
        }
        return switch model.connectionState {
        case .idle: "Bereit"
        case .connecting: "Verbinde …"
        case .synchronizing: "Anmeldung …"
        case .connected: "Verbunden"
        case .disconnected(let reason): "Getrennt" + (reason.map { ": \($0)" } ?? "")
        }
    }

    private var stateIcon: String {
        if model.reconnectStatus != nil { return "arrow.triangle.2.circlepath" }
        return switch model.connectionState {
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
            if channel.description?.isEmpty == false || channel.descriptionHash != nil {
                Image(systemName: "text.alignleft")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("mit Beschreibung")
            }
            Spacer()
            if userCount > 0 {
                Text("\(userCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Tippen, um in diesen Kanal zu wechseln; lange drücken für Beschreibung und Nachricht")
    }
}

private struct UserRow: View {
    let user: User
    let depth: Int
    let isSelf: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: user.isTalking ? "waveform.circle.fill" : "person.circle")
                .foregroundStyle(user.isTalking ? .green : .secondary)
                .symbolEffect(.pulse, isActive: user.isTalking)
            Text(user.name)
                .fontWeight(isSelf ? .semibold : .regular)
            if user.isRegistered {
                Image(systemName: "checkmark.seal")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ForEach(Self.badges(for: user), id: \.symbol) { badge in
                Image(systemName: badge.symbol)
                    .foregroundStyle(badge.color)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([user.name] + Self.badges(for: user).map(\.label)
                             + (user.isTalking ? ["spricht"] : []) + (user.isRegistered ? ["registriert"] : []))
            .joined(separator: ", "))
    }

    struct Badge {
        let symbol: String
        let color: Color
        let label: String
    }

    /// Symbole wie im Desktop-Client: vom Server stumm/taub rot, selbst
    /// stumm/taub grau, unterdrückt orange.
    static func badges(for user: User) -> [Badge] {
        var badges: [Badge] = []
        if user.isPrioritySpeaker { badges.append(Badge(symbol: "megaphone", color: .blue, label: "Vorrangsprecher")) }
        if user.isRecording { badges.append(Badge(symbol: "record.circle", color: .red, label: "nimmt auf")) }
        if user.isDeafened {
            badges.append(Badge(symbol: "speaker.slash.fill", color: .red, label: "vom Server taub"))
        } else if user.isSelfDeafened {
            badges.append(Badge(symbol: "speaker.slash", color: .secondary, label: "taub"))
        }
        if user.isMuted {
            badges.append(Badge(symbol: "mic.slash.fill", color: .red, label: "vom Server stumm"))
        } else if user.isSuppressed {
            badges.append(Badge(symbol: "mic.slash.fill", color: .orange, label: "unterdrückt"))
        } else if user.isSelfMuted && !user.isSelfDeafened {
            badges.append(Badge(symbol: "mic.slash", color: .secondary, label: "stumm"))
        }
        if user.comment != nil || user.commentHash != nil {
            badges.append(Badge(symbol: "text.bubble", color: .secondary, label: "mit Kommentar"))
        }
        return badges
    }
}

/// Wiederverbinden: Grund, Versuch, Wartezeit, Netz.
private struct ReconnectRow: View {
    @Environment(AppModel.self) private var model
    let status: AppModel.ReconnectStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let reason = status.reason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                if status.isWaitingForNetwork {
                    Label("Warte auf Netz …", systemImage: "wifi.slash")
                } else if let date = status.retryDate {
                    Label {
                        Text("Versuch \(status.attempt) in \(date, style: .timer)")
                    } icon: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                } else {
                    Label("Versuch \(status.attempt) läuft …", systemImage: "arrow.triangle.2.circlepath")
                }
                Spacer()
                if status.retryDate != nil {
                    Button("Jetzt") { model.reconnectNow() }
                        .buttonStyle(.bordered)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.orange)
            if let path = model.networkPath {
                Text("Netz: \(path.summary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
