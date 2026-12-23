// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import Testing
@testable import MumbleModel

@Suite("Registering the own user")
struct SelfRegistrationTests {
    private func loggedIn() -> ServerState {
        var state = ServerState()
        state.apply(basicLogin)
        return state
    }

    private func denial(_ type: MumbleProto_PermissionDenied.DenyType) -> MumbleProto_PermissionDenied {
        var denied = MumbleProto_PermissionDenied()
        denied.type = type
        return denied
    }

    @Test func withoutCertificateNothingIsSent() {
        #expect(SelfRegistration.check(hasCertificate: false) == .needsCertificate)
        #expect(SelfRegistration.check(hasCertificate: true) == nil)
    }

    @Test func missingCertificateAlwaysConcernsRegistering() {
        let state = loggedIn()
        #expect(SelfRegistration.outcome(of: denial(.missingCertificate), isPending: false, in: state) == .needsCertificate)
        #expect(SelfRegistration.outcome(of: denial(.missingCertificate), isPending: true, in: state) == .needsCertificate)
    }

    @Test func otherDenialsOnlyWhilePending() {
        let state = loggedIn()
        var denied = denial(.permission)
        denied.reason = "Nope"
        #expect(SelfRegistration.outcome(of: denied, isPending: false, in: state) == nil)
        #expect(SelfRegistration.outcome(of: denied, isPending: true, in: state) == .denied("Nope"))
    }

    @Test func registeredOnceUserIDArrives() {
        var state = loggedIn()
        #expect(SelfRegistration.outcome(isPending: true, in: state) == nil)
        state.apply([user(5) { $0.userID = 42 }])
        #expect(SelfRegistration.outcome(isPending: false, in: state) == nil)
        #expect(SelfRegistration.outcome(isPending: true, in: state) == .registered)
    }
}
