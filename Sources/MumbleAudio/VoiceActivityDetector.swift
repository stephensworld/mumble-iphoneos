// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Pegel eines Frames in dBFS (Effektivwert, 0 dB = Vollaussteuerung).
public enum AudioLevel {
    /// Untergrenze für Stille, damit kein -∞ entsteht.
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

/// Einfache Sprachaktivierung über Pegel und Abstand zum Grundrauschen.
///
/// Ein Frame gilt als Sprache, wenn sein Pegel über `threshold` liegt und
/// zugleich mindestens `minimumSNR` über dem geschätzten Grundrauschen.
/// Nach dem letzten Sprach-Frame bleibt die Erkennung `holdFrames` lang
/// aktiv, damit Wortpausen die Übertragung nicht zerhacken. Das
/// Grundrauschen folgt leiseren Pegeln schnell und lauteren nur langsam,
/// solange keine Sprache erkannt ist.
public struct VoiceActivityDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Mindestpegel in dBFS.
        public var threshold: Float
        /// Mindestabstand zum Grundrauschen in dB; 0 schaltet die Prüfung ab.
        public var minimumSNR: Float
        /// Haltezeit in 10-ms-Frames.
        public var holdFrames: Int

        public init(threshold: Float = -40, minimumSNR: Float = 10, holdFrames: Int = 30) {
            self.threshold = threshold
            self.minimumSNR = minimumSNR
            self.holdFrames = holdFrames
        }
    }

    public var configuration: Configuration
    /// Geschätztes Grundrauschen in dBFS.
    public private(set) var noiseFloor: Float
    /// Pegel des letzten Frames in dBFS.
    public private(set) var level: Float = AudioLevel.floor
    public private(set) var isSpeech = false
    private var holdRemaining = 0

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        noiseFloor = configuration.threshold - configuration.minimumSNR
    }

    /// Bewertet einen Frame und liefert, ob gesendet werden soll.
    @discardableResult
    public mutating func process<C: Collection>(_ frame: C) -> Bool where C.Element == Float {
        process(level: AudioLevel.dbfs(of: frame))
    }

    /// Bewertet einen Frame mit bereits bekanntem Pegel.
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

        // Grundrauschen nachführen: abwärts schnell (≈ 100 ms), aufwärts
        // langsam (≈ 5 s), während Sprache sehr langsam (≈ 20 s), damit ein
        // gleichbleibend lautes Geräusch die Übertragung nicht dauerhaft
        // offen hält.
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
