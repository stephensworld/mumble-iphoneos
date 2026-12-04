// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Chat history of the connection with an input line. Without another
/// choice, a message goes to the own channel.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    /// Selected recipient; `nil` means: own channel.
    @State private var target: TextMessageTarget?
    @FocusState private var inputFocused: Bool

    init(target: TextMessageTarget? = nil) {
        _target = State(initialValue: target)
    }

    private var effectiveTarget: TextMessageTarget {
        target ?? .channel(model.server.ownUser?.channelID ?? Channel.rootID)
    }

    var body: some View {
        ScrollViewReader { proxy in
            List(model.messages) { message in
                MessageBubble(message: message)
                    .listRowSeparator(.hidden)
                    .id(message.id)
            }
            .listStyle(.plain)
            .overlay {
                if model.messages.isEmpty {
                    ContentUnavailableView("No Messages Yet", systemImage: "bubble.left.and.bubble.right")
                }
            }
            .onChange(of: model.messages.last?.id) {
                if let last = model.messages.last?.id {
                    withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
            .onAppear {
                if let last = model.messages.last?.id { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom) { inputBar }
        .navigationTitle("Messages")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.isChatVisible = true }
        .onDisappear { model.isChatVisible = false }
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu {
                Button { target = nil } label: { Label("Own Channel", systemImage: "bubble.left.and.bubble.right") }
                if let channel = model.server.ownUser?.channelID {
                    Button { target = .tree(channel) } label: {
                        Label("Own Channel with Subchannels", systemImage: "list.bullet.indent")
                    }
                }
                Section("Private") {
                    ForEach(otherUsers) { user in
                        Button(user.name) { target = .users([user.session]) }
                    }
                }
            } label: {
                Label("To: \(targetDescription)", systemImage: "chevron.up.chevron.down")
                    .font(.caption)
            }
            HStack(alignment: .bottom) {
                TextField("Message", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.title)
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || model.connectionState != .connected)
                .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var otherUsers: [User] {
        model.server.users.values
            .filter { $0.session != model.server.ownSession }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var targetDescription: String {
        switch effectiveTarget {
        case .channel(let id):
            let name = channelName(id)
            return target == nil ? String(localized: "own channel (\(name))") : name
        case .tree(let id):
            return String(localized: "\(channelName(id)) with subchannels")
        case .users(let sessions):
            return sessions.compactMap { model.server.users[$0]?.name }.joined(separator: ", ")
        }
    }

    private func channelName(_ id: UInt32) -> String {
        model.server.channels[id]?.name ?? String(localized: "Channel \(Int(id))")
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // The private recipient has left the server: back to the channel.
        if case .users(let sessions) = effectiveTarget, sessions.allSatisfy({ model.server.users[$0] == nil }) {
            target = nil
            return
        }
        model.sendText(text, to: effectiveTarget)
        draft = ""
    }
}

private struct MessageBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            if message.isOwn { Spacer(minLength: 40) }
            VStack(alignment: message.isOwn ? .trailing : .leading, spacing: 2) {
                Text(header)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(verbatim: message.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 14).fill(background))
                    .foregroundStyle(message.isOwn ? Color.white : Color.primary)
            }
            if !message.isOwn { Spacer(minLength: 40) }
        }
        .accessibilityElement(children: .combine)
    }

    private var background: Color {
        if message.isOwn { return .accentColor }
        switch message.kind {
        case .privateMessage: return .purple.opacity(0.2)
        case .server: return .orange.opacity(0.2)
        default: return Color.secondary.opacity(0.15)
        }
    }

    private var header: String {
        let time = message.date.formatted(date: .omitted, time: .shortened)
        let sender = message.isOwn ? String(localized: "Me") : message.senderName
        let from = "\(time) · \(sender)"
        switch message.kind {
        case .channel:
            guard let name = message.targetName else { return from }
            return String(localized: "\(from) in \(name)")
        case .tree:
            guard let name = message.targetName else { return from }
            return String(localized: "\(from) in \(name) (with subchannels)")
        case .privateMessage:
            return message.isOwn ? String(localized: "\(from) privately to \(message.targetName ?? "?")")
                : String(localized: "\(from) privately")
        case .server:
            return from
        }
    }
}
