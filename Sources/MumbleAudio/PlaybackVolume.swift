// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Mapping of the volume slider (0…1) to a linear gain.
///
/// The slider follows a decibel scale over `range` dB: 100 % is 0 dB,
/// 50 % is −26 dB, 25 % is −39 dB and 0 % is silence. Hearing is
/// logarithmic, so the slider changes the loudness evenly, and the middle
/// stays well below full scale (headsets with hands-free profile overdrive
/// easily).
public enum PlaybackVolume {
    /// Decibels between 0 % (exclusive) and 100 %.
    public static let range = 52.0

    /// Slider position for new installations (−26 dB).
    public static let defaultLevel = 0.5

    /// Linear gain for a slider position; 0 is silence, 1 is unity gain.
    public static func gain(forLevel level: Double) -> Double {
        let level = min(1, max(0, level))
        guard level > 0 else { return 0 }
        return pow(10, range * (level - 1) / 20)
    }

    /// Slider position for a linear gain (inverse of `gain(forLevel:)`),
    /// limited to 0…1.
    public static func level(forGain gain: Double) -> Double {
        guard gain > 0 else { return 0 }
        return min(1, max(0, 1 + 20 * log10(gain) / range))
    }

    /// Slider position for a value of the former linear volume setting.
    /// The former default 1.0 means "never changed" and becomes the new
    /// default; every other value keeps its gain.
    public static func migratedLevel(fromLinearGain gain: Double) -> Double {
        gain == 1 ? defaultLevel : level(forGain: gain)
    }
}
