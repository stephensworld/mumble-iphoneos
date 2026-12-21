// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleKit

/// Keys and defaults of the settings. The views bind them with
/// `@AppStorage`; the model reads them when connecting and after changes.
enum AppSettings {
    enum Key {
        static let transmitMode = "transmitMode"
        static let bitrateKbps = "bitrateKbps"
        static let packetMilliseconds = "packetMilliseconds"
        /// Slider position 0…1 on a decibel scale (see `TransmitVolume`).
        static let transmitVolumeLevel = "transmitVolumeLevel"
        static let vadThreshold = "vadThreshold"
        static let vadHoldMilliseconds = "vadHoldMilliseconds"
        static let voiceProcessing = "voiceProcessing"
        static let lowLatencyCapture = "lowLatencyCapture"
        static let preferSpeaker = "preferSpeaker"
        /// Slider position 0…1 on a decibel scale (see `PlaybackVolume`),
        /// one per kind of output (see `playbackVolumeLevel(for:)`).
        static func playbackVolumeLevel(for route: PlaybackRoute) -> String {
            "playbackVolumeLevel.\(route.rawValue)"
        }
        /// Former single slider position, calibrated for a Bluetooth hand
        /// microphone; migrated into the Bluetooth volume by `migrate()`.
        static let legacyPlaybackVolumeLevel = "playbackVolumeLevel"
        /// Former linear volume 0…1; migrated by `migrate()`.
        static let legacyPlaybackVolume = "playbackVolume"
        static let notificationSounds = "notificationSounds"
        static let defaultCertificate = "defaultCertificate"
        static let headsetButtonPushToTalk = "headsetButtonPushToTalk"
        static let bluetoothMicPushToTalk = "bluetoothMicPushToTalk"
        static let transmitTimeLimitSeconds = "transmitTimeLimitSeconds"
        static let transmitEQEnabled = "transmitEQEnabled"
        /// `TransmitEQProfiles` as JSON.
        static let transmitEQProfiles = "transmitEQProfiles"
        /// `TransmitEQProfiles.defaultsVersion` the stored profiles are at.
        static let transmitEQDefaultsVersion = "transmitEQDefaultsVersion"
    }

    enum Default {
        static let transmitMode = TransmitMode.pushToTalk.rawValue
        static let bitrateKbps = 40
        static let packetMilliseconds = 20
        static let transmitVolumeLevel = TransmitVolume.defaultLevel
        static let vadThreshold = -40.0
        static let vadHoldMilliseconds = 300
        static let voiceProcessing = true
        static let lowLatencyCapture = true
        static let preferSpeaker = true
        static let notificationSounds = false
        static let defaultCertificate = ""
        static let headsetButtonPushToTalk = false
        static let bluetoothMicPushToTalk = false
        static let transmitTimeLimitSeconds = 120
        static let transmitEQEnabled = true
    }

    static let bitrates = [16, 24, 32, 40, 48, 64, 96]
    static let packetLengths = [10, 20, 40, 60]
    /// Maximum duration for transmitting via headset button or shortcut (0: off).
    static let transmitTimeLimits = [0, 30, 60, 120, 300, 600]

    private static var defaults: UserDefaults { .standard }

    private static func value<T>(_ key: String, _ fallback: T) -> T {
        defaults.object(forKey: key) as? T ?? fallback
    }

    static var transmitMode: TransmitMode {
        TransmitMode(rawValue: value(Key.transmitMode, Default.transmitMode)) ?? .pushToTalk
    }

    /// Transmit values with the equalizer of the given kind of input.
    static func transmitSettings(inputRoute: TransmitInputRoute) -> TransmitSettings {
        TransmitSettings(
            mode: transmitMode,
            bitrate: value(Key.bitrateKbps, Default.bitrateKbps) * 1_000,
            framesPerPacket: max(1, value(Key.packetMilliseconds, Default.packetMilliseconds) / 10),
            voiceActivation: .init(threshold: Float(value(Key.vadThreshold, Default.vadThreshold)), minimumSNR: 10,
                                   holdFrames: max(0, value(Key.vadHoldMilliseconds, Default.vadHoldMilliseconds) / 10)),
            inputGain: transmitGain,
            equalizer: transmitEQEnabled ? transmitEQProfiles[inputRoute] : .flat
        )
    }

    /// Linear transmit gain from the volume slider.
    static var transmitGain: Float {
        Float(TransmitVolume.gain(forLevel: value(Key.transmitVolumeLevel, Default.transmitVolumeLevel)))
    }

    static var transmitEQEnabled: Bool {
        value(Key.transmitEQEnabled, Default.transmitEQEnabled)
    }

    /// Equalizer per kind of input; defaults for missing or unreadable values.
    static var transmitEQProfiles: TransmitEQProfiles {
        get {
            guard let data = defaults.data(forKey: Key.transmitEQProfiles),
                  let profiles = try? JSONDecoder().decode(TransmitEQProfiles.self, from: data)
            else { return TransmitEQProfiles() }
            return profiles
        }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.transmitEQProfiles)
        }
    }

    static var audioOptions: VoiceAudioEngine.Options {
        VoiceAudioEngine.Options(
            voiceProcessing: value(Key.voiceProcessing, Default.voiceProcessing),
            lowLatencyCapture: value(Key.lowLatencyCapture, Default.lowLatencyCapture),
            preferSpeaker: value(Key.preferSpeaker, Default.preferSpeaker)
        )
    }

    /// Playback volume (slider positions) for every kind of output.
    static var playbackLevels: PlaybackLevels {
        var levels = PlaybackLevels()
        for route in PlaybackRoute.allCases {
            if let level = defaults.object(forKey: Key.playbackVolumeLevel(for: route)) as? Double {
                levels[route] = level
            }
        }
        return levels
    }

    /// Converts settings of earlier versions once; call before the first view.
    static func migrate() {
        if let legacy = defaults.object(forKey: Key.legacyPlaybackVolume) as? Double {
            if defaults.object(forKey: Key.legacyPlaybackVolumeLevel) == nil {
                defaults.set(PlaybackVolume.migratedLevel(fromLinearGain: legacy), forKey: Key.legacyPlaybackVolumeLevel)
            }
            defaults.removeObject(forKey: Key.legacyPlaybackVolume)
        }
        // The single volume was set for the Bluetooth hand microphone.
        if let level = defaults.object(forKey: Key.legacyPlaybackVolumeLevel) as? Double {
            let bluetooth = Key.playbackVolumeLevel(for: .bluetooth)
            if defaults.object(forKey: bluetooth) == nil { defaults.set(level, forKey: bluetooth) }
            defaults.removeObject(forKey: Key.legacyPlaybackVolumeLevel)
        }
        // Stored equalizers still at a former default get the current one.
        let eqVersion = defaults.integer(forKey: Key.transmitEQDefaultsVersion)
        if eqVersion < TransmitEQProfiles.defaultsVersion {
            if defaults.data(forKey: Key.transmitEQProfiles) != nil {
                transmitEQProfiles = transmitEQProfiles.updatingDefaults(fromVersion: eqVersion)
            }
            defaults.set(TransmitEQProfiles.defaultsVersion, forKey: Key.transmitEQDefaultsVersion)
        }
    }

    static var notificationSounds: Bool {
        value(Key.notificationSounds, Default.notificationSounds)
    }

    /// SHA-1 of the default certificate; `nil` without a selection.
    static var defaultCertificateHash: String? {
        let hash = value(Key.defaultCertificate, Default.defaultCertificate)
        return hash.isEmpty ? nil : hash
    }

    /// The headset or remote button toggles transmitting.
    static var headsetButtonPushToTalk: Bool {
        value(Key.headsetButtonPushToTalk, Default.headsetButtonPushToTalk)
    }

    /// The PTT button of a Bluetooth LE hand microphone transmits while held.
    static var bluetoothMicPushToTalk: Bool {
        value(Key.bluetoothMicPushToTalk, Default.bluetoothMicPushToTalk)
    }

    /// Maximum duration for toggling push-to-talk sources; `nil` without a limit.
    static var transmitTimeLimit: Duration? {
        let seconds = value(Key.transmitTimeLimitSeconds, Default.transmitTimeLimitSeconds)
        return seconds > 0 ? .seconds(seconds) : nil
    }
}
