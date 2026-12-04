// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftData
import SwiftUI

/// Stored servers with reachability; tapping connects.
struct ServerListView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.modelContext) private var context
    @Query private var storedFavorites: [FavoriteServer]
    @State private var pings = ServerPingModel()
    @State private var editing: ServerEditTarget?
    @State private var showSettings = false
    @State private var deleteCandidate: FavoriteServer?

    private var favorites: [FavoriteServer] {
        storedFavorites.sorted { lhs, rhs in
            lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    var body: some View {
        List {
            if let reason = model.lastDisconnectReason {
                Section {
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                } header: {
                    Text("Last Disconnect")
                }
            }
            Section {
                ForEach(favorites) { favorite in
                    Button {
                        connect(favorite)
                    } label: {
                        ServerRow(favorite: favorite, ping: pings.results[favorite.address])
                    }
                    .foregroundStyle(.primary)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { deleteCandidate = favorite } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button { editing = .existing(favorite) } label: {
                            Label("Edit", systemImage: "pencil")
                        }
                        .tint(.orange)
                    }
                    .contextMenu {
                        Button { connect(favorite) } label: { Label("Connect", systemImage: "play.fill") }
                        Button { editing = .existing(favorite) } label: { Label("Edit", systemImage: "pencil") }
                        Button(role: .destructive) { deleteCandidate = favorite } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                if !favorites.isEmpty {
                    Text("Tap to connect. Swipe left or touch and hold to edit.")
                }
            }
        }
        .overlay {
            if favorites.isEmpty {
                ContentUnavailableView {
                    Label("No Servers", systemImage: "server.rack")
                } description: {
                    Text("Add a server with its address and your user name.")
                } actions: {
                    Button("Add Server") { editing = .new(ServerFavorite()) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .refreshable { await pings.refresh(favorites.map(\.address)) }
        .navigationTitle("Server")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { editing = .new(ServerFavorite()) } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add Server")
            }
        }
        .sheet(item: $editing) { target in
            ServerEditView(target: target)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .confirmationDialog(
            "Delete Server?",
            isPresented: Binding(get: { deleteCandidate != nil }, set: { if !$0 { deleteCandidate = nil } }),
            titleVisibility: .visible,
            presenting: deleteCandidate
        ) { favorite in
            Button("Delete “\(favorite.displayName)”", role: .destructive) { delete(favorite) }
        }
        .task(id: favorites.map(\.address)) {
            // Reachability every 15 seconds while the list is visible.
            let addresses = favorites.map(\.address)
            while !Task.isCancelled {
                await pings.refresh(addresses)
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .onAppear(perform: migrateTestAppEntry)
        // initial: on a cold start via a link, it is already set
        // before the list appears.
        .onChange(of: model.incomingLink, initial: true) {
            if let link = model.incomingLink {
                editing = .new(ServerFavorite(url: link))
                model.incomingLink = nil
            }
        }
    }

    private func connect(_ favorite: FavoriteServer) {
        favorite.lastConnectedAt = .now
        model.connect(to: favorite.value, password: favorite.loadPassword())
    }

    private func delete(_ favorite: FavoriteServer) {
        try? favorite.storePassword(nil)
        context.delete(favorite)
        deleteCandidate = nil
    }

    /// Takes over the input of the former test app once as an entry.
    private func migrateTestAppEntry() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "migratedTestAppEntry") else { return }
        defaults.set(true, forKey: "migratedTestAppEntry")
        guard storedFavorites.isEmpty, let host = defaults.string(forKey: "host"), !host.isEmpty else { return }
        let favorite = ServerFavorite(host: host, port: UInt16(defaults.string(forKey: "port") ?? "") ?? ServerAddress.defaultPort,
                                      username: defaults.string(forKey: "username") ?? "")
        guard favorite.isValid else { return }
        context.insert(FavoriteServer(favorite))
    }
}

/// New entry (with presets) or existing entry for editing.
enum ServerEditTarget: Identifiable {
    case new(ServerFavorite)
    case existing(FavoriteServer)

    var id: String {
        switch self {
        case .new: "new"
        case .existing(let favorite): favorite.id.uuidString
        }
    }
}

/// Row with name, address, user and ping result.
private struct ServerRow: View {
    let favorite: FavoriteServer
    let ping: ServerPingModel.Result?

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(favorite.displayName)
                    .font(.headline)
                Text(verbatim: "\(favorite.username) @ \(favorite.address.description)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if case .reachable(let info) = ping {
                    let users = Int(info.userCount), maxUsers = Int(info.maxUserCount)
                    let kbps = Int(info.maxBandwidthPerUser / 1_000)
                    Text("Mumble \(info.version.description) · \(users)/\(maxUsers) users · \(kbps) kbit/s")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            PingBadge(ping: ping)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Tap to connect")
    }
}

private struct PingBadge: View {
    let ping: ServerPingModel.Result?

    var body: some View {
        switch ping {
        case .reachable(let info):
            let ms = info.latencyMilliseconds
            Text(verbatim: String(format: "%.0f ms", ms))
                .font(.caption.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(color(for: ms).opacity(0.2)))
                .foregroundStyle(color(for: ms))
        case .unreachable:
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Not reachable")
        case nil:
            ProgressView()
        }
    }

    private func color(for milliseconds: Double) -> Color {
        switch milliseconds {
        case ..<100: .green
        case ..<250: .orange
        default: .red
        }
    }
}

/// Ping results per address.
@MainActor
@Observable
final class ServerPingModel {
    enum Result: Equatable {
        case reachable(ServerPingInfo)
        case unreachable
    }

    private(set) var results: [ServerAddress: Result] = [:]

    /// Pings all addresses at the same time; results appear one by one.
    func refresh(_ addresses: [ServerAddress]) async {
        await withTaskGroup(of: (ServerAddress, ServerPingInfo?).self) { group in
            for address in Set(addresses) {
                group.addTask {
                    let info = try? await ServerPinger.ping(host: address.host, port: address.port)
                    return (address, info)
                }
            }
            for await (address, info) in group {
                results[address] = info.map(Result.reachable) ?? .unreachable
            }
        }
    }
}
