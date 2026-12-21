// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI
import UIKit

/// Equalizer for the transmitted voice, one profile per kind of
/// microphone input, and the measurement recording.
struct TransmitEqualizerView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.Key.transmitEQEnabled) private var enabled = AppSettings.Default.transmitEQEnabled
    @State private var profiles = AppSettings.transmitEQProfiles
    /// Profile being edited; `nil` follows the active input.
    @State private var editedRoute: TransmitInputRoute?
    @State private var recorder = TransmitMeasurementRecorder()

    private var route: TransmitInputRoute { editedRoute ?? model.inputRoute }

    var body: some View {
        Form {
            Section {
                Toggle("Equalizer", isOn: $enabled)
                Text("Profile: \(Self.name(of: model.inputRoute))")
                Picker("Edit", selection: Binding(get: { route }, set: { editedRoute = $0 })) {
                    ForEach(TransmitInputRoute.allCases, id: \.self) { route in
                        Text(Self.name(of: route)).tag(route)
                    }
                }
            } footer: {
                Text("Each kind of microphone input has its own settings; the profile of the current input applies immediately, also while transmitting.")
            }

            Group {
                Section("High-Pass") {
                    Toggle("High-Pass", isOn: eq.highPassEnabled)
                    if eq.wrappedValue.highPassEnabled {
                        FrequencyRow(value: eq.highPassFrequency, range: TransmitEQ.highPassFrequencyRange)
                    }
                }
                Section("Low Shelf") {
                    FrequencyRow(value: eq.lowShelf.frequency, range: TransmitEQ.lowShelfFrequencyRange)
                    GainRow(value: eq.lowShelf.gain)
                }
                ForEach(0..<TransmitEQ.peakCount, id: \.self) { index in
                    Section {
                        FrequencyRow(value: eq.peaks[index].frequency, range: TransmitEQ.peakFrequencyRange)
                        GainRow(value: eq.peaks[index].gain)
                        QRow(value: eq.peaks[index].q)
                    } header: {
                        Text("Band \(index + 1)")
                    }
                }
                Section("High Shelf") {
                    FrequencyRow(value: eq.highShelf.frequency, range: TransmitEQ.highShelfFrequencyRange)
                    GainRow(value: eq.highShelf.gain)
                }
                Section {
                    Button("Reset", role: .destructive) {
                        eq.wrappedValue = TransmitEQProfiles.defaultEqualizer(for: route)
                    }
                    .disabled(eq.wrappedValue == TransmitEQProfiles.defaultEqualizer(for: route).normalized)
                } footer: {
                    Text("Resets the edited profile to its default.")
                }
            }
            .disabled(recorder.isBusy)

            Section {
                Button {
                    recorder.start(model: model)
                } label: {
                    Label("Measurement Recording (20 s)", systemImage: "waveform.badge.mic")
                }
                .disabled(recorder.isBusy)
                if let status = statusText {
                    Text(status)
                        .monospacedDigit()
                        .foregroundStyle(isFailure ? .red : .secondary)
                }
            } header: {
                Text("Measurement")
            } footer: {
                Text("Records 20 s of the microphone signal as it arrives and as it is sent (after equalizer and transmit volume), with the input route and the settings. Speak normally while it runs. Without a connection the microphone is started only for the measurement; nothing is sent. Files: Files app > On My iPhone > Mumble > Measurements.")
            }
        }
        .navigationTitle("Transmit Equalizer")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.refreshInputRoute() }
        .onChange(of: enabled) { model.transmitSettingsChanged() }
    }

    /// The edited profile; changes are stored and applied at once.
    private var eq: Binding<TransmitEQ> {
        Binding {
            profiles[route].normalized
        } set: { newValue in
            profiles[route] = newValue.normalized
            AppSettings.transmitEQProfiles = profiles
            model.transmitSettingsChanged()
        }
    }

    private var statusText: String? {
        switch recorder.state {
        case .idle: nil
        case .starting: String(localized: "Starting microphone…")
        case .recording(let remaining): String(localized: "Recording… \(remaining) s")
        case .saving: String(localized: "Saving…")
        case .saved(let name): String(localized: "Saved: Measurements/\(name)")
        case .failed(let message): message
        }
    }

    private var isFailure: Bool {
        if case .failed = recorder.state { return true }
        return false
    }

    static func name(of route: TransmitInputRoute) -> String {
        switch route {
        case .bluetooth: String(localized: "Bluetooth Microphone")
        case .builtIn:
            UIDevice.current.userInterfaceIdiom == .pad
                ? String(localized: "iPad Microphone") : String(localized: "iPhone Microphone")
        case .wired: String(localized: "Wired")
        }
    }
}

/// Logarithmic slider between the bounds of `range`.
private func logarithmic(_ value: Binding<Double>, _ range: ClosedRange<Double>,
                         round: @escaping (Double) -> Double) -> Binding<Double> {
    let ratio = log(range.upperBound / range.lowerBound)
    return Binding {
        log(min(range.upperBound, max(range.lowerBound, value.wrappedValue)) / range.lowerBound) / ratio
    } set: { position in
        value.wrappedValue = round(range.lowerBound * exp(position * ratio))
    }
}

private struct FrequencyRow: View {
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        VStack(alignment: .leading) {
            LabeledContent("Frequency", value: Self.format(value))
            Slider(value: logarithmic($value, range, round: Self.round), in: 0...1)
                .accessibilityLabel("Frequency")
                .accessibilityValue(Self.format(value))
        }
    }

    static func round(_ frequency: Double) -> Double {
        let step: Double = frequency >= 2_000 ? 50 : frequency >= 500 ? 10 : frequency >= 100 ? 5 : 1
        return (frequency / step).rounded() * step
    }

    static func format(_ frequency: Double) -> String {
        frequency >= 1_000 ? String(format: "%.2f kHz", frequency / 1_000) : String(format: "%.0f Hz", frequency)
    }
}

private struct GainRow: View {
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading) {
            LabeledContent("Gain", value: String(format: "%+.1f dB", value))
            Slider(value: $value, in: TransmitEQ.gainRange, step: 0.5)
                .accessibilityLabel("Gain")
                .accessibilityValue(String(format: "%+.1f dB", value))
        }
    }
}

private struct QRow: View {
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading) {
            LabeledContent("Q", value: String(format: "%.2f", value))
            Slider(value: logarithmic($value, TransmitEQ.qRange, round: { ($0 * 20).rounded() / 20 }), in: 0...1)
                .accessibilityLabel("Q")
                .accessibilityValue(String(format: "%.2f", value))
        }
    }
}
