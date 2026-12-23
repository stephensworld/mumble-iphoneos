// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto

/// Registering the own user ("Register" in the desktop client): the server
/// only registers users who present a client certificate.
public enum SelfRegistration {
    public enum Outcome: Sendable, Equatable {
        /// Without a client certificate, registering is not possible.
        case needsCertificate
        /// The server refused, with a readable reason.
        case denied(String)
        /// The own user is registered now.
        case registered
    }

    /// How long a sent request waits for the server's answer.
    public static let answerTimeout: TimeInterval = 15

    /// Before sending: `.needsCertificate` without a client certificate,
    /// otherwise `nil` (send the request).
    public static func check(hasCertificate: Bool) -> Outcome? {
        hasCertificate ? nil : .needsCertificate
    }

    /// Answer to a `PermissionDenied`: a missing certificate always
    /// concerns registering; other denials only while a request is
    /// pending. `nil`: not about registering.
    public static func outcome(of denied: MumbleProto_PermissionDenied, isPending: Bool,
                               in state: ServerState) -> Outcome? {
        if denied.type == .missingCertificate { return .needsCertificate }
        guard isPending else { return nil }
        return .denied(PermissionDenial.describe(denied, in: state))
    }

    /// `.registered` once the own user has a user ID while a request is
    /// pending.
    public static func outcome(isPending: Bool, in state: ServerState) -> Outcome? {
        guard isPending, state.ownUser?.isRegistered == true else { return nil }
        return .registered
    }
}
