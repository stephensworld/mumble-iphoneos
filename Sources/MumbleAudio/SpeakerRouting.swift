// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Decides whether the output has to be forced to the built-in speaker.
/// Platform independent, so that it can be tested without AVFoundation.
///
/// `.defaultToSpeaker` alone is not reliable: iOS falls back to the
/// receiver after some route changes (device removed, category or mode
/// changes, voice processing switched). Therefore the route is checked
/// again after every change and, if it ends up on the receiver alone,
/// `overrideOutputAudioPort(.speaker)` is used. External routes
/// (Bluetooth HFP/A2DP, wired, AirPlay, CarPlay) are never overridden.
public enum SpeakerRouting: Sendable, Equatable {
    /// Leave the route as it is.
    case keep
    /// `overrideOutputAudioPort(.speaker)`.
    case forceSpeaker
    /// `overrideOutputAudioPort(.none)`: remove our own override.
    case clearOverride

    /// Kind of an output port of the current route.
    public enum Output: Sendable, Equatable {
        /// Built-in receiver (earpiece).
        case receiver
        /// Built-in speaker.
        case speaker
        /// Anything else: headphones, Bluetooth, AirPlay, CarPlay, USB, …
        case external

        /// From `AVAudioSession.Port.rawValue`.
        public init(portType: String) {
            switch portType {
            case "Receiver": self = .receiver
            case "Speaker": self = .speaker
            default: self = .external
            }
        }
    }

    /// - Parameters:
    ///   - preferSpeaker: the setting "speaker instead of receiver".
    ///   - outputs: outputs of the current route.
    ///   - isOverridden: our speaker override is in effect.
    ///   - canOverride: the category allows an override (`.playAndRecord`).
    ///   - newDeviceAvailable: the route change announced a new device, so
    ///     that an override in effect must not keep it from taking over.
    public static func decide(preferSpeaker: Bool, outputs: [Output], isOverridden: Bool,
                              canOverride: Bool, newDeviceAvailable: Bool = false) -> SpeakerRouting {
        guard canOverride else { return .keep }
        guard preferSpeaker else { return isOverridden ? .clearOverride : .keep }
        if outputs.contains(.external) || (isOverridden && newDeviceAvailable) {
            return isOverridden ? .clearOverride : .keep
        }
        if !outputs.isEmpty, outputs.allSatisfy({ $0 == .receiver }) { return .forceSpeaker }
        return .keep
    }
}
