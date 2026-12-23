// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftData
import SwiftUI

/// Channel tree with users; tapping a channel moves into it.
struct ServerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @State private var showSettings = false
    @State private var showChat = false
    @State private var chatTarget: TextMessageTarget?
    @State private var infoChannel: ChannelSelection?
    @State private var moveCandidate: UserSelection?
    @State private var dropTarget: UInt32?

    var body: some View {
        List {
            Section {
                StatusRow()
            }
            if let tree = model.server.tree() {
                Section("Channels") {
                    ForEach(Self.rows(for: tree)) { row in
                        switch row.kind {
                        case .channel(let channel, let depth, let count):
                            ChannelRow(channel: channel, depth: depth, userCount: count,
                                       isOwnChannel: channel.id == model.server.ownUser?.channelID)
                                .contentShape(Rectangle())
                                .onTapGesture { model.join(channel) }
                                .dropDestination(for: String.self) { items, _ in
                                    dropTarget = nil
                                    let sessions = items.compactMap(UserDrag.session(from:))
                                    for session in sessions { model.move(session, to: channel.id) }
                                    return !sessions.isEmpty
                                } isTargeted: { targeted in
                                    if targeted { dropTarget = channel.id } else if dropTarget == channel.id { dropTarget = nil }
                                }
                                .listRowBackground(dropTarget == channel.id ? Color.accentColor.opacity(0.2) : nil)
                                .contextMenu {
                                    Button { model.join(channel) } label: {
                                        Label("Enter", systemImage: "arrow.right.circle")
                                    }
                                    Button { infoChannel = ChannelSelection(id: channel.id) } label: {
                                        Label("Description and Info", systemImage: "info.circle")
                                    }
                                    Button { openChat(.channel(channel.id)) } label: {
                                        Label("Message to Channel", systemImage: "text.bubble")
                                    }
                                }
                                .swipeActions(edge: .trailing) {
                                    Button { infoChannel = ChannelSelection(id: channel.id) } label: {
                                        Label("Info", systemImage: "info.circle")
                                    }
                                    .tint(.blue)
                                }
                        case .user(let user, let depth):
                            let isSelf = user.session == model.server.ownSession
                            let inOwnChannel = user.channelID == model.server.ownUser?.channelID
                            let mayMove = model.mayMoveOthers(user.session)
                            UserRow(user: user, depth: depth, isSelf: isSelf)
                                .contentShape(Rectangle())
                                .draggable(UserDrag.payload(for: user.session)) {
                                    Label(user.name, systemImage: "person.circle")
                                        .padding(8)
                                        .background(.regularMaterial, in: Capsule())
                                }
                                .accessibilityActions {
                                    if !isSelf && mayMove {
                                        Button("Move to…") { moveCandidate = UserSelection(id: user.session, name: user.name) }
                                        if !inOwnChannel {
                                            Button("Move to My Channel") { model.moveToOwnChannel(user.session) }
                                        }
                                    }
                                }
                                .contextMenu {
                                    if isSelf {
                                        if !user.isRegistered {
                                            Button { model.registerSelf() } label: {
                                                Label("Register", systemImage: "person.badge.key")
                                            }
                                        }
                                    } else {
                                        Button { openChat(.users([user.session])) } label: {
                                            Label("Private Message", systemImage: "envelope")
                                        }
                                        Button { moveCandidate = UserSelection(id: user.session, name: user.name) } label: {
                                            Label("Move to…", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                                        }
                                        .disabled(!mayMove)
                                        Button { model.moveToOwnChannel(user.session) } label: {
                                            Label("Move to My Channel", systemImage: "person.crop.circle.badge.plus")
                                        }
                                        .disabled(!mayMove || inOwnChannel)
                                    }
                                }
                        }
                    }
                }
            } else {
                Section {
                    HStack {
                        ProgressView()
                        Text("Waiting for channel list…")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if model.connectionState == .connected { TransmitPanel() }
        }
        .navigationTitle(model.server.rootChannel?.name ?? model.serverName ?? String(localized: "Connecting…"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Disconnect", role: .destructive) { model.disconnect() }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { openChat(nil) } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .overlay(alignment: .topTrailing) {
                            if model.unreadCount > 0 {
                                Text(verbatim: "\(min(model.unreadCount, 99))")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4)
                                    .background(Capsule().fill(.red))
                                    .offset(x: 10, y: -8)
                            }
                        }
                }
                .accessibilityLabel("Messages")
                .accessibilityValue(model.unreadCount > 0 ? Text("\(model.unreadCount) unread") : Text(verbatim: ""))
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
            }
        }
        .navigationDestination(isPresented: $showChat) { ChatView(target: chatTarget) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(item: $infoChannel) { selection in ChannelInfoView(channelID: selection.id) }
        .sheet(item: $moveCandidate) { selection in MoveUserView(session: selection.id, name: selection.name) }
        // The session numbers of the old connection are no longer valid.
        .onChange(of: model.connectionGeneration) { moveCandidate = nil }
        .alert("Cannot Move",
               isPresented: Binding(get: { model.moveError != nil }, set: { if !$0 { model.moveError = nil } })) {
            Button("OK", role: .cancel) { model.moveError = nil }
        } message: {
            Text(model.moveError ?? "")
        }
        .alert(registrationTitle,
               isPresented: Binding(get: { model.registrationOutcome != nil },
                                    set: { if !$0 { model.registrationOutcome = nil } })) {
            if model.registrationOutcome == .needsCertificate {
                Button("Create Certificate and Reconnect") {
                    model.registrationOutcome = nil
                    model.createCertificateAndReconnect(attach: attachCertificate)
                }
                Button("Certificate Settings") {
                    model.registrationOutcome = nil
                    showSettings = true
                }
                Button("Cancel", role: .cancel) { model.registrationOutcome = nil }
            } else {
                Button("OK", role: .cancel) { model.registrationOutcome = nil }
            }
        } message: {
            Text(registrationMessage)
        }
        .task(id: PermissionRequest(channels: userChannelIDs, generation: model.permissionsGeneration)) {
            // Permissions for moving others are checked in their current
            // channel; asked again after a reconnect or a flush.
            for id in userChannelIDs { model.requestPermissions(in: id) }
        }
    }

    private var registrationTitle: String {
        switch model.registrationOutcome {
        case .needsCertificate: String(localized: "Certificate Required")
        case .registered: String(localized: "Registered")
        case .denied, nil: String(localized: "Registration Failed")
        }
    }

    private var registrationMessage: String {
        switch model.registrationOutcome {
        case .needsCertificate:
            String(localized: "The server only registers users who connect with a client certificate. You are connected without one. Create a certificate for this server and reconnect, then register again.")
        case .registered:
            String(localized: "You are now registered on this server. Keep a backup of your certificate: the server recognizes you by it.")
        case .denied(let reason):
            reason
        case nil:
            ""
        }
    }

    /// Stores a newly created certificate with the server entry that is
    /// connected.
    private func attachCertificate(_ favorite: ServerFavorite, _ hash: String) {
        let entries = (try? context.fetch(FetchDescriptor<FavoriteServer>())) ?? []
        let key = favorite.normalized()
        for entry in entries {
            let value = entry.value.normalized()
            if value.host == key.host, value.port == key.port, value.username == key.username {
                entry.certificateHash = hash
            }
        }
        try? context.save()
    }

    private func openChat(_ target: TextMessageTarget?) {
        chatTarget = target
        showChat = true
    }

    /// Channel for the info sheet.
    struct ChannelSelection: Identifiable {
        let id: UInt32
    }

    /// Channels whose permissions are needed, and their validity.
    struct PermissionRequest: Equatable {
        let channels: [UInt32]
        let generation: Int
    }

    /// User for the move sheet.
    struct UserSelection: Identifiable {
        let id: UInt32
        let name: String
    }

    /// Channels with other users in them.
    private var userChannelIDs: [UInt32] {
        Set(model.server.users.values.filter { $0.session != model.server.ownSession }.map(\.channelID)).sorted()
    }

    // MARK: Tree as a flat list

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

/// Connection and voice status.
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
                    Label("Audio Paused", systemImage: "speaker.slash")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Resume") { model.resumeAudio() }
                        .buttonStyle(.bordered)
                }
                .font(.subheadline)
            }
            if let status = model.voiceStatus {
                Text(voiceText(status))
                    .font(.subheadline)
                Text(packetText(status))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.connectionState == .connected {
                // Always there while connected, so that the card keeps its
                // height when someone starts or stops talking.
                let talking = model.server.talkingUsers.map(\.name)
                Label(talking.isEmpty ? " " : talking.joined(separator: ", "), systemImage: "waveform")
                    .foregroundStyle(.green)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .opacity(talking.isEmpty ? 0 : 1)
                    .accessibilityHidden(talking.isEmpty)
                    .transaction { $0.animation = nil }
            }
            if model.isCreatingCertificate {
                Label("Creating certificate…", systemImage: "person.badge.key")
                    .font(.subheadline)
            }
            if let error = model.audioError {
                Text("Audio: \(error)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let own = model.server.ownUser {
                Text(identityText(own))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let fingerprint = model.certificateFingerprint {
                Text(verbatim: "Server SHA-256: \(fingerprint)")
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
            return String(localized: "Connection lost")
        }
        return switch model.connectionState {
        case .idle: String(localized: "Ready")
        case .connecting: String(localized: "Connecting…")
        case .synchronizing: String(localized: "Logging in…")
        case .connected: String(localized: "Connected")
        case .disconnected(let reason):
            reason.map { String(localized: "Disconnected: \($0)") } ?? String(localized: "Disconnected")
        }
    }

    private func voiceText(_ status: VoiceStatus) -> String {
        let path = AppModel.describe(status.path)
        guard let ping = status.udpPingMilliseconds else { return String(localized: "Voice: \(path)") }
        return String(localized: "Voice: \(path), ping \(String(format: "%.0f", ping)) ms")
    }

    private func packetText(_ status: VoiceStatus) -> String {
        let lost = Int(status.local.lost), late = Int(status.local.late)
        return String(localized: "Packets UDP \(status.udpPacketsReceived), tunnel \(status.tunnelPacketsReceived), lost \(lost), late \(late)")
    }

    private func identityText(_ own: User) -> String {
        let name = own.isRegistered ? String(localized: "\(own.name) (registered)") : own.name
        guard let certificate = model.clientCertificateName else {
            return String(localized: "\(name), no certificate")
        }
        return String(localized: "\(name), certificate \(certificate)")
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
            Text(channel.name.isEmpty ? String(localized: "Channel \(Int(channel.id))") : channel.name)
                .fontWeight(isOwnChannel ? .semibold : .regular)
            if channel.description?.isEmpty == false || channel.descriptionHash != nil {
                Image(systemName: "text.alignleft")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Has description")
            }
            Spacer()
            if userCount > 0 {
                Text(verbatim: "\(userCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.leading, CGFloat(depth) * 16)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Tap to move to this channel; touch and hold for description and message")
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
                             + (user.isTalking ? [String(localized: "talking")] : [])
                             + (user.isRegistered ? [String(localized: "registered")] : []))
            .joined(separator: ", "))
    }

    struct Badge {
        let symbol: String
        let color: Color
        let label: String
    }

    /// Symbols as in the desktop client: muted/deafened by the server red,
    /// self-muted/deafened gray, suppressed orange.
    static func badges(for user: User) -> [Badge] {
        var badges: [Badge] = []
        if user.isPrioritySpeaker { badges.append(Badge(symbol: "megaphone", color: .blue, label: String(localized: "priority speaker"))) }
        if user.isRecording { badges.append(Badge(symbol: "record.circle", color: .red, label: String(localized: "recording"))) }
        if user.isDeafened {
            badges.append(Badge(symbol: "speaker.slash.fill", color: .red, label: String(localized: "deafened by the server")))
        } else if user.isSelfDeafened {
            badges.append(Badge(symbol: "speaker.slash", color: .secondary, label: String(localized: "deafened")))
        }
        if user.isMuted {
            badges.append(Badge(symbol: "mic.slash.fill", color: .red, label: String(localized: "muted by the server")))
        } else if user.isSuppressed {
            badges.append(Badge(symbol: "mic.slash.fill", color: .orange, label: String(localized: "suppressed")))
        } else if user.isSelfMuted && !user.isSelfDeafened {
            badges.append(Badge(symbol: "mic.slash", color: .secondary, label: String(localized: "muted")))
        }
        if user.comment != nil || user.commentHash != nil {
            badges.append(Badge(symbol: "text.bubble", color: .secondary, label: String(localized: "has comment")))
        }
        return badges
    }
}

/// Reconnecting: reason, attempt, waiting time, network.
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
                    Label("Waiting for network…", systemImage: "wifi.slash")
                } else if let date = status.retryDate {
                    Label {
                        Text("Attempt \(status.attempt) in \(date, style: .timer)")
                    } icon: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                } else {
                    Label("Attempt \(status.attempt) in progress…", systemImage: "arrow.triangle.2.circlepath")
                }
                Spacer()
                if status.retryDate != nil {
                    Button("Now") { model.reconnectNow() }
                        .buttonStyle(.bordered)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.orange)
            if let path = model.networkPath {
                Text("Network: \(path.summary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
