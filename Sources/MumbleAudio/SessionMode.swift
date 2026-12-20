// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Mode of the `.playAndRecord` session. Platform independent, so that it
/// can be tested without AVFoundation.
///
/// `.voiceChat` plays the built-in speaker through the quieter call path
/// (call volume). Without voice processing nothing needs that mode, so the
/// built-in speaker then uses `.default` (media path, media volume). As
/// soon as a Bluetooth device is connected (HFP among the inputs or any
/// Bluetooth output), the mode stays `.voiceChat`, so that hand-free
/// devices behave exactly as before; the same for wired and other external
/// outputs and for the receiver setting.
public enum SessionMode: String, Sendable, Equatable {
    case voiceChat
    case `default`

    /// - Parameters:
    ///   - voiceProcessing: echo cancellation of this engine.
    ///   - preferSpeaker: the setting "speaker instead of receiver".
    ///   - outputPortTypes: `AVAudioSession.Port.rawValue`s of the current
    ///     route's outputs.
    ///   - availableInputPortTypes: the same for `availableInputs`.
    /// - Returns: `nil` without outputs (during a route change): keep the
    ///   current mode.
    public static func decide(voiceProcessing: Bool, preferSpeaker: Bool, outputPortTypes: [String],
                              availableInputPortTypes: [String]) -> SessionMode? {
        if voiceProcessing || !preferSpeaker { return .voiceChat }
        if availableInputPortTypes.contains(where: isBluetooth) || outputPortTypes.contains(where: isBluetooth) {
            return .voiceChat
        }
        guard !outputPortTypes.isEmpty else { return nil }
        // Receiver alone is the moment before the speaker is forced.
        let builtIn = outputPortTypes.allSatisfy { $0 == "Speaker" || $0 == "Receiver" }
        return builtIn ? .default : .voiceChat
    }

    private static func isBluetooth(_ portType: String) -> Bool {
        portType.hasPrefix("Bluetooth")
    }
}
