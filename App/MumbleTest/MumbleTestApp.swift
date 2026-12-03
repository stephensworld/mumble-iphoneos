// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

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
    }
}
