// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import AppIntents

/// Kurzbefehl „Sprechen“: schaltet Senden ein oder aus, ohne die App zu
/// öffnen. Nutzbar über Siri, die Kurzbefehle-App, die Aktionstaste und
/// als Kurzbefehl auf dem Sperrbildschirm. Es gilt die Zeitgrenze der
/// Einstellungen.
struct ToggleTransmitIntent: AppIntent {
    static let title: LocalizedStringResource = "Sprechen ein/aus"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = AppModel.shared.togglePushToTalk(source: .shortcut)
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

/// Beendet Senden (etwa als zweiter Kurzbefehl auf der Aktionstaste).
struct StopTransmitIntent: AppIntent {
    static let title: LocalizedStringResource = "Senden beenden"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.stopPushToTalk()
        return .result()
    }
}

struct MumbleShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleTransmitIntent(),
            phrases: [
                "Sprechen mit \(.applicationName)",
                "\(.applicationName) senden",
            ],
            shortTitle: "Sprechen",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: StopTransmitIntent(),
            phrases: ["\(.applicationName) Senden beenden"],
            shortTitle: "Senden beenden",
            systemImageName: "mic.slash.fill"
        )
    }
}
