// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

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
                .fill(showsActive ? Color.red : (isPTT && enabled ? Color.accentColor : Color.gray.opacity(0.4)))
            VStack(spacing: 4) {
                Image(systemName: showsActive ? "waveform" : "mic.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .symbolEffect(.variableColor.iterative, isActive: model.isTransmitting)
                Text(caption(isPTT: isPTT))
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(.white)
        }
        .frame(width: 120, height: 120)
        .scaleEffect(model.isPushToTalkPressed ? 0.94 : 1)
        .transaction { $0.animation = nil }
        .contentShape(Circle())
        .overlay {
            // UIKit touch handling: the panel sits in the list's safe area,
            // where SwiftUI gestures only start after the scroll view's
            // touch delay. `TouchDownArea` gets the touch at once.
            TouchDownArea { pressed in
                if pressed {
                    if isPTT && enabled { model.setPushToTalk(true) }
                } else {
                    model.setPushToTalk(false)
                }
            }
            .clipShape(Circle())
        }
        .sensoryFeedback(.impact, trigger: model.isPushToTalkPressed)
        .accessibilityElement()
        .accessibilityLabel("Push to Talk")
        .accessibilityValue(model.isTransmitting ? Text("transmitting") : Text("off"))
        .accessibilityHint(isPTT ? Text("Double-tap and hold to talk") : Text("Shows whether transmitting"))
        .accessibilityAddTraits(.isButton)
    }

    /// Red as soon as the button is held, without waiting for the
    /// transmitter's next status poll.
    private var showsActive: Bool { model.isTransmitting || model.isPushToTalkPressed }

    private func caption(isPTT: Bool) -> String {
        if model.isSelfMuted { return String(localized: "Muted") }
        if showsActive { return String(localized: "Transmitting") }
        return isPTT ? String(localized: "Hold") : String(localized: "Ready")
    }
}

/// Reports touch-down and touch-up (or cancel) without delay.
private struct TouchDownArea: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        let coordinator = context.coordinator
        view.addGestureRecognizer(TouchDownRecognizer { [weak coordinator] pressed in
            coordinator?.setPressed(pressed)
        })
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onChange = onChange
    }

    /// Removed while held (e.g. the panel disappears on a connection
    /// loss): the recognizer reports no end any more, so release here.
    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.setPressed(false)
    }

    @MainActor
    final class Coordinator {
        var onChange: (Bool) -> Void
        private var pressed = false

        init(onChange: @escaping (Bool) -> Void) { self.onChange = onChange }

        func setPressed(_ pressed: Bool) {
            guard pressed != self.pressed else { return }
            self.pressed = pressed
            onChange(pressed)
        }
    }
}

/// Reports the first touch directly from the touch events. A target action
/// (e.g. of a `UILongPressGestureRecognizer`) comes too late here even
/// without a minimum duration: the draggable users in the list install a
/// drag interaction on the surrounding hosting view, and UIKit holds back
/// the actions of other recognizers until its lift gesture has failed.
/// Only watches: never recognizes anything itself and never prevents or
/// delays other recognizers.
private final class TouchDownRecognizer: UIGestureRecognizer {
    private let onChange: (Bool) -> Void
    private var touch: UITouch?

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            if self.touch == nil {
                self.touch = touch
                onChange(true)
            } else {
                // Further fingers neither press nor release.
                ignore(touch, for: event)
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches) }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { finish(touches) }

    private func finish(_ touches: Set<UITouch>) {
        guard let touch, touches.contains(touch) else { return }
        release()
        state = .failed
    }

    /// Also called when UIKit ends the recognizer without a touch event.
    override func reset() {
        super.reset()
        release()
    }

    private func release() {
        guard touch != nil else { return }
        touch = nil
        onChange(false)
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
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
