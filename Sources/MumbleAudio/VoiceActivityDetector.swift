// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Level of a frame in dBFS (RMS, 0 dB = full scale).
public enum AudioLevel {
    /// Lower bound for silence, so that no -∞ results.
    public static let floor: Float = -96

    public static func dbfs<C: Collection>(of samples: C) -> Float where C.Element == Float {
        guard !samples.isEmpty else { return floor }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = (sum / Float(samples.count)).squareRoot()
        guard rms > 0 else { return floor }
        return max(floor, 20 * log10(rms))
    }
}

/// Simple voice activation based on level and distance to the noise floor.
///
/// A frame counts as speech if its level is above `threshold` and at the
/// same time at least `minimumSNR` above the estimated noise floor.
/// After the last speech frame, detection stays active for `holdFrames`
/// so that pauses between words do not chop up the transmission. The
/// noise floor follows lower levels quickly and higher ones only slowly,
/// as long as no speech is detected.
public struct VoiceActivityDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Minimum level in dBFS.
        public var threshold: Float
        /// Minimum distance to the noise floor in dB; 0 disables the check.
        public var minimumSNR: Float
        /// Hold time in 10 ms frames.
        public var holdFrames: Int

        public init(threshold: Float = -40, minimumSNR: Float = 10, holdFrames: Int = 30) {
            self.threshold = threshold
            self.minimumSNR = minimumSNR
            self.holdFrames = holdFrames
        }
    }

    public var configuration: Configuration
    /// Estimated noise floor in dBFS.
    public private(set) var noiseFloor: Float
    /// Level of the last frame in dBFS.
    public private(set) var level: Float = AudioLevel.floor
    public private(set) var isSpeech = false
    private var holdRemaining = 0

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        noiseFloor = configuration.threshold - configuration.minimumSNR
    }

    /// Evaluates a frame and returns whether to transmit.
    @discardableResult
    public mutating func process<C: Collection>(_ frame: C) -> Bool where C.Element == Float {
        process(level: AudioLevel.dbfs(of: frame))
    }

    /// Evaluates a frame with an already known level.
    @discardableResult
    public mutating func process(level: Float) -> Bool {
        self.level = level
        let aboveThreshold = level >= configuration.threshold
        let aboveNoise = configuration.minimumSNR <= 0 || level >= noiseFloor + configuration.minimumSNR
        let voiced = aboveThreshold && aboveNoise

        if voiced {
            holdRemaining = configuration.holdFrames
            isSpeech = true
        } else if holdRemaining > 0 {
            holdRemaining -= 1
            isSpeech = true
        } else {
            isSpeech = false
        }

        // Track the noise floor: downwards quickly (≈ 100 ms), upwards
        // slowly (≈ 5 s), during speech very slowly (≈ 20 s), so that a
        // constantly loud noise does not keep the transmission open
        // permanently.
        let rate: Float = level < noiseFloor ? 0.1 : (voiced ? 0.0005 : 0.002)
        noiseFloor += (level - noiseFloor) * rate
        return isSpeech
    }

    public mutating func reset() {
        isSpeech = false
        holdRemaining = 0
        level = AudioLevel.floor
        noiseFloor = configuration.threshold - configuration.minimumSNR
    }
}
