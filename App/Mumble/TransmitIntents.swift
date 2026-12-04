// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import AppIntents

/// Shortcut "Talk": turns transmitting on or off without opening the
/// app. Usable via Siri, the Shortcuts app, the Action button and as a
/// shortcut on the Lock Screen. The time limit from the settings
/// applies.
struct ToggleTransmitIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk On/Off"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let text = AppModel.shared.togglePushToTalk(source: .shortcut)
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

/// Stops transmitting (e.g. as a second shortcut on the Action button).
struct StopTransmitIntent: AppIntent {
    static let title: LocalizedStringResource = "Stop Transmitting"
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
                "Talk with \(.applicationName)",
                "Transmit with \(.applicationName)",
            ],
            shortTitle: "Talk",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: StopTransmitIntent(),
            phrases: ["Stop transmitting with \(.applicationName)"],
            shortTitle: "Stop Transmitting",
            systemImageName: "mic.slash.fill"
        )
    }
}
