// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Transmit bar at the bottom: mode, level, push-to-talk button, mute/deafen.
struct TransmitPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppSettings.Key.transmitMode) private var transmitMode = AppSettings.Default.transmitMode
    @AppStorage(AppSettings.Key.vadThreshold) private var vadThreshold = AppSettings.Default.vadThreshold

    var body: some View {
        VStack(spacing: 12) {
            Picker("Transmit Mode", selection: $transmitMode) {
                Text("PTT").tag(TransmitMode.pushToTalk.rawValue)
                Text("Voice").tag(TransmitMode.voiceActivation.rawValue)
                Text("Continuous").tag(TransmitMode.continuous.rawValue)
            }
            .pickerStyle(.segmented)
            .onChange(of: transmitMode) { model.settingsChanged() }

            LevelMeter(level: model.inputLevel,
                       threshold: transmitMode == TransmitMode.voiceActivation.rawValue ? Float(vadThreshold) : nil,
                       active: model.isTransmitting)

            HStack(spacing: 16) {
                ToggleIconButton(isOn: model.isSelfMuted, on: "mic.slash.fill", off: "mic.fill",
                                 label: model.isSelfMuted ? String(localized: "Unmute") : String(localized: "Mute")) { model.toggleSelfMute() }
                PushToTalkButton(isPushToTalk: transmitMode == TransmitMode.pushToTalk.rawValue)
                ToggleIconButton(isOn: model.isSelfDeafened, on: "speaker.slash.fill", off: "speaker.wave.2.fill",
                                 label: model.isSelfDeafened ? String(localized: "Undeafen") : String(localized: "Deafen")) { model.toggleSelfDeaf() }
            }
            if !model.microphoneAvailable {
                Text("Microphone not available – receive only")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.bar)
    }
}

/// Large button: hold to talk. In the other modes it only shows whether
/// transmitting is in progress.
private struct PushToTalkButton: View {
    @Environment(AppModel.self) private var model
    let isPushToTalk: Bool

    var body: some View {
        let isPTT = isPushToTalk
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
        .accessibilityLabel("Push to Talk")
        .accessibilityValue(model.isTransmitting ? Text("transmitting") : Text("off"))
        .accessibilityHint(isPTT ? Text("Double-tap and hold to talk") : Text("Shows whether transmitting"))
        .accessibilityAddTraits(.isButton)
    }

    private func caption(isPTT: Bool) -> String {
        if model.isSelfMuted { return String(localized: "Muted") }
        if model.isTransmitting { return String(localized: "Transmitting") }
        return isPTT ? String(localized: "Hold") : String(localized: "Ready")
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

/// Level meter from -60 to 0 dBFS, optionally with the voice activation
/// threshold.
struct LevelMeter: View {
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
        .accessibilityLabel("Microphone Level")
        .accessibilityValue(Text(verbatim: String(format: "%.0f dB", level)))
    }
}
