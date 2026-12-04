// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleKit
import SwiftUI

/// Einstellungen: Senden, Sprachaktivierung, Audio, Hinweistöne,
/// Zertifikate, bekannte Server, Protokoll.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @AppStorage(AppSettings.Key.transmitMode) private var transmitMode = AppSettings.Default.transmitMode
    @AppStorage(AppSettings.Key.bitrateKbps) private var bitrateKbps = AppSettings.Default.bitrateKbps
    @AppStorage(AppSettings.Key.packetMilliseconds) private var packetMilliseconds = AppSettings.Default.packetMilliseconds
    @AppStorage(AppSettings.Key.vadThreshold) private var vadThreshold = AppSettings.Default.vadThreshold
    @AppStorage(AppSettings.Key.vadHoldMilliseconds) private var vadHoldMilliseconds = AppSettings.Default.vadHoldMilliseconds
    @AppStorage(AppSettings.Key.voiceProcessing) private var voiceProcessing = AppSettings.Default.voiceProcessing
    @AppStorage(AppSettings.Key.lowLatencyCapture) private var lowLatencyCapture = AppSettings.Default.lowLatencyCapture
    @AppStorage(AppSettings.Key.preferSpeaker) private var preferSpeaker = AppSettings.Default.preferSpeaker
    @AppStorage(AppSettings.Key.playbackVolume) private var playbackVolume = AppSettings.Default.playbackVolume
    @AppStorage(AppSettings.Key.notificationSounds) private var notificationSounds = AppSettings.Default.notificationSounds
    @AppStorage(AppSettings.Key.headsetButtonPushToTalk) private var headsetButton = AppSettings.Default.headsetButtonPushToTalk
    @AppStorage(AppSettings.Key.transmitTimeLimitSeconds) private var transmitTimeLimit = AppSettings.Default.transmitTimeLimitSeconds

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Sendemodus", selection: $transmitMode) {
                        Text("Sprechtaste").tag(TransmitMode.pushToTalk.rawValue)
                        Text("Sprachaktivierung").tag(TransmitMode.voiceActivation.rawValue)
                        Text("Dauernd").tag(TransmitMode.continuous.rawValue)
                    }
                    Picker("Bitrate", selection: $bitrateKbps) {
                        ForEach(AppSettings.bitrates, id: \.self) { Text("\($0) kbit/s").tag($0) }
                    }
                    Picker("Paketlänge", selection: $packetMilliseconds) {
                        ForEach(AppSettings.packetLengths, id: \.self) { Text("\($0) ms").tag($0) }
                    }
                    if let bitrate = model.effectiveBitrate, let packet = model.effectivePacketMilliseconds {
                        LabeledContent("Effektiv", value: String(format: "%.0f kbit/s, %ld ms", Double(bitrate) / 1_000, packet))
                    }
                    if let limit = model.bandwidthLimit {
                        LabeledContent("Grenze des Servers", value: String(format: "%.0f kbit/s", Double(limit) / 1_000))
                    }
                } header: {
                    Text("Senden")
                } footer: {
                    Text("Liegen Bitrate und Paket-Overhead über der Grenze des Servers, werden Pakete länger und die Bitrate sinkt automatisch.")
                }

                Section {
                    VStack(alignment: .leading) {
                        Text(String(format: "Schwelle %.0f dBFS", vadThreshold))
                        Slider(value: $vadThreshold, in: -70 ... -10, step: 1)
                            .accessibilityLabel("Schwelle")
                    }
                    Stepper("Haltezeit \(vadHoldMilliseconds) ms", value: $vadHoldMilliseconds, in: 0...2_000, step: 50)
                    if model.connectionState == .connected {
                        LevelMeter(level: model.inputLevel, threshold: Float(vadThreshold), active: model.isTransmitting)
                    }
                } header: {
                    Text("Sprachaktivierung")
                } footer: {
                    Text("Gesendet wird, wenn der Pegel über der Schwelle und mindestens 10 dB über dem Grundrauschen liegt; nach der Haltezeit Stille endet die Übertragung.")
                }

                Section {
                    VStack(alignment: .leading) {
                        Text("Lautstärke \(Int((playbackVolume * 100).rounded())) %")
                        Slider(value: $playbackVolume, in: 0...1, step: 0.05)
                            .accessibilityLabel("Lautstärke")
                    }
                    Toggle("Echounterdrückung", isOn: $voiceProcessing)
                    Toggle("Lautsprecher statt Hörmuschel", isOn: $preferSpeaker)
                    Toggle("Aufnahme mit geringer Latenz", isOn: $lowLatencyCapture)
                } header: {
                    Text("Audio")
                } footer: {
                    Text("Echounterdrückung, Lautsprecher und Aufnahmeart wirken beim nächsten Verbinden. Ohne geringe Latenz wird ein Tap mit etwa 100 ms Puffer verwendet.")
                }

                Section {
                    Toggle("Headset-Taste schaltet Senden", isOn: $headsetButton)
                    Picker("Höchstdauer", selection: $transmitTimeLimit) {
                        ForEach(AppSettings.transmitTimeLimits, id: \.self) { seconds in
                            Text(Self.describeLimit(seconds)).tag(seconds)
                        }
                    }
                    if SystemPushToTalk.isAvailable {
                        Label("Systemsprechtaste auf dem Sperrbildschirm aktiv", systemImage: "lock.iphone")
                            .font(.footnote)
                    }
                } header: {
                    Text("Sprechtaste außerhalb der App")
                } footer: {
                    Text("Im Modus Sprechtaste: Die Taste am Bluetooth-Headset oder an der Kopfhörer-Fernbedienung schaltet Senden ein und wieder aus, auch bei gesperrtem Bildschirm. Ebenso der Kurzbefehl „Sprechen ein/aus“ (Siri, Kurzbefehle-App, Aktionstaste). Nach der Höchstdauer endet Senden von selbst.")
                }

                Section {
                    Toggle("Hinweistöne", isOn: $notificationSounds)
                } footer: {
                    Text("Kurzer Ton bei Textnachrichten und wenn jemand deinen Kanal betritt oder verlässt.")
                }

                Section {
                    NavigationLink { CertificatesView() } label: {
                        Label("Zertifikate", systemImage: "person.text.rectangle")
                    }
                    NavigationLink { KnownServersView() } label: {
                        Label("Bekannte Serverzertifikate", systemImage: "lock.shield")
                    }
                    NavigationLink { LogView() } label: {
                        Label("Protokoll", systemImage: "doc.text")
                    }
                }

                Section {
                    LabeledContent("Version", value: AppLog.deviceSummary)
                        .font(.footnote)
                }
            }
            .navigationTitle("Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
            .onChange(of: transmitMode) { model.settingsChanged() }
            .onChange(of: bitrateKbps) { model.settingsChanged() }
            .onChange(of: packetMilliseconds) { model.settingsChanged() }
            .onChange(of: vadThreshold) { model.settingsChanged() }
            .onChange(of: vadHoldMilliseconds) { model.settingsChanged() }
            .onChange(of: playbackVolume) { model.settingsChanged() }
            .onChange(of: headsetButton) { model.settingsChanged() }
            .onChange(of: transmitTimeLimit) { model.settingsChanged() }
        }
    }

    private static func describeLimit(_ seconds: Int) -> String {
        switch seconds {
        case 0: "keine"
        case ..<60: "\(seconds) s"
        default: "\(seconds / 60) min"
        }
    }
}

/// Gespeicherte Fingerabdrücke von Serverzertifikaten (Vertrauen beim
/// ersten Kontakt) ansehen und löschen.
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
                        model.log.add("Serverzertifikat für \(entry.host):\(entry.port) vergessen")
                    }
                    reload()
                }
            } footer: {
                Text("Nach dem Löschen fragt die App beim nächsten Verbinden wieder nach, ob dem Zertifikat vertraut wird.")
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("Keine gespeicherten Zertifikate", systemImage: "lock.shield")
            }
        }
        .navigationTitle("Serverzertifikate")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Alle löschen", role: .destructive) { confirmRemoveAll = true }
                    .disabled(entries.isEmpty)
            }
        }
        .confirmationDialog("Alle gespeicherten Serverzertifikate löschen?", isPresented: $confirmRemoveAll,
                            titleVisibility: .visible) {
            Button("Alle löschen", role: .destructive) {
                model.trustStore.removeAll()
                model.log.add("Alle Serverzertifikate vergessen")
                reload()
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        entries = model.trustStore.allEntries()
    }
}
