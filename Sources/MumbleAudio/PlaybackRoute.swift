// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Kind of output the playback goes to. Every kind has its own volume,
/// because the outputs differ by more than 30 dB: a Bluetooth hand-free
/// speaker overdrives at full level, the built-in speaker and the receiver
/// need it. Platform independent, so that it can be tested without
/// AVFoundation.
public enum PlaybackRoute: String, CaseIterable, Sendable, Equatable {
    /// Bluetooth headsets and speakers (HFP, A2DP, LE).
    case bluetooth
    /// Built-in speaker.
    case speaker
    /// Built-in receiver (earpiece).
    case receiver
    /// Wired headphones, USB, AirPlay, CarPlay and everything else.
    case wired

    /// Level in dB at 100 % of the slider. The built-in outputs are much
    /// quieter than the others, so they get make-up gain in front of the
    /// limiter; a Bluetooth hand-free speaker overdrives already at 0 dB.
    /// The speaker gets the most: measured offline, +30 dB brings quiet and
    /// medium speech up to the limit (up to 11 dB louder than +18 dB),
    /// loud speech loses at most 1.6 dB to the limiter and nothing exceeds
    /// full scale; more pre-gain only makes loud speech quieter.
    public var topDecibels: Double {
        switch self {
        case .bluetooth: 0
        case .speaker: 30
        case .receiver: 18
        case .wired: 6
        }
    }

    /// Slider position (see `PlaybackVolume`) until the user changes it.
    public var defaultLevel: Double {
        switch self {
        case .bluetooth: PlaybackVolume.defaultLevel
        case .speaker, .receiver: 1
        case .wired: 0.75
        }
    }

    /// From the `AVAudioSession.Port.rawValue`s of the current route's
    /// outputs; `nil` without outputs (during a route change). With several
    /// outputs, Bluetooth wins over other external outputs, these over the
    /// speaker and the speaker over the receiver.
    public init?(outputPortTypes: [String]) {
        let kinds = outputPortTypes.map(Self.kind(ofPortType:))
        guard let first = Self.allByPriority.first(where: kinds.contains) else { return nil }
        self = first
    }

    /// Like `init(outputPortTypes:)`, but for the time without an active
    /// session: then the route still shows the built-in speaker, although
    /// the session will play through the receiver if the speaker setting is
    /// off. Built-in outputs are therefore taken from the setting; without
    /// outputs the built-in output of the setting is assumed.
    public static func expected(outputPortTypes: [String], preferSpeaker: Bool) -> PlaybackRoute {
        switch PlaybackRoute(outputPortTypes: outputPortTypes) {
        case .bluetooth?: .bluetooth
        case .wired?: .wired
        case .speaker?, .receiver?, nil: preferSpeaker ? .speaker : .receiver
        }
    }

    private static let allByPriority: [PlaybackRoute] = [.bluetooth, .wired, .speaker, .receiver]

    private static func kind(ofPortType portType: String) -> PlaybackRoute {
        switch portType {
        case "BluetoothHFP", "BluetoothA2DPOutput", "BluetoothLE": .bluetooth
        case "Speaker": .speaker
        case "Receiver": .receiver
        default: .wired
        }
    }
}

/// Slider positions of all playback routes.
public struct PlaybackLevels: Sendable, Equatable {
    private var levels: [PlaybackRoute: Double]

    /// Missing routes get their default.
    public init(_ levels: [PlaybackRoute: Double] = [:]) {
        self.levels = levels
    }

    public subscript(route: PlaybackRoute) -> Double {
        get { min(1, max(0, levels[route] ?? route.defaultLevel)) }
        set { levels[route] = min(1, max(0, newValue)) }
    }

    /// Boost and attenuation for a route (see `PlaybackVolume.gain(forLevel:route:)`).
    public func gain(for route: PlaybackRoute) -> PlaybackGain {
        PlaybackVolume.gain(forLevel: self[route], route: route)
    }
}
