// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftData
import SwiftUI

/// Anlegen oder Bearbeiten eines Servers der Liste.
struct ServerEditView: View {
    let target: ServerEditTarget

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var model

    @State private var draft: ServerFavorite
    @State private var portText: String
    @State private var password: String
    @State private var tokensText: String
    @State private var identities: [StoredIdentity] = []
    @State private var saveError: String?

    init(target: ServerEditTarget) {
        self.target = target
        let favorite: ServerFavorite
        let password: String
        switch target {
        case .new(let preset):
            favorite = preset
            password = ""
        case .existing(let stored):
            favorite = stored.value
            password = stored.loadPassword() ?? ""
        }
        _draft = State(initialValue: favorite)
        _portText = State(initialValue: String(favorite.port))
        _password = State(initialValue: password)
        _tokensText = State(initialValue: favorite.accessTokens.joined(separator: "\n"))
    }

    private var isNew: Bool {
        if case .new = target { return true }
        return false
    }

    /// Eingaben als Eintrag.
    private var edited: ServerFavorite {
        var favorite = draft
        favorite.port = UInt16(portText.trimmingCharacters(in: .whitespaces)) ?? 0
        favorite.accessTokens = tokensText.split(whereSeparator: \.isNewline).map(String.init)
        return favorite.normalized()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (optional)", text: $draft.name)
                    TextField("Adresse", text: $draft.host, prompt: Text("mumble.example.org"))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Port", text: $portText, prompt: Text("64738"))
                        .keyboardType(.numberPad)
                } header: {
                    Text("Server")
                }

                Section {
                    TextField("Benutzername", text: $draft.username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Passwort (optional)", text: $password)
                        .textContentType(.password)
                } header: {
                    Text("Anmeldung")
                } footer: {
                    Text("Das Passwort wird im Schlüsselbund gespeichert. Registrierte Benutzer melden sich über ihr Zertifikat an und brauchen meist keins.")
                }

                Section {
                    Picker("Zertifikat", selection: $draft.certificateHash) {
                        Text(defaultCertificateLabel).tag(String?.none)
                        ForEach(identities) { identity in
                            Text(identity.info.displayName).tag(Optional(identity.id))
                        }
                    }
                } header: {
                    Text("Client-Zertifikat")
                } footer: {
                    Text("Mit einem Zertifikat erkennt der Server dich als registrierten Benutzer wieder. Zertifikate verwaltest du in den Einstellungen.")
                }

                Section {
                    TextField("Ein Token pro Zeile", text: $tokensText, axis: .vertical)
                        .lineLimit(1...5)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Zugriffstoken")
                } footer: {
                    Text("Für Kanäle, die mit einem Token geschützt sind.")
                }

                if let error = visibleError {
                    Section {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(isNew ? "Neuer Server" : "Server bearbeiten")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Abbrechen") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Sichern") { save() }
                        .disabled(!edited.isValid)
                }
            }
            .task {
                do {
                    identities = try IdentityKeychain.all()
                } catch {
                    model.log.add("Zertifikate nicht lesbar: \(error)")
                }
                // Gelöschtes Zertifikat: auf Standard zurückfallen.
                if let hash = draft.certificateHash, !identities.contains(where: { $0.id == hash }) {
                    draft.certificateHash = nil
                }
            }
        }
    }

    /// Fehler erst zeigen, wenn schon etwas eingegeben ist.
    private var visibleError: String? {
        if draft.host.isEmpty && draft.username.isEmpty { return saveError }
        return edited.validationError ?? saveError
    }

    private var defaultCertificateLabel: String {
        guard let hash = AppSettings.defaultCertificateHash else { return "Ohne Zertifikat" }
        let name = identities.first { $0.id == hash }?.info.displayName
        return "Standard" + (name.map { " (\($0))" } ?? "")
    }

    private func save() {
        let favorite = edited
        guard favorite.isValid else { return }
        let stored: FavoriteServer
        switch target {
        case .new:
            stored = FavoriteServer(favorite)
            context.insert(stored)
        case .existing(let existing):
            existing.update(from: favorite)
            stored = existing
        }
        do {
            try stored.storePassword(password)
            try context.save()
            dismiss()
        } catch {
            saveError = "Speichern fehlgeschlagen: \(error.localizedDescription)"
        }
    }
}
