// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftData
import SwiftUI

/// Adding or editing a server of the list.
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

    /// The input as an entry.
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
                    TextField("Name (Optional)", text: $draft.name)
                    TextField("Address", text: $draft.host, prompt: Text(verbatim: "mumble.example.org"))
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Port", text: $portText, prompt: Text(verbatim: "64738"))
                        .keyboardType(.numberPad)
                } header: {
                    Text("Server")
                }

                Section {
                    TextField("User Name", text: $draft.username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password (Optional)", text: $password)
                        .textContentType(.password)
                } header: {
                    Text("Login")
                } footer: {
                    Text("The password is stored in the keychain. Registered users log in with their certificate and usually do not need one.")
                }

                Section {
                    Picker("Certificate", selection: $draft.certificateHash) {
                        Text(defaultCertificateLabel).tag(String?.none)
                        ForEach(identities) { identity in
                            Text(identity.info.displayName).tag(Optional(identity.id))
                        }
                    }
                } header: {
                    Text("Client Certificate")
                } footer: {
                    Text("With a certificate, the server recognizes you as a registered user. You manage certificates in the settings.")
                }

                Section {
                    TextField("One Token per Line", text: $tokensText, axis: .vertical)
                        .lineLimit(1...5)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Access Tokens")
                } footer: {
                    Text("For channels protected with a token.")
                }

                if let error = visibleError {
                    Section {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(isNew ? Text("New Server") : Text("Edit Server"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!edited.isValid)
                }
            }
            .task {
                do {
                    identities = try IdentityKeychain.all()
                } catch {
                    model.log.add("Cannot read certificates: \(error)")
                }
                // Deleted certificate: fall back to the default.
                if let hash = draft.certificateHash, !identities.contains(where: { $0.id == hash }) {
                    draft.certificateHash = nil
                }
            }
        }
    }

    /// Only show errors once something has been entered.
    private var visibleError: String? {
        if draft.host.isEmpty && draft.username.isEmpty { return saveError }
        return edited.validationError ?? saveError
    }

    private var defaultCertificateLabel: String {
        guard let hash = AppSettings.defaultCertificateHash else { return String(localized: "No Certificate") }
        guard let name = identities.first(where: { $0.id == hash })?.info.displayName else {
            return String(localized: "Default")
        }
        return String(localized: "Default (\(name))")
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
            saveError = String(localized: "Saving failed: \(error.localizedDescription)")
        }
    }
}
