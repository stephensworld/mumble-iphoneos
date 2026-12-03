// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

@main
struct MumbleTestApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}

/// Anmeldemaske oder Serveransicht, je nach Verbindungszustand.
struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            if model.isSessionActive {
                ServerView()
            } else {
                ConnectView()
            }
        }
        .alert(
            trustTitle,
            isPresented: Binding(
                get: { model.trustRequest != nil },
                // Beide Knöpfe beantworten die Frage selbst; ein Setzen auf
                // false vor der Knopf-Aktion darf „Vertrauen“ nicht überholen.
                set: { _ in }
            ),
            presenting: model.trustRequest
        ) { _ in
            Button("Vertrauen") { model.answerTrust(true) }
            Button("Abbrechen", role: .cancel) { model.answerTrust(false) }
        } message: { request in
            Text(Self.trustMessage(for: request))
        }
    }

    private var trustTitle: String {
        model.trustRequest?.previousFingerprint == nil ? "Unbekanntes Serverzertifikat" : "Serverzertifikat geändert"
    }

    private static func trustMessage(for request: AppModel.TrustRequest) -> String {
        let chain = request.chain
        var lines = ["\(chain.host):\(chain.port)"]
        if let reason = chain.systemTrustError {
            lines.append(reason)
        }
        lines.append("SHA-256:\n\(chain.sha256Fingerprint ?? "?")")
        lines.append("SHA-1:\n\(chain.sha1Fingerprint ?? "?")")
        if let previous = request.previousFingerprint {
            lines.append("Bisher gespeichert (SHA-256):\n\(previous)")
        }
        lines.append("Die Entscheidung wird für diesen Server gespeichert.")
        return lines.joined(separator: "\n\n")
    }
}
