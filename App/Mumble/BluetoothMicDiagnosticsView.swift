// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import SwiftUI
import UIKit

/// Test screen for Bluetooth LE hand microphones: find, connect, subscribe
/// to everything and watch what arrives while pressing PTT. Push to talk
/// via the hand microphone is paused while the screen is open, so that the
/// two do not poll and acknowledge at the same time.
struct BluetoothMicDiagnosticsView: View {
    @Environment(AppModel.self) private var model
    @State private var diagnostics = BluetoothMicDiagnostics()
    @State private var hexInput = "00 0A 03 00"

    var body: some View {
        List {
            Section {
                LastPacketView(packet: diagnostics.lastPacket, count: diagnostics.packetCount)
            } header: {
                Text("Last Packet")
            } footer: {
                Text("Connect to the microphone, then press the PTT button. Every received packet appears here and in the log.")
            }

            Section {
                LabeledContent("Bluetooth", value: diagnostics.bluetoothState)
                Button(diagnostics.isScanning ? "Stop Search" : "Search") {
                    if diagnostics.isScanning { diagnostics.stopScan() } else { diagnostics.startScan() }
                }
                Toggle("Show All Devices", isOn: Binding(get: { diagnostics.showAllDevices },
                                                         set: { diagnostics.setShowAllDevices($0) }))
                ForEach(diagnostics.visibleDevices) { device in
                    Button { diagnostics.connect(device.id) } label: {
                        DeviceRow(device: device, isConnected: diagnostics.connectedID == device.id)
                    }
                }
                if diagnostics.visibleDevices.isEmpty {
                    Text("No devices found")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Devices")
            }

            Section {
                LabeledContent("Status", value: diagnostics.connectionStatus)
                if diagnostics.connectedID != nil {
                    Button("Disconnect", role: .destructive) { diagnostics.disconnect() }
                }
                Button("Send GAIA Test") { diagnostics.sendProbe() }
                Button("Register Key Events") { diagnostics.registerEvents() }
                Button("Read 1102/1103") { diagnostics.readResponseAndData() }
                Toggle("Continuous Read", isOn: Binding(get: { diagnostics.isPolling },
                                                        set: { diagnostics.setPolling($0) }))
                HStack {
                    TextField("Hex bytes to 1101", text: $hexInput)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button("Send") { diagnostics.writeHex(hexInput) }
                        .buttonStyle(.borderless)
                }
            } header: {
                Text("Actions")
            } footer: {
                Text("Buttons that send write to characteristic 1101 of the GAIA service. Push to talk via the hand microphone is paused while this screen is open.")
            }
            .disabled(diagnostics.connectedID == nil)

            Section {
                ForEach(diagnostics.lines.suffix(400).reversed()) { line in
                    Text(verbatim: line.text)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
            } header: {
                Text("Log")
            }
        }
        .navigationTitle("Bluetooth Microphone")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { UIPasteboard.general.string = diagnostics.logText } label: {
                    Label("Copy Log", systemImage: "doc.on.doc")
                }
                Button(role: .destructive) { diagnostics.clearLog() } label: {
                    Label("Clear Log", systemImage: "trash")
                }
            }
        }
        .onAppear {
            model.bluetoothMic.setPaused(true)
            diagnostics.start()
        }
        .onDisappear {
            diagnostics.stop()
            model.bluetoothMic.setPaused(false)
        }
    }
}

private struct LastPacketView: View {
    let packet: BluetoothMicDiagnostics.Packet?
    let count: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let packet {
                Text(verbatim: "\(packet.time)  \(packet.characteristic)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(verbatim: packet.hex)
                    .font(.title2.monospaced().bold())
                    .lineLimit(3)
                    .minimumScaleFactor(0.5)
                if let decoded = packet.decoded {
                    Text(verbatim: decoded)
                        .font(.footnote.monospaced())
                }
            } else {
                Text("No packet received yet")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            Text("Packets: \(count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 100, alignment: .leading)
        .padding(.vertical, 4)
        .id(count)
        .transition(.opacity)
        .animation(.easeOut(duration: 0.2), value: count)
    }
}

private struct DeviceRow: View {
    let device: BluetoothMicDiagnostics.FoundPeripheral
    let isConnected: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: device.name)
                    .foregroundStyle(.primary)
                Text(verbatim: device.id.uuidString)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                if device.alreadyConnected || device.advertisesGAIA {
                    Text(verbatim: [device.alreadyConnected ? "system" : nil, device.advertisesGAIA ? "GAIA" : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let rssi = device.rssi {
                Text(verbatim: "\(rssi) dBm")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            if isConnected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }
}
