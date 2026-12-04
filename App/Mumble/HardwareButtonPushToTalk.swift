// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MediaPlayer

/// Taste am Bluetooth-Headset oder an der Kopfhörer-Fernbedienung als
/// Sprechtaste (Umschalten: einmal drücken sendet, noch einmal beendet).
///
/// iOS meldet die Taste über die Fernbedienungs-Kommandos des Systems an
/// die App, die gerade Audio wiedergibt („Now Playing“). Je nach Headset
/// und Zustand kommt Play, Pause oder Play/Pause; alle drei schalten um,
/// weil sich die Richtung nicht verlässlich vorhersagen lässt. Als
/// Nebeneffekt erscheint auf dem Sperrbildschirm eine Wiedergabe-Kachel,
/// deren Play/Pause-Knopf ebenfalls umschaltet.
@MainActor
final class HardwareButtonPushToTalk {
    /// Wird bei jedem Tastendruck gerufen.
    var onPress: (@MainActor () -> Void)?
    private(set) var isEnabled = false
    private var registrations: [(command: MPRemoteCommand, target: Any)] = []

    /// Ein- oder ausschalten und den Titel (Kanal, Server) für die
    /// Systemanzeige setzen.
    func update(enabled: Bool, title: String, subtitle: String?) {
        if enabled != isEnabled {
            if enabled { register() } else { unregister() }
        }
        guard enabled else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if let subtitle { info[MPMediaItemPropertyArtist] = subtitle }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func register() {
        let center = MPRemoteCommandCenter.shared()
        for command in [center.togglePlayPauseCommand, center.playCommand, center.pauseCommand] {
            command.isEnabled = true
            let target = command.addTarget { @Sendable [weak self] _ in
                // Auf welchem Thread das System ruft, ist nicht zugesichert:
                // auf den Main Actor wechseln und sofort bestätigen.
                Task { @MainActor in self?.onPress?() }
                return .success
            }
            registrations.append((command, target))
        }
        isEnabled = true
    }

    private func unregister() {
        for registration in registrations {
            registration.command.removeTarget(registration.target)
            registration.command.isEnabled = false
        }
        registrations.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        isEnabled = false
    }
}
