// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Sprechtaste des Systems (Sperrbildschirm); noch nicht umgesetzt.
@MainActor
final class SystemPushToTalk {
    static let isAvailable = false

    func start() {}
    func sessionStarted(name: String) {}
    func sessionEnded() {}
    func transmittingChanged(_ active: Bool) {}
}

