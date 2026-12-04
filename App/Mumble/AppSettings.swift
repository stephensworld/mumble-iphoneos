// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleKit

/// Schlüssel und Vorgaben der Einstellungen. Die Ansichten binden sie mit
/// `@AppStorage`; das Modell liest sie beim Verbinden und nach Änderungen.
enum AppSettings {
    enum Key {
        static let transmitMode = "transmitMode"
        static let bitrateKbps = "bitrateKbps"
        static let packetMilliseconds = "packetMilliseconds"
        static let vadThreshold = "vadThreshold"
        static let vadHoldMilliseconds = "vadHoldMilliseconds"
        static let voiceProcessing = "voiceProcessing"
        static let lowLatencyCapture = "lowLatencyCapture"
        static let preferSpeaker = "preferSpeaker"
        static let playbackVolume = "playbackVolume"
        static let notificationSounds = "notificationSounds"
        static let defaultCertificate = "defaultCertificate"
        static let headsetButtonPushToTalk = "headsetButtonPushToTalk"
        static let transmitTimeLimitSeconds = "transmitTimeLimitSeconds"
    }

    enum Default {
        static let transmitMode = TransmitMode.pushToTalk.rawValue
        static let bitrateKbps = 40
        static let packetMilliseconds = 20
        static let vadThreshold = -40.0
        static let vadHoldMilliseconds = 300
        static let voiceProcessing = true
        static let lowLatencyCapture = true
        static let preferSpeaker = true
        static let playbackVolume = 1.0
        static let notificationSounds = false
        static let defaultCertificate = ""
        static let headsetButtonPushToTalk = false
        static let transmitTimeLimitSeconds = 120
    }

    static let bitrates = [16, 24, 32, 40, 48, 64, 96]
    static let packetLengths = [10, 20, 40, 60]
    /// Höchstdauer für Senden per Headset-Taste oder Kurzbefehl (0: aus).
    static let transmitTimeLimits = [0, 30, 60, 120, 300, 600]

    private static var defaults: UserDefaults { .standard }

    private static func value<T>(_ key: String, _ fallback: T) -> T {
        defaults.object(forKey: key) as? T ?? fallback
    }

    static var transmitMode: TransmitMode {
        TransmitMode(rawValue: value(Key.transmitMode, Default.transmitMode)) ?? .pushToTalk
    }

    static var transmitSettings: TransmitSettings {
        TransmitSettings(
            mode: transmitMode,
            bitrate: value(Key.bitrateKbps, Default.bitrateKbps) * 1_000,
            framesPerPacket: max(1, value(Key.packetMilliseconds, Default.packetMilliseconds) / 10),
            voiceActivation: .init(threshold: Float(value(Key.vadThreshold, Default.vadThreshold)), minimumSNR: 10,
                                   holdFrames: max(0, value(Key.vadHoldMilliseconds, Default.vadHoldMilliseconds) / 10))
        )
    }

    static var audioOptions: VoiceAudioEngine.Options {
        VoiceAudioEngine.Options(
            voiceProcessing: value(Key.voiceProcessing, Default.voiceProcessing),
            lowLatencyCapture: value(Key.lowLatencyCapture, Default.lowLatencyCapture),
            preferSpeaker: value(Key.preferSpeaker, Default.preferSpeaker)
        )
    }

    static var playbackVolume: Float {
        Float(value(Key.playbackVolume, Default.playbackVolume))
    }

    static var notificationSounds: Bool {
        value(Key.notificationSounds, Default.notificationSounds)
    }

    /// SHA-1 des Standardzertifikats; `nil` ohne Auswahl.
    static var defaultCertificateHash: String? {
        let hash = value(Key.defaultCertificate, Default.defaultCertificate)
        return hash.isEmpty ? nil : hash
    }

    /// Headset- bzw. Fernbedienungstaste schaltet Senden um.
    static var headsetButtonPushToTalk: Bool {
        value(Key.headsetButtonPushToTalk, Default.headsetButtonPushToTalk)
    }

    /// Höchstdauer für umschaltende Sprechtasten; `nil` ohne Grenze.
    static var transmitTimeLimit: Duration? {
        let seconds = value(Key.transmitTimeLimitSeconds, Default.transmitTimeLimitSeconds)
        return seconds > 0 ? .seconds(seconds) : nil
    }
}
