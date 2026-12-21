// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Settings: transmitting, voice activation, audio, notification sounds,
/// certificates, known servers, log.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @AppStorage(AppSettings.Key.transmitMode) private var transmitMode = AppSettings.Default.transmitMode
    @AppStorage(AppSettings.Key.bitrateKbps) private var bitrateKbps = AppSettings.Default.bitrateKbps
    @AppStorage(AppSettings.Key.packetMilliseconds) private var packetMilliseconds = AppSettings.Default.packetMilliseconds
    @AppStorage(AppSettings.Key.transmitVolumeLevel) private var transmitVolume = AppSettings.Default.transmitVolumeLevel
    @AppStorage(AppSettings.Key.vadThreshold) private var vadThreshold = AppSettings.Default.vadThreshold
    @AppStorage(AppSettings.Key.vadHoldMilliseconds) private var vadHoldMilliseconds = AppSettings.Default.vadHoldMilliseconds
    @AppStorage(AppSettings.Key.voiceProcessing) private var voiceProcessing = AppSettings.Default.voiceProcessing
    @AppStorage(AppSettings.Key.lowLatencyCapture) private var lowLatencyCapture = AppSettings.Default.lowLatencyCapture
    @AppStorage(AppSettings.Key.preferSpeaker) private var preferSpeaker = AppSettings.Default.preferSpeaker
    @AppStorage(AppSettings.Key.playbackVolumeLevel(for: .bluetooth))
    private var bluetoothVolume = PlaybackRoute.bluetooth.defaultLevel
    @AppStorage(AppSettings.Key.playbackVolumeLevel(for: .speaker))
    private var speakerVolume = PlaybackRoute.speaker.defaultLevel
    @AppStorage(AppSettings.Key.playbackVolumeLevel(for: .receiver))
    private var receiverVolume = PlaybackRoute.receiver.defaultLevel
    @AppStorage(AppSettings.Key.playbackVolumeLevel(for: .wired))
    private var wiredVolume = PlaybackRoute.wired.defaultLevel
    @AppStorage(AppSettings.Key.notificationSounds) private var notificationSounds = AppSettings.Default.notificationSounds
    @AppStorage(AppSettings.Key.headsetButtonPushToTalk) private var headsetButton = AppSettings.Default.headsetButtonPushToTalk
    @AppStorage(AppSettings.Key.bluetoothMicPushToTalk) private var bluetoothMic = AppSettings.Default.bluetoothMicPushToTalk
    @AppStorage(AppSettings.Key.transmitTimeLimitSeconds) private var transmitTimeLimit = AppSettings.Default.transmitTimeLimitSeconds

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Transmit Mode", selection: $transmitMode) {
                        Text("Push to Talk").tag(TransmitMode.pushToTalk.rawValue)
                        Text("Voice Activation").tag(TransmitMode.voiceActivation.rawValue)
                        Text("Continuous").tag(TransmitMode.continuous.rawValue)
                    }
                    VStack(alignment: .leading) {
                        Text("Transmit Volume \(Int((transmitVolume * 100).rounded())) %")
                        Slider(value: $transmitVolume, in: 0...1, step: 0.01)
                            .accessibilityLabel("Transmit Volume")
                    }
                    Picker("Bitrate", selection: $bitrateKbps) {
                        ForEach(AppSettings.bitrates, id: \.self) { Text(verbatim: "\($0) kbit/s").tag($0) }
                    }
                    Picker("Packet Length", selection: $packetMilliseconds) {
                        ForEach(AppSettings.packetLengths, id: \.self) { Text(verbatim: "\($0) ms").tag($0) }
                    }
                    if let bitrate = model.effectiveBitrate, let packet = model.effectivePacketMilliseconds {
                        LabeledContent("Effective", value: String(format: "%.0f kbit/s, %ld ms", Double(bitrate) / 1_000, packet))
                    }
                    if let limit = model.bandwidthLimit {
                        LabeledContent("Server Limit", value: String(format: "%.0f kbit/s", Double(limit) / 1_000))
                    }
                    NavigationLink { TransmitEqualizerView() } label: {
                        Label("Transmit Equalizer", systemImage: "slider.vertical.3")
                    }
                } header: {
                    Text("Transmitting")
                } footer: {
                    Text("Transmit volume: 50 % = unchanged level, 30 % is −9.6 dB, 100 % is +24 dB, 0 % sends silence; takes effect immediately, also for voice activation. If bitrate and packet overhead exceed the server limit, packets get longer and the bitrate drops automatically.")
                }

                Section {
                    VStack(alignment: .leading) {
                        Text("Threshold \(String(format: "%.0f", vadThreshold)) dBFS")
                        Slider(value: $vadThreshold, in: -70 ... -10, step: 1)
                            .accessibilityLabel("Threshold")
                    }
                    Stepper("Hold Time \(vadHoldMilliseconds) ms", value: $vadHoldMilliseconds, in: 0...2_000, step: 50)
                    if model.connectionState == .connected {
                        LevelMeter(level: model.inputLevel, threshold: Float(vadThreshold), active: model.isTransmitting)
                    }
                } header: {
                    Text("Voice Activation")
                } footer: {
                    Text("Transmitting starts when the level is above the threshold and at least 10 dB above the noise floor; after the hold time of silence the transmission ends.")
                }

                Section {
                    VStack(alignment: .leading) {
                        Text(verbatim: "\(Self.volumeTitle(model.playbackRoute)) \(Int((playbackVolume.wrappedValue * 100).rounded())) %")
                        Slider(value: playbackVolume, in: 0...1, step: 0.01)
                            .accessibilityLabel(Self.volumeTitle(model.playbackRoute))
                    }
                    Toggle("Echo Cancellation", isOn: $voiceProcessing)
                    Toggle("Speaker Instead of Receiver", isOn: $preferSpeaker)
                    Toggle("Low-Latency Recording", isOn: $lowLatencyCapture)
                } header: {
                    Text("Audio")
                } footer: {
                    Text("The volume is kept separately for Bluetooth, speaker, receiver and headphones (wired, USB and others); the slider sets the one of the current output, which applies whenever audio goes there. It follows a decibel scale over 52 dB: on the speaker 100 % is +30 dB (50 % is +4 dB), on the receiver +18 dB, on headphones +6 dB, on Bluetooth 0 dB. A limiter keeps the boost and several speakers at once from overdriving; in the upper half on the speaker it compresses. Without echo cancellation the speaker plays like media (louder, the volume buttons set the media volume) as long as no Bluetooth device is connected. Echo cancellation and recording method take effect on the next connection, the speaker setting immediately. Without low latency, a tap with a buffer of about 100 ms is used.")
                }

                Section {
                    Toggle("Headset Button Toggles Transmitting", isOn: $headsetButton)
                    Toggle("Bluetooth Hand Microphone (PTT)", isOn: $bluetoothMic)
                    if bluetoothMic {
                        LabeledContent("Hand Microphone", value: model.bluetoothMic.statusText)
                    }
                    Picker("Maximum Duration", selection: $transmitTimeLimit) {
                        ForEach(AppSettings.transmitTimeLimits, id: \.self) { seconds in
                            Text(Self.describeLimit(seconds)).tag(seconds)
                        }
                    }
                    if SystemPushToTalk.isAvailable {
                        Label("System push-to-talk button active on the Lock Screen", systemImage: "lock.iphone")
                            .font(.footnote)
                    }
                    NavigationLink { BluetoothMicDiagnosticsView() } label: {
                        Label("Test Bluetooth Microphone", systemImage: "antenna.radiowaves.left.and.right")
                    }
                } header: {
                    Text("Push to Talk Outside the App")
                } footer: {
                    Text("In Push to Talk mode, the button on a Bluetooth headset or headphone remote turns transmitting on and off again, even when the screen is locked. So does the shortcut “Talk On/Off” (Siri, Shortcuts app, Action button). After the maximum duration, transmitting stops by itself. A Bluetooth LE hand microphone (GAIA) transmits while its PTT button is held.")
                }

                Section {
                    Toggle("Notification Sounds", isOn: $notificationSounds)
                } footer: {
                    Text("A short sound for text messages and when someone enters or leaves your channel.")
                }

                Section {
                    NavigationLink { CertificatesView() } label: {
                        Label("Certificates", systemImage: "person.text.rectangle")
                    }
                    NavigationLink { KnownServersView() } label: {
                        Label("Known Server Certificates", systemImage: "lock.shield")
                    }
                    NavigationLink { LogView() } label: {
                        Label("Log", systemImage: "doc.text")
                    }
                }

                Section {
                    LabeledContent("Version", value: AppLog.deviceSummary)
                        .font(.footnote)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onChange(of: transmitMode) { model.settingsChanged() }
            .onChange(of: bitrateKbps) { model.settingsChanged() }
            .onChange(of: packetMilliseconds) { model.settingsChanged() }
            .onChange(of: transmitVolume) { model.settingsChanged() }
            .onChange(of: vadThreshold) { model.settingsChanged() }
            .onChange(of: vadHoldMilliseconds) { model.settingsChanged() }
            .onChange(of: bluetoothVolume) { model.settingsChanged() }
            .onChange(of: speakerVolume) { model.settingsChanged() }
            .onChange(of: receiverVolume) { model.settingsChanged() }
            .onChange(of: wiredVolume) { model.settingsChanged() }
            .onAppear { model.refreshPlaybackRoute() }
            .onChange(of: preferSpeaker) { model.settingsChanged() }
            .onChange(of: headsetButton) { model.settingsChanged() }
            .onChange(of: bluetoothMic) { model.settingsChanged() }
            .onChange(of: transmitTimeLimit) { model.settingsChanged() }
        }
    }

    /// Volume of the current kind of output.
    private var playbackVolume: Binding<Double> {
        switch model.playbackRoute {
        case .bluetooth: $bluetoothVolume
        case .speaker: $speakerVolume
        case .receiver: $receiverVolume
        case .wired: $wiredVolume
        }
    }

    private static func volumeTitle(_ route: PlaybackRoute) -> String {
        switch route {
        case .bluetooth: String(localized: "Volume (Bluetooth)")
        case .speaker: String(localized: "Volume (Speaker)")
        case .receiver: String(localized: "Volume (Receiver)")
        case .wired: String(localized: "Volume (Headphones)")
        }
    }

    private static func describeLimit(_ seconds: Int) -> String {
        switch seconds {
        case 0: String(localized: "None")
        case ..<60: "\(seconds) s"
        default: "\(seconds / 60) min"
        }
    }
}

/// View and delete stored fingerprints of server certificates (trust on
/// first use).
struct KnownServersView: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [TrustedServerCertificate] = []
    @State private var confirmRemoveAll = false

    var body: some View {
        List {
            Section {
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ServerAddress(host: entry.host, port: entry.port).description)
                            .font(.headline)
                        Text(entry.fingerprint)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .onDelete { offsets in
                    for index in offsets {
                        let entry = entries[index]
                        model.trustStore.setFingerprint(nil, host: entry.host, port: entry.port)
                        model.log.add("Forgot server certificate for \(entry.host):\(entry.port)")
                    }
                    reload()
                }
            } footer: {
                Text("After deleting, the app asks again on the next connection whether to trust the certificate.")
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("No Stored Certificates", systemImage: "lock.shield")
            }
        }
        .navigationTitle("Server Certificates")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Delete All", role: .destructive) { confirmRemoveAll = true }
                    .disabled(entries.isEmpty)
            }
        }
        .confirmationDialog("Delete all stored server certificates?", isPresented: $confirmRemoveAll,
                            titleVisibility: .visible) {
            Button("Delete All", role: .destructive) {
                model.trustStore.removeAll()
                model.log.add("Forgot all server certificates")
                reload()
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        entries = model.trustStore.allEntries()
    }
}
