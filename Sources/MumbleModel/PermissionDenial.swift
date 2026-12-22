// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto

/// Readable text for a `PermissionDenied` of the server.
public enum PermissionDenial {
    /// The server's own reason if it sent one, otherwise a text for the
    /// kind of denial (with the permission and the channel, if known).
    public static func describe(_ denied: MumbleProto_PermissionDenied, in state: ServerState) -> String {
        if denied.hasReason, !denied.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return denied.reason
        }
        let channel = denied.hasChannelID ? state.channels[denied.channelID].map(channelName) : nil
        switch denied.type {
        case .permission:
            let permission = permissionName(denied.permission)
            if let channel {
                return String(localized: "No “\(permission)” permission in \(channel)", bundle: .module)
            }
            return String(localized: "No “\(permission)” permission", bundle: .module)
        case .superUser:
            return String(localized: "Not possible for the SuperUser", bundle: .module)
        case .channelName:
            return String(localized: "Invalid channel name", bundle: .module)
        case .textTooLong:
            return String(localized: "Message too long", bundle: .module)
        case .temporaryChannel:
            return String(localized: "Not possible in a temporary channel", bundle: .module)
        case .missingCertificate:
            return String(localized: "A client certificate is required", bundle: .module)
        case .userName:
            return String(localized: "Invalid user name", bundle: .module)
        case .channelFull:
            if let channel { return String(localized: "Channel \(channel) is full", bundle: .module) }
            return String(localized: "The channel is full", bundle: .module)
        case .nestingLimit:
            return String(localized: "Channels nested too deeply", bundle: .module)
        case .channelCountLimit:
            return String(localized: "Too many channels on the server", bundle: .module)
        case .channelListenerLimit:
            return String(localized: "Too many listeners in the channel", bundle: .module)
        case .userListenerLimit:
            return String(localized: "Listening to too many channels", bundle: .module)
        case .text, .h9K:
            return String(localized: "Denied by the server", bundle: .module)
        }
    }

    private static func channelName(_ channel: Channel) -> String {
        channel.name.isEmpty ? "#\(channel.id)" : channel.name
    }

    /// Name of the (first) permission bit, as in the ACL editor of the
    /// desktop client.
    static func permissionName(_ bits: UInt32) -> String {
        let names: [(UInt32, String)] = [
            (0x01, String(localized: "Write ACL", bundle: .module)),
            (0x02, String(localized: "Traverse", bundle: .module)),
            (0x04, String(localized: "Enter", bundle: .module)),
            (0x08, String(localized: "Speak", bundle: .module)),
            (0x10, String(localized: "Mute/Deafen", bundle: .module)),
            (0x20, String(localized: "Move", bundle: .module)),
            (0x40, String(localized: "Make channel", bundle: .module)),
            (0x80, String(localized: "Link channel", bundle: .module)),
            (0x100, String(localized: "Whisper", bundle: .module)),
            (0x200, String(localized: "Text message", bundle: .module)),
            (0x400, String(localized: "Make temporary channel", bundle: .module)),
            (0x800, String(localized: "Listen", bundle: .module)),
            (0x10000, String(localized: "Kick", bundle: .module)),
            (0x20000, String(localized: "Ban", bundle: .module)),
            (0x40000, String(localized: "Register user", bundle: .module)),
            (0x80000, String(localized: "Register self", bundle: .module)),
            (0x100000, String(localized: "Reset user content", bundle: .module)),
        ]
        return names.first { bits & $0.0 != 0 }?.1 ?? String(format: "0x%X", bits)
    }
}
