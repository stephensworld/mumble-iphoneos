// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

@preconcurrency import CoreBluetooth
import Foundation
import MumbleKit
import Observation
import os

/// Diagnostics for Bluetooth LE hand microphones (GAIA): finds the microphone, subscribes to every
/// notifying characteristic and logs everything that arrives, so that the
/// way the PTT button is reported can be found out. Speaks the Qualcomm/CSR
/// GAIA protocol over GATT (`GAIAPacket`). Button changes are decoded with
/// the same mapping as push to talk (`HandMicrophoneButton`) and logged;
/// push to talk itself is paused while this screen is open.
@MainActor
@Observable
final class BluetoothMicDiagnostics: NSObject {
    struct FoundPeripheral: Identifiable {
        let id: UUID
        var name: String
        var rssi: Int?
        var alreadyConnected: Bool
        var advertisesGAIA: Bool
    }

    struct Line: Identifiable {
        let id = UUID()
        let text: String
    }

    struct Packet {
        let time: String
        let characteristic: String
        let hex: String
        let decoded: String?
    }

    nonisolated static let gaiaService = BluetoothMicGATT.gaiaService
    nonisolated static let gaiaCommand = BluetoothMicGATT.gaiaCommand
    nonisolated static let gaiaResponse = BluetoothMicGATT.gaiaResponse
    nonisolated static let gaiaData = BluetoothMicGATT.gaiaData
    static let batteryService = BluetoothMicGATT.batteryService
    private static let gaiaSuffix = BluetoothMicGATT.gaiaSuffix

    private(set) var bluetoothState = "–"
    private(set) var isScanning = false
    private(set) var showAllDevices = false
    private(set) var found: [FoundPeripheral] = []
    private(set) var connectedID: UUID?
    private(set) var connectionStatus = "–"
    private(set) var lines: [Line] = []
    private(set) var lastPacket: Packet?
    private(set) var packetCount = 0
    private(set) var isPolling = false

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripherals: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var gaiaCharacteristics: [CBUUID: CBCharacteristic] = [:]
    @ObservationIgnored private var lastValues: [ObjectIdentifier: Data] = [:]
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var button = HandMicrophoneButton()
    @ObservationIgnored private let logger = Logger(subsystem: "de.dl4ste.mumble", category: "BluetoothMic")
    private let maximumLines = 2_000

    // MARK: - Control

    /// Creates the central manager (asks for Bluetooth permission the
    /// first time) and looks for the microphone.
    func start() {
        guard central == nil else { return }
        log("Starting Bluetooth diagnostics")
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func stop() {
        stopPolling()
        stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    func startScan() {
        guard let central, central.state == .poweredOn else {
            log("Scan not possible, Bluetooth state \(bluetoothState)")
            return
        }
        retrieveConnected()
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
        log("Scan started (no service filter)")
    }

    func stopScan() {
        guard isScanning else { return }
        central?.stopScan()
        isScanning = false
        log("Scan stopped")
    }

    func setShowAllDevices(_ value: Bool) {
        showAllDevices = value
    }

    func connect(_ id: UUID) {
        guard let central, let target = peripherals[id] else { return }
        if let peripheral, peripheral.identifier != id {
            central.cancelPeripheralConnection(peripheral)
        }
        stopScan()
        peripheral = target
        target.delegate = self
        gaiaCharacteristics = [:]
        lastValues = [:]
        connectionStatus = "connecting"
        log("Connecting to \(target.name ?? "?") \(target.identifier.uuidString)")
        central.connect(target)
    }

    func disconnect() {
        guard let peripheral else { return }
        stopPolling()
        log("Disconnecting \(peripheral.name ?? "?")")
        central?.cancelPeripheralConnection(peripheral)
    }

    /// GET_API_VERSION and GET_APPLICATION_VERSION with the Qualcomm vendor.
    func sendProbe() {
        write([0x00, 0x0A, 0x03, 0x00])
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            write([0x00, 0x0A, 0x03, 0x04])
        }
    }

    /// REGISTER_NOTIFICATION for user action, key, AV command, device state
    /// and PIO (all PIOs). The known microphones accept only user action
    /// and PIO (`GAIAPacket.buttonRegistrations`); the others are kept here
    /// to try other microphones.
    func registerEvents() {
        let packets: [[UInt8]] = [
            [0x00, 0x0A, 0x40, 0x01, 0x0B],
            [0x00, 0x0A, 0x40, 0x01, 0x0F],
            [0x00, 0x0A, 0x40, 0x01, 0x0D],
            [0x00, 0x0A, 0x40, 0x01, 0x05],
            [0x00, 0x0A, 0x40, 0x01, 0x06, 0xFF, 0xFF, 0xFF, 0xFF],
        ]
        Task {
            for (index, packet) in packets.enumerated() {
                if index > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                write(packet)
            }
        }
    }

    func readResponseAndData() {
        for uuid in [Self.gaiaResponse, Self.gaiaData] {
            read(uuid, quiet: false)
        }
    }

    func setPolling(_ on: Bool) {
        if on { startPolling() } else { stopPolling() }
    }

    /// Writes hex text ("00 0A 03 00", "000a0300", "0x00,0x0A") to 1101.
    func writeHex(_ text: String) {
        guard let bytes = GAIAPacket.parseHex(text) else {
            log("Invalid hex input: \(text)")
            return
        }
        write(bytes)
    }

    func clearLog() {
        lines = []
        lastPacket = nil
        packetCount = 0
    }

    var logText: String {
        ([AppLog.deviceSummary] + lines.map(\.text)).joined(separator: "\n")
    }

    // MARK: - Internals

    private func startPolling() {
        guard pollTask == nil else { return }
        isPolling = true
        log("Continuous read on (60 ms, only changes are logged)")
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                for uuid in [Self.gaiaResponse, Self.gaiaData] { self.read(uuid, quiet: true) }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }

    private func stopPolling() {
        guard pollTask != nil else { return }
        pollTask?.cancel()
        pollTask = nil
        isPolling = false
        button.reset()
        log("Continuous read off")
    }

    private func read(_ uuid: CBUUID, quiet: Bool) {
        guard let peripheral, let characteristic = gaiaCharacteristics[uuid] else {
            if !quiet { log("\(Self.shortID(uuid)) not available") }
            return
        }
        if !quiet && !characteristic.properties.contains(.read) {
            log("\(Self.shortID(uuid)) has no read property, trying anyway")
        }
        peripheral.readValue(for: characteristic)
    }

    private func write(_ bytes: [UInt8]) {
        guard let peripheral, let characteristic = gaiaCharacteristics[Self.gaiaCommand] else {
            log("Write not possible, 1101 not available")
            return
        }
        let type: CBCharacteristicWriteType = characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        let data = Data(bytes)
        var text = "→ 1101 \(Self.hex(data)) (\(type == .withResponse ? "with response" : "without response"))"
        if let decoded = Self.decodeGAIA(data) { text += "  \(decoded)" }
        log(text)
        peripheral.writeValue(data, for: characteristic, type: type)
    }

    private func retrieveConnected() {
        guard let central else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.gaiaService, Self.batteryService])
        log("System-connected peripherals with GAIA/180F: \(connected.count)")
        for item in connected {
            log("  \(item.name ?? "?") \(item.identifier.uuidString)")
            remember(item, rssi: nil, alreadyConnected: true, advertisesGAIA: false)
        }
    }

    private func remember(_ item: CBPeripheral, rssi: Int?, alreadyConnected: Bool, advertisesGAIA: Bool,
                          advertisedName: String? = nil) {
        peripherals[item.identifier] = item
        let name = item.name ?? advertisedName ?? "?"
        if let index = found.firstIndex(where: { $0.id == item.identifier }) {
            found[index].name = name
            if let rssi { found[index].rssi = rssi }
            found[index].alreadyConnected = found[index].alreadyConnected || alreadyConnected
            found[index].advertisesGAIA = found[index].advertisesGAIA || advertisesGAIA
        } else {
            found.append(FoundPeripheral(id: item.identifier, name: name, rssi: rssi,
                                         alreadyConnected: alreadyConnected, advertisesGAIA: advertisesGAIA))
            log("Found \(name) \(item.identifier.uuidString) RSSI \(rssi.map(String.init) ?? "–")"
                + (advertisesGAIA ? " (advertises GAIA)" : ""))
        }
    }

    /// Devices shown in the list: likely microphones, or all.
    var visibleDevices: [FoundPeripheral] {
        showAllDevices ? found : found.filter { Self.isCandidate($0) }
    }

    private static func isCandidate(_ device: FoundPeripheral) -> Bool {
        let lower = device.name.lowercased()
        return device.alreadyConnected || device.advertisesGAIA || lower.contains("dual")
            || BluetoothMicGATT.isCandidate(name: device.name, advertisesGAIA: false)
    }

    private func log(_ text: String) {
        logger.notice("\(text, privacy: .public)")
        lines.append(Line(text: "\(Self.timestamp()) \(text)"))
        if lines.count > maximumLines { lines.removeFirst(lines.count - maximumLines) }
    }

    private func received(_ characteristic: CBCharacteristic, error: Error?) {
        let id = Self.longID(characteristic)
        if let error {
            if !isPolling { log("← \(id) read error: \(error.localizedDescription)") }
            return
        }
        let data = characteristic.value ?? Data()
        let key = ObjectIdentifier(characteristic)
        if isPolling, lastValues[key] == data { return }
        lastValues[key] = data
        let decoded = Self.decodeGAIA(data)
        var text = "← \(id) \(data.isEmpty ? "(empty)" : Self.hex(data))"
        if let decoded { text += "  \(decoded)" }
        if let ascii = Self.printable(data) { text += "  \"\(ascii)\"" }
        log(text)
        packetCount += 1
        lastPacket = Packet(time: Self.timestamp(), characteristic: id, hex: data.isEmpty ? "(empty)" : Self.hex(data),
                            decoded: decoded)
        guard characteristic.uuid == Self.gaiaResponse, let packet = GAIAPacket(data) else { return }
        // Acknowledges an EVENT_NOTIFICATION with status success.
        if let ack = packet.eventAcknowledgement { write(ack.bytes) }
        if let change = button.handle(packet) {
            log("PTT \(change.pressed ? "PRESSED" : "RELEASED") (\(change.signal.rawValue))")
        }
    }

    // MARK: - Formatting

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static func timestamp() -> String { timeFormatter.string(from: .now) }

    static func hex(_ data: Data) -> String { GAIAPacket.hex(data) }

    private static func printable(_ data: Data) -> String? {
        guard data.count >= 2, data.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// "1101" for GAIA characteristics, "2A19" for 16-bit UUIDs, otherwise
    /// the first 8 characters.
    static func shortID(_ uuid: CBUUID) -> String {
        let string = uuid.uuidString
        if string.count == 4 { return string }
        if string.hasSuffix(gaiaSuffix), string.count >= 8 {
            return String(string.dropFirst(4).prefix(4))
        }
        return String(string.prefix(8))
    }

    /// Service and characteristic, e.g. "180F/2A19" (there are two battery
    /// services) or "1100/1102".
    private static func longID(_ characteristic: CBCharacteristic) -> String {
        guard let service = characteristic.service else { return shortID(characteristic.uuid) }
        return "\(shortID(service.uuid))/\(shortID(characteristic.uuid))"
    }

    static func describe(_ properties: CBCharacteristicProperties) -> String {
        let names: [(CBCharacteristicProperties, String)] = [
            (.broadcast, "broadcast"), (.read, "read"), (.writeWithoutResponse, "writeWithoutResponse"),
            (.write, "write"), (.notify, "notify"), (.indicate, "indicate"),
            (.authenticatedSignedWrites, "signedWrite"), (.extendedProperties, "extended"),
            (.notifyEncryptionRequired, "notifyEncrypted"), (.indicateEncryptionRequired, "indicateEncrypted"),
        ]
        let list = names.filter { properties.contains($0.0) }.map(\.1)
        return "0x" + String(format: "%02X", properties.rawValue) + " [" + list.joined(separator: ", ") + "]"
    }

    /// One line describing a GAIA packet, or nil for fewer than 4 bytes.
    static func decodeGAIA(_ data: Data) -> String? { GAIAPacket(data)?.summary }

    private static func describe(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: "poweredOn"
        case .poweredOff: "poweredOff"
        case .unauthorized: "unauthorized"
        case .unsupported: "unsupported"
        case .resetting: "resetting"
        case .unknown: "unknown"
        @unknown default: "state \(state.rawValue)"
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothMicDiagnostics: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            bluetoothState = Self.describe(central.state)
            log("Bluetooth state: \(bluetoothState)")
            if central.state == .poweredOn, found.isEmpty {
                startScan()
            }
            if central.state != .poweredOn {
                isScanning = false
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let advertisesGAIA = services.contains(Self.gaiaService)
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let rssi = RSSI.intValue
        MainActor.assumeIsolated {
            remember(peripheral, rssi: rssi == 127 ? nil : rssi, alreadyConnected: false,
                     advertisesGAIA: advertisesGAIA, advertisedName: advertisedName)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            connectedID = peripheral.identifier
            connectionStatus = "connected"
            log("Connected to \(peripheral.name ?? "?"), MTU without response \(peripheral.maximumWriteValueLength(for: .withoutResponse)), with response \(peripheral.maximumWriteValueLength(for: .withResponse))")
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        let message = error?.localizedDescription ?? "unknown error"
        MainActor.assumeIsolated {
            connectionStatus = "failed"
            log("Connection failed: \(message)")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            stopPolling()
            if connectedID == peripheral.identifier { connectedID = nil }
            connectionStatus = "disconnected"
            gaiaCharacteristics = [:]
            log("Disconnected from \(peripheral.name ?? "?")" + (message.map { ": \($0)" } ?? ""))
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothMicDiagnostics: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if let message { log("Service discovery error: \(message)") }
            for service in peripheral.services ?? [] {
                log("Service \(service.uuid.uuidString)\(service.isPrimary ? "" : " (secondary)")")
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            if let message { log("Characteristic discovery error in \(Self.shortID(service.uuid)): \(message)") }
            for characteristic in service.characteristics ?? [] {
                let id = Self.longID(characteristic)
                log("  Characteristic \(id) \(characteristic.uuid.uuidString) \(Self.describe(characteristic.properties))")
                if [Self.gaiaCommand, Self.gaiaResponse, Self.gaiaData].contains(characteristic.uuid) {
                    gaiaCharacteristics[characteristic.uuid] = characteristic
                }
                peripheral.discoverDescriptors(for: characteristic)
                let notifies = !characteristic.properties.intersection([.notify, .indicate]).isEmpty
                if notifies || characteristic.uuid == Self.gaiaResponse {
                    if !notifies { log("  \(id) has no notify/indicate, trying setNotifyValue anyway") }
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                if characteristic.properties.contains(.read) {
                    peripheral.readValue(for: characteristic)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic,
                                error: Error?) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            let id = Self.longID(characteristic)
            if let message { log("  Descriptor discovery error \(id): \(message)") }
            let descriptors = (characteristic.descriptors ?? []).map(\.uuid.uuidString)
            if !descriptors.isEmpty { log("  \(id) descriptors: \(descriptors.joined(separator: ", "))") }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            let id = Self.longID(characteristic)
            if let message {
                log("Notify \(id) error: \(message)")
            } else {
                log("Notify \(id): \(characteristic.isNotifying ? "on" : "off")")
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            received(characteristic, error: error)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            let id = Self.longID(characteristic)
            log(message.map { "Write \(id) error: \($0)" } ?? "Write \(id) confirmed")
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        MainActor.assumeIsolated {
            log("Services changed, discovering again")
            peripheral.discoverServices(nil)
        }
    }
}
