// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Sendeleiste unten: Modus, Pegel, Sprechtaste, stumm/taub.
struct TransmitPanel: View {
    @Environment(AppModel.self) private var model
    @State private var showSettings = false

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 12) {
            HStack {
                Picker("Sendemodus", selection: $model.transmitMode) {
                    Text("PTT").tag(TransmitMode.pushToTalk)
                    Text("Stimme").tag(TransmitMode.voiceActivation)
                    Text("Dauernd").tag(TransmitMode.continuous)
                }
                .pickerStyle(.segmented)
                Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel("Sendeeinstellungen")
            }

            LevelMeter(level: model.inputLevel,
                       threshold: model.transmitMode == .voiceActivation ? model.vadThreshold : nil,
                       active: model.isTransmitting)

            HStack(spacing: 16) {
                ToggleIconButton(isOn: model.isSelfMuted, on: "mic.slash.fill", off: "mic.fill",
                                 label: model.isSelfMuted ? "Stumm aus" : "Stumm") { model.toggleSelfMute() }
                PushToTalkButton()
                ToggleIconButton(isOn: model.isSelfDeafened, on: "speaker.slash.fill", off: "speaker.wave.2.fill",
                                 label: model.isSelfDeafened ? "Taub aus" : "Taub") { model.toggleSelfDeaf() }
            }
            if !model.microphoneAvailable {
                Text("Mikrofon nicht verfügbar – nur Empfang")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.bar)
        .sheet(isPresented: $showSettings) { TransmitSettingsView() }
    }
}

/// Großer Knopf: halten zum Sprechen. In den anderen Modi zeigt er nur an,
/// ob gesendet wird.
private struct PushToTalkButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isPTT = model.transmitMode == .pushToTalk
        let enabled = model.microphoneAvailable && !model.isSelfMuted
        ZStack {
            Circle()
                .fill(model.isTransmitting ? Color.red : (isPTT && enabled ? Color.accentColor : Color.gray.opacity(0.4)))
            VStack(spacing: 4) {
                Image(systemName: model.isTransmitting ? "waveform" : "mic.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .symbolEffect(.variableColor.iterative, isActive: model.isTransmitting)
                Text(caption(isPTT: isPTT))
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(.white)
        }
        .frame(width: 120, height: 120)
        .scaleEffect(model.isPushToTalkPressed ? 0.94 : 1)
        .animation(.easeOut(duration: 0.1), value: model.isPushToTalkPressed)
        .contentShape(Circle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in if isPTT && enabled { model.setPushToTalk(true) } }
                .onEnded { _ in model.setPushToTalk(false) }
        )
        .sensoryFeedback(.impact, trigger: model.isPushToTalkPressed)
        .accessibilityElement()
        .accessibilityLabel("Sprechtaste")
        .accessibilityValue(model.isTransmitting ? "sendet" : "aus")
        .accessibilityHint(isPTT ? "Doppeltippen und halten zum Sprechen" : "Zeigt an, ob gesendet wird")
        .accessibilityAddTraits(.isButton)
    }

    private func caption(isPTT: Bool) -> String {
        if model.isSelfMuted { return "Stumm" }
        if model.isTransmitting { return "Sendet" }
        return isPTT ? "Halten" : "Bereit"
    }
}

private struct ToggleIconButton: View {
    let isOn: Bool
    let on: String
    let off: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: isOn ? on : off)
                    .font(.title2)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(isOn ? Color.red.opacity(0.2) : Color.secondary.opacity(0.15)))
                    .foregroundStyle(isOn ? .red : .primary)
                Text(label).font(.caption2)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Pegelanzeige von -60 bis 0 dBFS, optional mit Schwelle der
/// Sprachaktivierung.
private struct LevelMeter: View {
    let level: Float
    let threshold: Float?
    let active: Bool

    private static let range: ClosedRange<Float> = -60...0

    private static func fraction(_ value: Float) -> CGFloat {
        CGFloat((min(range.upperBound, max(range.lowerBound, value)) - range.lowerBound)
                / (range.upperBound - range.lowerBound))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(active ? Color.red : Color.green)
                    .frame(width: geometry.size.width * Self.fraction(level))
                    .animation(.linear(duration: 0.05), value: level)
                if let threshold {
                    Rectangle()
                        .fill(Color.primary)
                        .frame(width: 2)
                        .offset(x: geometry.size.width * Self.fraction(threshold) - 1)
                }
            }
        }
        .frame(height: 10)
        .accessibilityElement()
        .accessibilityLabel("Mikrofonpegel")
        .accessibilityValue(String(format: "%.0f dB", level))
    }
}

/// Bitrate, Paketlänge, Sprachaktivierung, Audiooptionen.
struct TransmitSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Picker("Bitrate", selection: $model.bitrateKbps) {
                        ForEach([16, 24, 32, 40, 48, 64, 96], id: \.self) { Text("\($0) kbit/s").tag($0) }
                    }
                    Picker("Paketlänge", selection: $model.packetMilliseconds) {
                        ForEach([10, 20, 40, 60], id: \.self) { Text("\($0) ms").tag($0) }
                    }
                    if let bitrate = model.effectiveBitrate, let packet = model.effectivePacketMilliseconds {
                        LabeledContent("Effektiv", value: String(format: "%.0f kbit/s, %ld ms", Double(bitrate) / 1_000, packet))
                    }
                    if let limit = model.bandwidthLimit {
                        LabeledContent("Grenze des Servers", value: String(format: "%.0f kbit/s", Double(limit) / 1_000))
                    }
                } header: {
                    Text("Opus")
                } footer: {
                    Text("Liegen Bitrate und Paket-Overhead über der Grenze des Servers, werden Pakete länger und die Bitrate sinkt automatisch.")
                }
                Section {
                    VStack(alignment: .leading) {
                        Text(String(format: "Schwelle %.0f dBFS", model.vadThreshold))
                        Slider(value: $model.vadThreshold, in: -70 ... -10, step: 1)
                    }
                    Stepper("Haltezeit \(model.vadHoldMilliseconds) ms", value: $model.vadHoldMilliseconds,
                            in: 0...2_000, step: 50)
                    LevelMeter(level: model.inputLevel, threshold: model.vadThreshold, active: model.isTransmitting)
                } header: {
                    Text("Sprachaktivierung")
                } footer: {
                    Text("Gesendet wird, wenn der Pegel über der Schwelle und mindestens 10 dB über dem Grundrauschen liegt.")
                }
                Section {
                    Toggle("Echounterdrückung (Voice Processing)", isOn: $model.voiceProcessing)
                    Toggle("Aufnahme mit geringer Latenz", isOn: $model.lowLatencyCapture)
                } header: {
                    Text("Audio")
                } footer: {
                    Text("Wirkt beim nächsten Verbinden. Ohne geringe Latenz wird ein Tap mit etwa 100 ms Puffer verwendet.")
                }
            }
            .navigationTitle("Senden")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
    }
}
