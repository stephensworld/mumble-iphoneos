// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Packet of the Qualcomm/CSR GAIA protocol over GATT, as spoken by
/// Bluetooth LE hand microphones:
/// `[vendor u16 BE][command u16 BE][payload]`. Bit 15 of the command marks
/// an acknowledgement; its first payload byte is the status.
public struct GAIAPacket: Sendable, Equatable {
    public static let qualcommVendor: UInt16 = 0x000A

    public enum Command {
        public static let getAPIVersion: UInt16 = 0x0300
        public static let getApplicationVersion: UInt16 = 0x0304
        public static let registerNotification: UInt16 = 0x4001
        public static let eventNotification: UInt16 = 0x4003
        public static let acknowledgement: UInt16 = 0x8000
    }

    public enum Event {
        public static let pio: UInt8 = 0x06
        public static let userAction: UInt8 = 0x0B
    }

    public var vendor: UInt16
    /// Command without the acknowledgement bit.
    public var command: UInt16
    public var isAcknowledgement: Bool
    public var payload: [UInt8]

    public init(vendor: UInt16 = GAIAPacket.qualcommVendor, command: UInt16, isAcknowledgement: Bool = false,
                payload: [UInt8] = []) {
        self.vendor = vendor
        self.command = command & 0x7FFF
        self.isAcknowledgement = isAcknowledgement || command & Command.acknowledgement != 0
        self.payload = payload
    }

    /// `nil` for fewer than 4 bytes.
    public init?(_ data: some Collection<UInt8>) {
        let bytes = Array(data)
        guard bytes.count >= 4 else { return nil }
        let rawCommand = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        self.init(vendor: UInt16(bytes[0]) << 8 | UInt16(bytes[1]), command: rawCommand,
                  payload: Array(bytes.dropFirst(4)))
    }

    public var bytes: [UInt8] {
        let raw = command | (isAcknowledgement ? Command.acknowledgement : 0)
        return [UInt8(vendor >> 8), UInt8(vendor & 0xFF), UInt8(raw >> 8), UInt8(raw & 0xFF)] + payload
    }

    /// Event notification: event ID and its data.
    public var event: (id: UInt8, data: [UInt8])? {
        guard !isAcknowledgement, command == Command.eventNotification, let id = payload.first else { return nil }
        return (id, Array(payload.dropFirst()))
    }

    /// Acknowledgement status (first payload byte).
    public var status: UInt8? { isAcknowledgement ? payload.first : nil }

    // MARK: Commands

    public static func registerNotification(_ event: UInt8, parameters: [UInt8] = []) -> GAIAPacket {
        GAIAPacket(command: Command.registerNotification, payload: [event] + parameters)
    }

    /// Registrations the known hand microphones accept: user action and all
    /// PIOs. (Key, AV command and device state are answered with
    /// INVALID_PARAMETER.)
    public static let buttonRegistrations: [GAIAPacket] = [
        registerNotification(Event.userAction),
        registerNotification(Event.pio, parameters: [0xFF, 0xFF, 0xFF, 0xFF]),
    ]

    /// GET_API_VERSION and GET_APPLICATION_VERSION, sent before the
    /// registrations (as the test screen does).
    public static let probe: [GAIAPacket] = [
        GAIAPacket(command: Command.getAPIVersion),
        GAIAPacket(command: Command.getApplicationVersion),
    ]

    /// Answer to REGISTER_NOTIFICATION: status and, if the microphone sends
    /// it (`00 0A C0 01 00 0B`), the event ID; `nil` for other packets.
    public var registrationAcknowledgement: (status: UInt8, event: UInt8?)? {
        guard isAcknowledgement, command == Command.registerNotification, let status = payload.first else { return nil }
        return (status, payload.count > 1 ? payload[1] : nil)
    }

    public static func eventName(_ id: UInt8) -> String {
        eventNames[id] ?? String(format: "0x%02X", id)
    }

    public static func statusName(_ status: UInt8) -> String {
        statusNames[status] ?? String(format: "0x%02X", status)
    }

    /// Acknowledgement with status success for an event notification;
    /// `nil` for other packets.
    public var eventAcknowledgement: GAIAPacket? {
        guard event != nil else { return nil }
        return GAIAPacket(vendor: vendor, command: Command.eventNotification, isAcknowledgement: true, payload: [0x00])
    }

    // MARK: Description

    private static let commandNames: [UInt16: String] = [
        0x0300: "GET_API_VERSION", 0x0301: "GET_CURRENT_RSSI", 0x0302: "GET_CURRENT_BATTERY_LEVEL",
        0x0303: "GET_MODULE_ID", 0x0304: "GET_APPLICATION_VERSION",
        0x4001: "REGISTER_NOTIFICATION", 0x4002: "CANCEL_NOTIFICATION", 0x4003: "EVENT_NOTIFICATION",
        0x4081: "GET_NOTIFICATION",
    ]

    private static let eventNames: [UInt8: String] = [
        0x01: "RSSI_LOW", 0x02: "RSSI_HIGH", 0x03: "BATTERY_LOW", 0x04: "BATTERY_HIGH",
        0x05: "DEVICE_STATE", 0x06: "PIO", 0x07: "DEBUG_MESSAGE", 0x08: "BATTERY_CHARGED",
        0x09: "CHARGER_CONNECTION", 0x0A: "CAPSENSE", 0x0B: "USER_ACTION", 0x0C: "SPEECH_RECOGNITION",
        0x0D: "AV_COMMAND", 0x0E: "REMOTE_BATTERY", 0x0F: "KEY", 0x10: "DFU_STATE",
        0x11: "UART_RECEIVED", 0x12: "VMU_PACKET",
    ]

    private static let statusNames: [UInt8: String] = [
        0x00: "SUCCESS", 0x01: "NOT_SUPPORTED", 0x02: "NOT_AUTHENTICATED", 0x03: "INSUFFICIENT_RESOURCES",
        0x04: "AUTHENTICATING", 0x05: "INVALID_PARAMETER", 0x06: "INCORRECT_STATE", 0x07: "IN_PROGRESS",
    ]

    /// One line describing the packet, e.g.
    /// "GAIA Qualcomm EVENT PIO data E0 00 04 00 00 13 01 02".
    public var summary: String {
        let vendorText = vendor == Self.qualcommVendor ? "Qualcomm" : String(format: "vendor 0x%04X", vendor)
        let commandText = Self.commandNames[command] ?? String(format: "0x%04X", command)
        var text = "GAIA \(vendorText) "
        if isAcknowledgement {
            text += "ACK \(commandText)"
            if let status = payload.first {
                text += " status " + (Self.statusNames[status] ?? String(format: "0x%02X", status))
                if payload.count > 1 { text += " data " + Self.hex(payload.dropFirst()) }
            }
        } else if let event {
            text += "EVENT " + (Self.eventNames[event.id] ?? String(format: "0x%02X", event.id))
            if !event.data.isEmpty { text += " data " + Self.hex(event.data) }
        } else {
            text += commandText
            if command == Command.registerNotification, let id = payload.first {
                text += " " + (Self.eventNames[id] ?? String(format: "0x%02X", id))
                if payload.count > 1 { text += " " + Self.hex(payload.dropFirst()) }
            } else if !payload.isEmpty {
                text += " " + Self.hex(payload)
            }
        }
        return text
    }

    public static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    /// Reads hex text such as "00 0A 03 00", "000a0300" or "0x00,0x0A".
    public static func parseHex(_ text: String) -> [UInt8]? {
        let cleaned = text.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .filter(\.isHexDigit)
        guard !cleaned.isEmpty, cleaned.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}

/// State of the PTT button of a GAIA hand microphone, from its event
/// notifications. The whole mapping of packets to "pressed" lives here.
///
/// - Primary signal: PIO event. Its data reads e.g. `E0 00 04 00 00 13 xx yy`
///   while pressed and `E0 00 00 00 00 13 xx yy` when released: bit 0x04
///   of the third data byte is the button (the trailing bytes change with
///   every event).
/// - Fallback: USER_ACTION 0x4070 (press) and 0x4071 (release). On a press,
///   the microphone also sends 0x403D and 0x4005; they are ignored.
///
/// Both arrive for every press (PIO first); only changes of the state
/// count, so one press gives exactly one begin and one end.
public struct HandMicrophoneButton: Sendable, Equatable {
    public enum Signal: String, Sendable {
        case pio = "PIO"
        case userAction = "USER_ACTION"
    }

    public static let pioDataByte = 2
    public static let pioPressedMask: UInt8 = 0x04
    public static let userActionPress: UInt16 = 0x4070
    public static let userActionRelease: UInt16 = 0x4071

    public private(set) var isPressed = false

    public init() {}

    /// Button level reported by a packet; `nil` if it says nothing about
    /// the button.
    public static func level(of packet: GAIAPacket) -> (pressed: Bool, signal: Signal)? {
        guard let event = packet.event else { return nil }
        switch event.id {
        case GAIAPacket.Event.pio:
            guard event.data.count > pioDataByte else { return nil }
            return (event.data[pioDataByte] & pioPressedMask != 0, .pio)
        case GAIAPacket.Event.userAction:
            guard event.data.count >= 2 else { return nil }
            switch UInt16(event.data[0]) << 8 | UInt16(event.data[1]) {
            case userActionPress: return (true, .userAction)
            case userActionRelease: return (false, .userAction)
            default: return nil
            }
        default:
            return nil
        }
    }

    /// Processes a packet. Returns the new state and the signal that
    /// changed it, or `nil` if nothing changed.
    @discardableResult
    public mutating func handle(_ packet: GAIAPacket) -> (pressed: Bool, signal: Signal)? {
        guard let level = Self.level(of: packet), level.pressed != isPressed else { return nil }
        isPressed = level.pressed
        return level
    }

    /// Connection lost or polling stopped: released, without a report.
    public mutating func reset() {
        isPressed = false
    }
}

/// Reads of the GAIA response characteristic (1102) as packets. The
/// microphone hands out one queued packet per read and repeats the last one
/// while nothing new is queued, so a value equal to the previous one is no
/// new packet. After a command has been written, one repeated
/// acknowledgement still counts as new (two answers without event ID can
/// have the same bytes); a repeated event never does.
public struct GAIAResponseReader: Sendable {
    private var last: [UInt8]?
    private var answerExpected = false

    public init() {}

    /// The packet if `data` is new, otherwise `nil` (repeat, empty or too
    /// short).
    public mutating func accept(_ data: some Collection<UInt8>) -> GAIAPacket? {
        let bytes = Array(data)
        guard let packet = GAIAPacket(bytes) else { return nil }
        if bytes == last {
            guard answerExpected, packet.isAcknowledgement else { return nil }
        }
        answerExpected = false
        last = bytes
        return packet
    }

    /// A command was written: its answer may repeat the previous bytes.
    public mutating func expectAnswer() {
        answerExpected = true
    }
}
