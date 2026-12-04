// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MediaPlayer

/// Button on the Bluetooth headset or on the headphone remote as a
/// push-to-talk button (toggle: press once to transmit, again to stop).
///
/// iOS reports the button via the system's remote commands to the app
/// that is currently playing audio ("Now Playing"). Depending on the
/// headset and state, Play, Pause or Play/Pause arrives; all three toggle,
/// because the direction cannot be predicted reliably. As a side effect,
/// a playback tile appears on the Lock Screen whose Play/Pause button
/// toggles as well.
@MainActor
final class HardwareButtonPushToTalk {
    /// Called on every button press.
    var onPress: (@MainActor () -> Void)?
    private(set) var isEnabled = false
    private var registrations: [(command: MPRemoteCommand, target: Any)] = []

    /// Turns it on or off and sets the title (channel, server) for the
    /// system display.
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
                // The thread the system calls on is not guaranteed:
                // switch to the main actor and confirm immediately.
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
