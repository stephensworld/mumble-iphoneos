// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import SwiftUI

/// Eingabe von Server, Port, Benutzername und Passwort.
struct ConnectView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Server") {
                TextField("Adresse", text: $model.host, prompt: Text("mumble.example.org"))
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Port", text: $model.port, prompt: Text("64738"))
                    .keyboardType(.numberPad)
            }
            Section("Anmeldung") {
                TextField("Benutzername", text: $model.username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Passwort (optional)", text: $model.password)
                    .textContentType(.password)
            }
            Section {
                Button("Verbinden") { model.connect() }
                    .disabled(!model.canConnect)
            } footer: {
                if let reason = model.lastDisconnectReason {
                    Text("Letzte Trennung: \(reason)")
                        .foregroundStyle(.red)
                }
            }
            Section {
                NavigationLink("Protokoll") { LogView() }
            }
        }
        .navigationTitle("Mumble Test")
    }
}
