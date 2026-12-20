// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Mapping of the transmit volume slider (0…1) to a linear gain for the
/// microphone signal, and the soft clipper behind it.
///
/// The slider follows a decibel scale of `decibelsPerUnit` dB: 50 % is the
/// unchanged level (0 dB), 30 % is −9.6 dB, 100 % is +24 dB and 0 % sends
/// silence.
public enum TransmitVolume {
    /// Decibels across the whole slider (−24 dB … +24 dB around the middle).
    public static let decibelsPerUnit = 48.0

    /// Slider position for the unchanged level (0 dB).
    public static let defaultLevel = 0.5

    /// Linear gain for a slider position; 0 is silence, 0.5 is unity gain.
    public static func gain(forLevel level: Double) -> Double {
        let level = min(1, max(0, level))
        guard level > 0 else { return 0 }
        return pow(10, decibels(forLevel: level) / 20)
    }

    /// Decibels for a slider position above 0.
    public static func decibels(forLevel level: Double) -> Double {
        decibelsPerUnit * (min(1, max(0, level)) - defaultLevel)
    }

    /// Below this magnitude the soft clipper passes the signal unchanged.
    public static let clipKnee: Float = 0.9

    /// Soft clipping: linear up to `clipKnee`, above that a tanh curve that
    /// approaches ±1 and never exceeds it. Continuous with slope 1 at the
    /// knee, so moderate overs bend instead of cracking.
    @inline(__always)
    public static func softClip(_ x: Float) -> Float {
        let magnitude = abs(x)
        guard magnitude > clipKnee else { return x }
        let headroom = 1 - clipKnee
        let bent = clipKnee + headroom * tanh((magnitude - clipKnee) / headroom)
        return x < 0 ? -bent : bent
    }

    /// Applies `gain` and the soft clipper to `samples` in place. Unity gain
    /// leaves the samples untouched.
    public static func apply(gain: Float, to samples: inout [Float]) {
        guard gain != 1 else { return }
        guard gain > 0 else {
            for i in samples.indices { samples[i] = 0 }
            return
        }
        for i in samples.indices { samples[i] = softClip(samples[i] * gain) }
    }
}
