// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Equalizer for the microphone signal before the transmit gain: a
/// high-pass, a low shelf, three peaking bands and a high shelf (biquads
/// after the RBJ Audio EQ Cookbook, at 48 kHz).
///
/// A band with 0 dB (and the high-pass when off) is left out entirely, so
/// a flat equalizer passes the samples unchanged.
public struct TransmitEQ: Codable, Sendable, Equatable {
    /// One shelf or peaking band.
    public struct Band: Codable, Sendable, Equatable {
        /// Corner (shelf) or centre (peak) frequency in Hz.
        public var frequency: Double
        /// Gain in dB; 0 leaves the band out.
        public var gain: Double
        /// Quality factor of a peaking band; not used by the shelves.
        public var q: Double

        public init(frequency: Double, gain: Double = 0, q: Double = 1) {
            self.frequency = frequency
            self.gain = gain
            self.q = q
        }
    }

    /// Number of peaking bands.
    public static let peakCount = 3

    public static let gainRange: ClosedRange<Double> = -12...12
    public static let qRange: ClosedRange<Double> = 0.3...8
    public static let highPassFrequencyRange: ClosedRange<Double> = 20...400
    public static let lowShelfFrequencyRange: ClosedRange<Double> = 50...600
    public static let peakFrequencyRange: ClosedRange<Double> = 100...10_000
    public static let highShelfFrequencyRange: ClosedRange<Double> = 1_000...14_000
    /// Q of the high-pass (Butterworth) and of the shelves (slope 1).
    public static let butterworthQ = 1 / 2.0.squareRoot()

    /// Second-order high-pass (Butterworth) on or off.
    public var highPassEnabled: Bool
    public var highPassFrequency: Double
    public var lowShelf: Band
    /// Exactly `peakCount` bands (completed or cut by `normalized`).
    public var peaks: [Band]
    public var highShelf: Band

    public init(highPassEnabled: Bool = false, highPassFrequency: Double = 80,
                lowShelf: Band = Band(frequency: 200), peaks: [Band] = TransmitEQ.defaultPeaks,
                highShelf: Band = Band(frequency: 5_000)) {
        self.highPassEnabled = highPassEnabled
        self.highPassFrequency = highPassFrequency
        self.lowShelf = lowShelf
        self.peaks = peaks
        self.highShelf = highShelf
    }

    public static let defaultPeaks = [Band(frequency: 400, q: 1), Band(frequency: 1_000, q: 1),
                                      Band(frequency: 3_000, q: 1)]

    /// All bands at 0 dB, high-pass off.
    public static let flat = TransmitEQ()

    /// Starting point for a Bluetooth hand microphone (HFP, 16 kHz),
    /// measured on one of them against the built-in microphone:
    /// the HFP capture lacks 5 to 15 dB below 300 Hz and above 5 kHz and
    /// stresses 450 Hz and 1.5 kHz, which sounds pressed.
    public static let bluetoothHandMicDefault = TransmitEQ(
        highPassEnabled: true, highPassFrequency: 70,
        lowShelf: Band(frequency: 260, gain: 6),
        peaks: [Band(frequency: 450, gain: -4, q: 1.3), Band(frequency: 1_500, gain: -3, q: 0.9),
                Band(frequency: 3_500, gain: -1.5, q: 1.2)],
        highShelf: Band(frequency: 5_000, gain: 6))

    /// Changes nothing.
    public var isFlat: Bool {
        let normalized = normalized
        return !normalized.highPassEnabled && normalized.lowShelf.gain == 0 && normalized.highShelf.gain == 0
            && normalized.peaks.allSatisfy { $0.gain == 0 }
    }

    /// Limited to the permitted ranges; non-finite values become the default.
    public var normalized: TransmitEQ {
        func clamp(_ value: Double, _ range: ClosedRange<Double>, _ fallback: Double) -> Double {
            value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
        }
        func band(_ band: Band, _ range: ClosedRange<Double>, _ fallback: Band) -> Band {
            Band(frequency: clamp(band.frequency, range, fallback.frequency),
                 gain: clamp(band.gain, Self.gainRange, 0),
                 q: clamp(band.q, Self.qRange, fallback.q))
        }
        let flat = TransmitEQ.flat
        var copy = self
        copy.highPassFrequency = clamp(highPassFrequency, Self.highPassFrequencyRange, flat.highPassFrequency)
        copy.lowShelf = band(lowShelf, Self.lowShelfFrequencyRange, flat.lowShelf)
        copy.highShelf = band(highShelf, Self.highShelfFrequencyRange, flat.highShelf)
        copy.peaks = (0..<Self.peakCount).map { index in
            let fallback = Self.defaultPeaks[index]
            return index < peaks.count ? band(peaks[index], Self.peakFrequencyRange, fallback) : fallback
        }
        return copy
    }

    /// Coefficients of the active sections, in processing order.
    public func sections(sampleRate: Double) -> [BiquadCoefficients] {
        let eq = normalized
        var sections: [BiquadCoefficients] = []
        if eq.highPassEnabled {
            sections.append(.highPass(frequency: eq.highPassFrequency, q: Self.butterworthQ, sampleRate: sampleRate))
        }
        if eq.lowShelf.gain != 0 {
            sections.append(.lowShelf(frequency: eq.lowShelf.frequency, gain: eq.lowShelf.gain, sampleRate: sampleRate))
        }
        for peak in eq.peaks where peak.gain != 0 {
            sections.append(.peaking(frequency: peak.frequency, gain: peak.gain, q: peak.q, sampleRate: sampleRate))
        }
        if eq.highShelf.gain != 0 {
            sections.append(.highShelf(frequency: eq.highShelf.frequency, gain: eq.highShelf.gain,
                                       sampleRate: sampleRate))
        }
        return sections
    }

    /// Magnitude response in dB at `frequency` (for a display).
    public func response(atFrequency frequency: Double, sampleRate: Double = Double(MumbleAudioFormat.sampleRate)) -> Double {
        sections(sampleRate: sampleRate).reduce(0) { $0 + $1.magnitudeDecibels(atFrequency: frequency, sampleRate: sampleRate) }
    }
}

/// Normalized coefficients of one biquad (a0 = 1).
public struct BiquadCoefficients: Sendable, Equatable {
    public var b0, b1, b2, a1, a2: Double

    public init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        (self.b0, self.b1, self.b2, self.a1, self.a2) = (b0, b1, b2, a1, a2)
    }

    private init(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) {
        self.init(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    /// Frequency limited below Nyquist so that the formulas stay valid.
    private static func omega(_ frequency: Double, _ sampleRate: Double) -> Double {
        2 * Double.pi * min(frequency, sampleRate * 0.45) / sampleRate
    }

    public static func highPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let w = omega(frequency, sampleRate)
        let cosW = cos(w), alpha = sin(w) / (2 * q)
        return BiquadCoefficients((1 + cosW) / 2, -(1 + cosW), (1 + cosW) / 2, 1 + alpha, -2 * cosW, 1 - alpha)
    }

    public static func peaking(frequency: Double, gain: Double, q: Double, sampleRate: Double) -> BiquadCoefficients {
        let w = omega(frequency, sampleRate)
        let a = pow(10, gain / 40)
        let cosW = cos(w), alpha = sin(w) / (2 * q)
        return BiquadCoefficients(1 + alpha * a, -2 * cosW, 1 - alpha * a, 1 + alpha / a, -2 * cosW, 1 - alpha / a)
    }

    public static func lowShelf(frequency: Double, gain: Double, sampleRate: Double) -> BiquadCoefficients {
        let w = omega(frequency, sampleRate)
        let a = pow(10, gain / 40)
        let cosW = cos(w), alpha = sin(w) / (2 * TransmitEQ.butterworthQ)
        let root = 2 * a.squareRoot() * alpha
        return BiquadCoefficients(a * ((a + 1) - (a - 1) * cosW + root),
                                  2 * a * ((a - 1) - (a + 1) * cosW),
                                  a * ((a + 1) - (a - 1) * cosW - root),
                                  (a + 1) + (a - 1) * cosW + root,
                                  -2 * ((a - 1) + (a + 1) * cosW),
                                  (a + 1) + (a - 1) * cosW - root)
    }

    public static func highShelf(frequency: Double, gain: Double, sampleRate: Double) -> BiquadCoefficients {
        let w = omega(frequency, sampleRate)
        let a = pow(10, gain / 40)
        let cosW = cos(w), alpha = sin(w) / (2 * TransmitEQ.butterworthQ)
        let root = 2 * a.squareRoot() * alpha
        return BiquadCoefficients(a * ((a + 1) + (a - 1) * cosW + root),
                                  -2 * a * ((a - 1) + (a + 1) * cosW),
                                  a * ((a + 1) + (a - 1) * cosW - root),
                                  (a + 1) - (a - 1) * cosW + root,
                                  2 * ((a - 1) - (a + 1) * cosW),
                                  (a + 1) - (a - 1) * cosW - root)
    }

    /// Both poles inside the unit circle.
    public var isStable: Bool {
        abs(a2) < 1 && abs(a1) < 1 + a2
    }

    public func magnitudeDecibels(atFrequency frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let (c1, s1, c2, s2) = (cos(w), sin(w), cos(2 * w), sin(2 * w))
        let numRe = b0 + b1 * c1 + b2 * c2, numIm = -(b1 * s1 + b2 * s2)
        let denRe = 1 + a1 * c1 + a2 * c2, denIm = -(a1 * s1 + a2 * s2)
        let power = (numRe * numRe + numIm * numIm) / (denRe * denRe + denIm * denIm)
        return 10 * log10(power)
    }
}

/// Runs a `TransmitEQ` over 48 kHz samples (transposed direct form II in
/// double precision).
///
/// Not thread-safe: the owner serializes `setEqualizer` and `process`
/// (`VoiceEncoder` runs both under the lock of `VoiceTransmitter`), so a
/// new set of coefficients takes effect between two blocks, never within
/// one. Storage for `maximumSections` is reserved up front; neither call
/// allocates afterwards.
public struct TransmitEQProcessor: Sendable {
    public static let maximumSections = 2 + TransmitEQ.peakCount + 1

    public let sampleRate: Double
    public private(set) var equalizer: TransmitEQ
    private var coefficients: [BiquadCoefficients]
    private var state: [Double]   // z1, z2 per section

    public init(equalizer: TransmitEQ = .flat, sampleRate: Double = Double(MumbleAudioFormat.sampleRate)) {
        self.sampleRate = sampleRate
        self.equalizer = .flat
        coefficients = []
        coefficients.reserveCapacity(Self.maximumSections)
        state = [Double](repeating: 0, count: 2 * Self.maximumSections)
        setEqualizer(equalizer)
    }

    /// Without active sections the samples pass unchanged.
    public var isBypassed: Bool { coefficients.isEmpty }

    /// Takes over new values. The filter memory is kept when the set of
    /// active sections stays the same (smooth slider moves), otherwise
    /// cleared.
    public mutating func setEqualizer(_ newValue: TransmitEQ) {
        let newValue = newValue.normalized
        let sections = newValue.sections(sampleRate: sampleRate)
        if sections.count != coefficients.count {
            for i in state.indices { state[i] = 0 }
        }
        coefficients.removeAll(keepingCapacity: true)
        coefficients.append(contentsOf: sections)
        equalizer = newValue
    }

    /// Clears the filter memory.
    public mutating func reset() {
        for i in state.indices { state[i] = 0 }
    }

    /// Filters `samples` in place.
    public mutating func process(_ samples: inout [Float]) {
        guard !coefficients.isEmpty, !samples.isEmpty else { return }
        coefficients.withUnsafeBufferPointer { sections in
            state.withUnsafeMutableBufferPointer { z in
                samples.withUnsafeMutableBufferPointer { buffer in
                    for n in 0..<buffer.count {
                        var x = Double(buffer[n])
                        for s in 0..<sections.count {
                            let c = sections[s]
                            let y = c.b0 * x + z[2 * s]
                            z[2 * s] = c.b1 * x - c.a1 * y + z[2 * s + 1]
                            z[2 * s + 1] = c.b2 * x - c.a2 * y
                            x = y
                        }
                        buffer[n] = Float(x)
                    }
                }
            }
        }
    }
}

/// Kind of microphone input; every kind has its own equalizer. Platform
/// independent, from the `AVAudioSession.Port.rawValue` of the input.
public enum TransmitInputRoute: String, CaseIterable, Codable, Sendable, Equatable {
    /// Bluetooth headsets and hand microphones (HFP, LE).
    case bluetooth
    /// Built-in microphone.
    case builtIn
    /// Wired headsets, USB and everything else.
    case wired

    /// From the port types of the current route's inputs; without inputs
    /// the built-in microphone.
    public init(inputPortTypes: [String]) {
        switch inputPortTypes.first {
        case "BluetoothHFP"?, "BluetoothLE"?: self = .bluetooth
        case "MicrophoneBuiltIn"?, nil: self = .builtIn
        default: self = .wired
        }
    }
}

/// Equalizer settings per kind of input.
public struct TransmitEQProfiles: Codable, Sendable, Equatable {
    public var bluetooth: TransmitEQ
    public var builtIn: TransmitEQ
    public var wired: TransmitEQ

    public init(bluetooth: TransmitEQ = TransmitEQProfiles.defaultEqualizer(for: .bluetooth),
                builtIn: TransmitEQ = TransmitEQProfiles.defaultEqualizer(for: .builtIn),
                wired: TransmitEQ = TransmitEQProfiles.defaultEqualizer(for: .wired)) {
        self.bluetooth = bluetooth
        self.builtIn = builtIn
        self.wired = wired
    }

    /// Version of the defaults; stored profiles of an older version are
    /// brought up to date by `updatingDefaults(fromVersion:)`.
    public static let defaultsVersion = 1

    /// Profiles still at a former, untouched default get the current one;
    /// edited profiles stay as they are.
    public func updatingDefaults(fromVersion version: Int) -> TransmitEQProfiles {
        var copy = self
        // Version 0: the Bluetooth default was flat.
        if version < 1, bluetooth.isFlat {
            copy.bluetooth = TransmitEQ.bluetoothHandMicDefault
        }
        return copy
    }

    public static func defaultEqualizer(for route: TransmitInputRoute) -> TransmitEQ {
        switch route {
        case .bluetooth: TransmitEQ.bluetoothHandMicDefault
        case .builtIn, .wired: TransmitEQ.flat
        }
    }

    public subscript(route: TransmitInputRoute) -> TransmitEQ {
        get {
            switch route {
            case .bluetooth: bluetooth
            case .builtIn: builtIn
            case .wired: wired
            }
        }
        set {
            switch route {
            case .bluetooth: bluetooth = newValue
            case .builtIn: builtIn = newValue
            case .wired: wired = newValue
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case bluetooth, builtIn, wired }

    /// Missing profiles get their default.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            bluetooth: try container.decodeIfPresent(TransmitEQ.self, forKey: .bluetooth)
                ?? Self.defaultEqualizer(for: .bluetooth),
            builtIn: try container.decodeIfPresent(TransmitEQ.self, forKey: .builtIn)
                ?? Self.defaultEqualizer(for: .builtIn),
            wired: try container.decodeIfPresent(TransmitEQ.self, forKey: .wired)
                ?? Self.defaultEqualizer(for: .wired))
    }
}
