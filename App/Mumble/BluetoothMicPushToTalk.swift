// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

@preconcurrency import CoreBluetooth
import Foundation
import MumbleKit
import Observation
import os

/// GATT layout of Bluetooth LE hand microphones with the Qualcomm GAIA
/// service.
enum BluetoothMicGATT {
    static let gaiaService = CBUUID(string: "00001100-D102-11E1-9B23-00025B00A5A5")
    /// Commands to the microphone (write).
    static let gaiaCommand = CBUUID(string: "00001101-D102-11E1-9B23-00025B00A5A5")
    /// Responses and events. Read only on iOS (no notify): every read
    /// returns the newest packet.
    static let gaiaResponse = CBUUID(string: "00001102-D102-11E1-9B23-00025B00A5A5")
    static let gaiaData = CBUUID(string: "00001103-D102-11E1-9B23-00025B00A5A5")
    static let batteryService = CBUUID(string: "180F")
    static let batteryLevel = CBUUID(string: "2A19")
    static let gaiaSuffix = "-D102-11E1-9B23-00025B00A5A5"
    /// Polling interval for 1102. After each acknowledgement the microphone
    /// hands out the next queued event, so a burst of five events after a
    /// press has to be drained quickly.
    static let pollInterval: DispatchTimeInterval = .milliseconds(60)

    /// Name of a hand microphone, or an advertisement with the GAIA service.
    static func isCandidate(name: String?, advertisesGAIA: Bool) -> Bool {
        let lower = name?.lowercased() ?? ""
        return advertisesGAIA || ["cbtalk"].contains { lower.contains($0) }
    }
}

/// Hold-to-talk with the PTT button of a Bluetooth LE hand microphone.
/// Connects by itself while turned on (also in the background), polls the
/// GAIA response characteristic, acknowledges events and reports press
/// and release of the button (`HandMicrophoneButton`).
@MainActor
@Observable
final class BluetoothMicPushToTalk {
    enum Status: Equatable {
        case off
        case paused
        case bluetoothOff
        case unauthorized
        case searching
        case connecting(String)
        case connected(String)
        case notFound
    }

    private(set) var status: Status = .off
    private(set) var batteryLevel: Int?
    private(set) var isPressed = false
    /// Press (`true`) and release of the PTT button.
    @ObservationIgnored var onButton: ((Bool) -> Void)?
    /// Connection events and button changes for the app log.
    @ObservationIgnored var onLog: ((String) -> Void)?

    @ObservationIgnored private var isEnabled = false
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private let link = BluetoothMicLink()

    init() {
        // In order on the main queue, so that press and release do not
        // overtake each other.
        link.report = { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event) }
            }
        }
    }

    /// Turns the feature on or off (setting).
    func update(enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        apply()
    }

    /// The test screen uses the microphone itself while it is open.
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        apply()
    }

    var statusText: String {
        switch status {
        case .off: String(localized: "Off")
        case .paused: String(localized: "Paused while the test screen is open")
        case .bluetoothOff: String(localized: "Bluetooth is off")
        case .unauthorized: String(localized: "No Bluetooth permission")
        case .searching: String(localized: "Searching…")
        case .connecting(let name): String(localized: "Connecting to \(name)…")
        case .connected(let name):
            if let batteryLevel {
                String(localized: "Connected: \(name), battery \(batteryLevel) %")
            } else {
                String(localized: "Connected: \(name)")
            }
        case .notFound: String(localized: "Not found")
        }
    }

    private func apply() {
        let run = isEnabled && !isPaused
        if run {
            link.start()
        } else {
            link.stop()
            setPressed(false)
            batteryLevel = nil
            status = isEnabled ? .paused : .off
        }
    }

    private func handle(_ event: BluetoothMicLink.Event) {
        guard isEnabled, !isPaused else { return }
        switch event {
        case .status(let status):
            self.status = status
            if case .connected = status {} else { batteryLevel = nil }
        case .battery(let level):
            batteryLevel = level
        case .button(let pressed, let signal):
            onLog?("Bluetooth hand microphone: PTT \(pressed ? "pressed" : "released") (\(signal))")
            setPressed(pressed)
        case .log(let text):
            onLog?("Bluetooth hand microphone: \(text)")
        }
    }

    private func setPressed(_ pressed: Bool) {
        guard pressed != isPressed else { return }
        isPressed = pressed
        onButton?(pressed)
    }
}

/// CoreBluetooth side of `BluetoothMicPushToTalk`. All state lives on
/// `queue` (central manager, delegate callbacks, polling timer), so that
/// polling keeps running in the background without the main thread.
///
/// Setup after connecting follows the test screen, with which the
/// microphone reliably reports its button: discover everything, subscribe
/// to every notifying characteristic (and try 1102 anyway), read 1102 and
/// 1103 once, then GET_API_VERSION, GET_APPLICATION_VERSION and the
/// registrations, 150 ms apart. The registration answers are checked and
/// the registration is repeated if none arrives.
final class BluetoothMicLink: NSObject, @unchecked Sendable {
    enum Event: Sendable {
        case status(BluetoothMicPushToTalk.Status)
        case battery(Int)
        case button(pressed: Bool, signal: String)
        case log(String)
    }

    /// Set once before `start()`.
    var report: (@Sendable (Event) -> Void)?

    private static let restoreIdentifier = "de.dl4ste.mumble.bluetoothMic"
    private static let rememberedKey = "bluetoothMicIdentifier"
    private static let scanDuration: TimeInterval = 20
    private static let rescanDelay: TimeInterval = 60
    /// Without an answer to the reads for this long, a held button counts
    /// as released.
    private static let readTimeout: TimeInterval = 1.5
    /// An unchanged event is acknowledged once more after this time, in
    /// case two identical events followed each other and the microphone
    /// waits for the second acknowledgement.
    private static let reacknowledgeInterval: TimeInterval = 1
    /// Setup steps: first command after discovery, spacing between commands.
    private static let firstCommandDelay = 300
    private static let commandSpacing = 150
    /// Without an answer to the registrations for this long, they are sent
    /// again (at most `registrationAttempts` times in all).
    private static let registrationTimeout: TimeInterval = 3
    private static let registrationAttempts = 3
    /// Warning if no packet at all has been read this long after the
    /// registrations.
    private static let silenceWarning: TimeInterval = 5

    private let queue = DispatchQueue(label: "de.dl4ste.mumble.bluetoothMic", qos: .userInteractive)
    private let logger = Logger(subsystem: "de.dl4ste.mumble", category: "BluetoothMicPTT")

    // Only on `queue`:
    private var running = false
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var command: CBCharacteristic?
    private var response: CBCharacteristic?
    private var dataCharacteristic: CBCharacteristic?
    private var pollTimer: DispatchSourceTimer?
    private var scanTimeout: DispatchWorkItem?
    private var rescan: DispatchWorkItem?
    private var button = HandMicrophoneButton()
    private var reader = GAIAResponseReader()
    private var lastChange = Date.distantPast
    private var reacknowledged = false
    private var readPendingSince: Date?
    private var lastAnswer = Date.distantPast
    /// Counts each setup of the GAIA characteristics; delayed steps of an
    /// older setup are dropped.
    private var setup = 0
    /// Event IDs whose registration has not been answered yet.
    private var pendingRegistrations: [UInt8] = []
    private var packetsRead = 0
    private var loggedWriteError = false
    private var loggedNotifyState = false
    /// The first value read after setup may be an old packet; it is only
    /// remembered, not handled.
    private var baselinePending = false

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            if let central {
                begin(central)
            } else {
                central = CBCentralManager(delegate: self, queue: queue, options: [
                    CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
                    CBCentralManagerOptionShowPowerAlertKey: false,
                ])
            }
        }
    }

    func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            stopScan()
            rescan?.cancel()
            rescan = nil
            resetGAIA()
            if let peripheral { central?.cancelPeripheralConnection(peripheral) }
            peripheral = nil
        }
    }

    // MARK: Connecting

    private func begin(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: break
        case .poweredOff, .resetting:
            send(.status(.bluetoothOff))
            return
        case .unauthorized:
            send(.status(.unauthorized))
            return
        case .unsupported:
            send(.status(.notFound))
            return
        default:
            return
        }
        if let peripheral {
            connect(peripheral)
            return
        }
        if let stored = UserDefaults.standard.string(forKey: Self.rememberedKey), let id = UUID(uuidString: stored),
           let known = central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(known)
            return
        }
        let connected = central.retrieveConnectedPeripherals(withServices: [BluetoothMicGATT.gaiaService])
        if let known = connected.first(where: { BluetoothMicGATT.isCandidate(name: $0.name, advertisesGAIA: false) })
            ?? connected.first {
            connect(known)
            return
        }
        startScan()
    }

    /// Connects without a time limit: iOS keeps the request pending until
    /// the microphone is in range, also in the background.
    private func connect(_ target: CBPeripheral) {
        guard running, let central else { return }
        stopScan()
        // Already set up and polling: nothing to do (no second setup).
        if target == peripheral, target.state == .connected, command != nil, response != nil, pollTimer != nil {
            return
        }
        peripheral = target
        target.delegate = self
        if target.state == .connected {
            send(.status(.connecting(Self.name(target))))
            discover(target)
        } else {
            send(.status(.searching))
            central.connect(target)
        }
    }

    private func discover(_ target: CBPeripheral) {
        resetGAIA()
        // All services and characteristics, as on the test screen.
        target.discoverServices(nil)
    }

    /// Forgets the GAIA characteristics and stops polling and setup steps.
    private func resetGAIA() {
        setup &+= 1
        stopPolling()
        command = nil
        response = nil
        dataCharacteristic = nil
        pendingRegistrations = []
    }

    private func startScan() {
        guard running, let central, central.state == .poweredOn, !central.isScanning else { return }
        rescan?.cancel()
        rescan = nil
        send(.status(.searching))
        central.scanForPeripherals(withServices: nil, options: nil)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.peripheral == nil else { return }
            self.stopScan()
            self.send(.status(.notFound))
            let retry = DispatchWorkItem { [weak self] in self?.startScan() }
            self.rescan = retry
            self.queue.asyncAfter(deadline: .now() + Self.rescanDelay, execute: retry)
        }
        scanTimeout = timeout
        queue.asyncAfter(deadline: .now() + Self.scanDuration, execute: timeout)
    }

    private func stopScan() {
        scanTimeout?.cancel()
        scanTimeout = nil
        if let central, central.isScanning { central.stopScan() }
    }

    // MARK: Setup

    /// GAIA characteristics found: subscribe, read once, start polling and
    /// send probe and registrations.
    private func setUpGAIA(_ peripheral: CBPeripheral) {
        guard let response else { return }
        setup &+= 1
        loggedWriteError = false
        loggedNotifyState = false
        send(.log("connected to \(Self.name(peripheral))"))
        send(.status(.connected(Self.name(peripheral))))
        button.reset()
        baselinePending = true
        // 1102 has no notify property on the known microphones; tried anyway, in
        // case another microphone has it.
        peripheral.setNotifyValue(true, for: response)
        peripheral.readValue(for: response)
        if let dataCharacteristic, dataCharacteristic.properties.contains(.read) {
            peripheral.readValue(for: dataCharacteristic)
        }
        startPolling()
        register(attempt: 1)
    }

    /// Probe and registrations, `commandSpacing` apart; checks the answers.
    private func register(attempt: Int) {
        let current = setup
        let packets = GAIAPacket.probe + GAIAPacket.buttonRegistrations
        pendingRegistrations = GAIAPacket.buttonRegistrations.compactMap { $0.payload.first }
        if attempt == 1 { packetsRead = 0 }
        for (index, packet) in packets.enumerated() {
            let delay = Self.firstCommandDelay + Self.commandSpacing * index
            queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                guard let self, self.setup == current else { return }
                if packet.command == GAIAPacket.Command.registerNotification { self.reader.expectAnswer() }
                self.write(packet)
            }
        }
        let sent = DispatchTime.now() + .milliseconds(Self.firstCommandDelay + Self.commandSpacing * packets.count)
        queue.asyncAfter(deadline: sent + Self.registrationTimeout) { [weak self] in
            guard let self, self.setup == current, !self.pendingRegistrations.isEmpty else { return }
            let names = self.pendingRegistrations.map(GAIAPacket.eventName).joined(separator: ", ")
            if attempt < Self.registrationAttempts {
                self.send(.log("no answer to registration of \(names), sending again"))
                self.register(attempt: attempt + 1)
            } else {
                self.send(.log("registration of \(names) not answered"))
            }
        }
        guard attempt == 1 else { return }
        queue.asyncAfter(deadline: sent + Self.silenceWarning) { [weak self] in
            guard let self, self.setup == current, self.packetsRead == 0 else { return }
            self.send(.log("warning: no packet read from 1102 within \(Int(Self.silenceWarning)) s after registration"))
        }
    }

    private func registrationAnswered(status: UInt8, event: UInt8?) {
        let id: UInt8? = event.flatMap { pendingRegistrations.contains($0) ? $0 : nil } ?? pendingRegistrations.first
        guard let id, let index = pendingRegistrations.firstIndex(of: id) else { return }
        pendingRegistrations.remove(at: index)
        let name = GAIAPacket.eventName(id)
        send(.log(status == 0 ? "registered \(name) ok"
                  : "registration of \(name) failed: status \(GAIAPacket.statusName(status))"))
    }

    // MARK: Polling

    private func startPolling() {
        stopPolling()
        reader = GAIAResponseReader()
        readPendingSince = nil
        lastAnswer = .now
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: BluetoothMicGATT.pollInterval, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.poll() }
        pollTimer = timer
        timer.resume()
        send(.log("polling started"))
    }

    private func stopPolling() {
        pollTimer?.cancel()
        pollTimer = nil
        releaseIfPressed("polling stopped")
    }

    private func poll() {
        guard let peripheral, let response, peripheral.state == .connected else { return }
        let now = Date.now
        if button.isPressed, now.timeIntervalSince(lastAnswer) > Self.readTimeout {
            releaseIfPressed("no answer from the microphone")
        }
        // One read at a time; a lost answer does not block for long.
        if let since = readPendingSince, now.timeIntervalSince(since) < 0.5 { return }
        readPendingSince = now
        peripheral.readValue(for: response)
    }

    private func received(_ data: Data) {
        readPendingSince = nil
        lastAnswer = .now
        if baselinePending, GAIAPacket(data) != nil {
            baselinePending = false
            _ = reader.accept(data)
            return
        }
        guard let packet = reader.accept(data) else {
            // The same packet again: nothing new. Acknowledge an event once
            // more now and then in case the microphone is waiting for it.
            if !reacknowledged, let ack = GAIAPacket(data)?.eventAcknowledgement,
               Date.now.timeIntervalSince(lastChange) > Self.reacknowledgeInterval {
                reacknowledged = true
                write(ack)
            }
            return
        }
        packetsRead += 1
        lastChange = .now
        reacknowledged = false
        logger.debug("← 1102 \(GAIAPacket.hex(data), privacy: .public)  \(packet.summary, privacy: .public)")
        if let answer = packet.registrationAcknowledgement {
            registrationAnswered(status: answer.status, event: answer.event)
        }
        if let ack = packet.eventAcknowledgement { write(ack) }
        if let change = button.handle(packet) {
            send(.button(pressed: change.pressed, signal: change.signal.rawValue))
        }
    }

    private func write(_ packet: GAIAPacket) {
        guard let peripheral, let command else { return }
        let type: CBCharacteristicWriteType = command.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(Data(packet.bytes), for: command, type: type)
    }

    private func releaseIfPressed(_ reason: String) {
        guard button.isPressed else { return }
        button.reset()
        send(.log("PTT released (\(reason))"))
        send(.button(pressed: false, signal: reason))
    }

    private func send(_ event: Event) {
        report?(event)
    }

    private static func name(_ peripheral: CBPeripheral) -> String {
        peripheral.name ?? "Bluetooth LE"
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothMicLink: CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        guard let first = restored.first else { return }
        peripheral = first
        first.delegate = self
        logger.notice("Restored \(Self.name(first), privacy: .public)")
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn { resetGAIA() }
        guard running else { return }
        begin(central)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
        guard running, self.peripheral == nil,
              BluetoothMicGATT.isCandidate(name: name, advertisesGAIA: services.contains(BluetoothMicGATT.gaiaService))
        else { return }
        send(.log("found \(name ?? "?")"))
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard running, peripheral == self.peripheral else { return }
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.rememberedKey)
        send(.status(.connecting(Self.name(peripheral))))
        discover(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard running, peripheral == self.peripheral else { return }
        send(.log("connection failed: \(error?.localizedDescription ?? "?")"))
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.running, self.peripheral == peripheral else { return }
            central.connect(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral == self.peripheral else { return }
        resetGAIA()
        guard running else { return }
        send(.log("disconnected" + (error.map { ": \($0.localizedDescription)" } ?? "")))
        send(.status(.searching))
        // Reconnects as soon as the microphone is back.
        central.connect(peripheral)
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothMicLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard running, peripheral == self.peripheral else { return }
        let services = peripheral.services ?? []
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
        if !services.contains(where: { $0.uuid == BluetoothMicGATT.gaiaService }) {
            send(.log("no GAIA service" + (error.map { ": \($0.localizedDescription)" } ?? "")))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard running, peripheral == self.peripheral else { return }
        let isGAIA = service.uuid == BluetoothMicGATT.gaiaService
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case BluetoothMicGATT.gaiaCommand where isGAIA: command = characteristic
            case BluetoothMicGATT.gaiaResponse where isGAIA: response = characteristic
            case BluetoothMicGATT.gaiaData where isGAIA: dataCharacteristic = characteristic
            default:
                // Like the test screen: subscribe to everything that notifies.
                if !characteristic.properties.intersection([.notify, .indicate]).isEmpty {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
                if characteristic.uuid == BluetoothMicGATT.batteryLevel, characteristic.properties.contains(.read) {
                    peripheral.readValue(for: characteristic)
                }
            }
        }
        if isGAIA, let dataCharacteristic, !dataCharacteristic.properties.intersection([.notify, .indicate]).isEmpty {
            peripheral.setNotifyValue(true, for: dataCharacteristic)
        }
        guard isGAIA else { return }
        guard command != nil, response != nil else {
            send(.log("GAIA characteristics missing"))
            return
        }
        setUpGAIA(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard running, peripheral == self.peripheral else { return }
        switch characteristic.uuid {
        case BluetoothMicGATT.gaiaResponse:
            if error != nil {
                readPendingSince = nil
                return
            }
            received(characteristic.value ?? Data())
        case BluetoothMicGATT.batteryLevel:
            if error == nil, let level = characteristic.value?.first { send(.battery(Int(level))) }
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard running, peripheral == self.peripheral, let error, !loggedWriteError else { return }
        loggedWriteError = true
        send(.log("write to 1101 failed: \(error.localizedDescription)"))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard running, peripheral == self.peripheral, characteristic.uuid == BluetoothMicGATT.gaiaResponse,
              !loggedNotifyState else { return }
        loggedNotifyState = true
        if error == nil, characteristic.isNotifying {
            send(.log("notifications on 1102 on"))
        } else {
            logger.notice("1102 without notifications: \(error?.localizedDescription ?? "off", privacy: .public)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard running, peripheral == self.peripheral else { return }
        // Only a change of the GAIA service needs a new setup.
        guard invalidatedServices.contains(where: { $0.uuid == BluetoothMicGATT.gaiaService }) || command == nil
        else { return }
        discover(peripheral)
    }
}
