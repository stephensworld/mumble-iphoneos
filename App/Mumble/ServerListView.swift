// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftData
import SwiftUI

/// Gespeicherte Server mit Erreichbarkeit; Tippen verbindet.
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
                    Text("Letzte Trennung")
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
                            Label("Löschen", systemImage: "trash")
                        }
                        Button { editing = .existing(favorite) } label: {
                            Label("Bearbeiten", systemImage: "pencil")
                        }
                        .tint(.orange)
                    }
                    .contextMenu {
                        Button { connect(favorite) } label: { Label("Verbinden", systemImage: "play.fill") }
                        Button { editing = .existing(favorite) } label: { Label("Bearbeiten", systemImage: "pencil") }
                        Button(role: .destructive) { deleteCandidate = favorite } label: {
                            Label("Löschen", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                if !favorites.isEmpty {
                    Text("Tippen verbindet. Zum Bearbeiten nach links wischen oder lange drücken.")
                }
            }
        }
        .overlay {
            if favorites.isEmpty {
                ContentUnavailableView {
                    Label("Keine Server", systemImage: "server.rack")
                } description: {
                    Text("Lege einen Server mit Adresse und Benutzernamen an.")
                } actions: {
                    Button("Server hinzufügen") { editing = .new(ServerFavorite()) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .refreshable { await pings.refresh(favorites.map(\.address)) }
        .navigationTitle("Server")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Einstellungen")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { editing = .new(ServerFavorite()) } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Server hinzufügen")
            }
        }
        .sheet(item: $editing) { target in
            ServerEditView(target: target)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .confirmationDialog(
            "Server löschen?",
            isPresented: Binding(get: { deleteCandidate != nil }, set: { if !$0 { deleteCandidate = nil } }),
            titleVisibility: .visible,
            presenting: deleteCandidate
        ) { favorite in
            Button("„\(favorite.displayName)“ löschen", role: .destructive) { delete(favorite) }
        }
        .task(id: favorites.map(\.address)) {
            // Erreichbarkeit alle 15 Sekunden, solange die Liste sichtbar ist.
            let addresses = favorites.map(\.address)
            while !Task.isCancelled {
                await pings.refresh(addresses)
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .onAppear(perform: migrateTestAppEntry)
        // initial: Beim Kaltstart über einen Link ist er schon gesetzt,
        // bevor die Liste erscheint.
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

    /// Übernimmt die Eingaben der früheren Test-App einmalig als Eintrag.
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

/// Neuer Eintrag (mit Vorgaben) oder vorhandener Eintrag zum Bearbeiten.
enum ServerEditTarget: Identifiable {
    case new(ServerFavorite)
    case existing(FavoriteServer)

    var id: String {
        switch self {
        case .new: "neu"
        case .existing(let favorite): favorite.id.uuidString
        }
    }
}

/// Zeile mit Name, Adresse, Benutzer und Ping-Ergebnis.
private struct ServerRow: View {
    let favorite: FavoriteServer
    let ping: ServerPingModel.Result?

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(favorite.displayName)
                    .font(.headline)
                Text("\(favorite.username) @ \(favorite.address.description)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if case .reachable(let info) = ping {
                    Text("Mumble \(info.version.description) · \(info.userCount)/\(info.maxUserCount) Benutzer · "
                         + "\(info.maxBandwidthPerUser / 1_000) kbit/s")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            PingBadge(ping: ping)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Tippen, um zu verbinden")
    }
}

private struct PingBadge: View {
    let ping: ServerPingModel.Result?

    var body: some View {
        switch ping {
        case .reachable(let info):
            let ms = info.latencyMilliseconds
            Text(String(format: "%.0f ms", ms))
                .font(.caption.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(color(for: ms).opacity(0.2)))
                .foregroundStyle(color(for: ms))
        case .unreachable:
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.secondary)
                .accessibilityLabel("nicht erreichbar")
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

/// Ping-Ergebnisse pro Adresse.
@MainActor
@Observable
final class ServerPingModel {
    enum Result: Equatable {
        case reachable(ServerPingInfo)
        case unreachable
    }

    private(set) var results: [ServerAddress: Result] = [:]

    /// Pingt alle Adressen gleichzeitig; Ergebnisse erscheinen einzeln.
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
