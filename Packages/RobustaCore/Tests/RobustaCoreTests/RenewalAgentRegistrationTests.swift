import Foundation
import Testing
@testable import RobustaCore

/// O comportamento observado no macOS 27 depois de trocar o binário do agente.
@MainActor
private final class FakeLaunchd {
    var staleConstraint = true
    var refused = false
    var started = false
    var approvalPending = false
    var registrationFails = false
    var registrations = 0
    var startRequests = 0

    func register() throws {
        registrations += 1
        if registrationFails { throw CocoaError(.featureUnsupported) }
        spawn()
    }

    func requestStart() {
        startRequests += 1
        // A segunda tentativa depois da recusa faz o macOS descartar a exigência antiga.
        if refused { staleConstraint = false }
        refused = false
    }

    private func spawn() {
        if staleConstraint { refused = true } else { started = true }
    }

    var registration: RenewalAgentRegistration {
        RenewalAgentRegistration(register: { try self.register() },
                                 hasStarted: { _ in self.started },
                                 needsApproval: { self.approvalPending },
                                 requestStart: { self.requestStart() },
                                 pause: { _ in })
    }
}

@MainActor
struct RenewalAgentRegistrationTests {
    @Test func afterAnUpdateAsksForAStartBeforeRegisteringAgain() async throws {
        let launchd = FakeLaunchd()
        #expect(try await launchd.registration.run())
        #expect(launchd.registrations == 2)
        #expect(launchd.startRequests == 1)
    }

    @Test func healthyRegistrationNeedsOnlyOne() async throws {
        let launchd = FakeLaunchd()
        launchd.staleConstraint = false
        #expect(try await launchd.registration.run())
        #expect(launchd.registrations == 1)
        #expect(launchd.startRequests == 0)
    }

    @Test func givesUpWhenTheAgentNeverStarts() async throws {
        let launchd = FakeLaunchd()
        var registration = launchd.registration
        registration.requestStart = {}
        #expect(try await registration.run() == false)
        #expect(launchd.registrations == RenewalAgentRegistration.attempts)
    }

    @Test func waitingForApprovalStopsTrying() async throws {
        let launchd = FakeLaunchd()
        launchd.approvalPending = true
        #expect(try await launchd.registration.run())
        #expect(launchd.registrations == 1)
    }

    @Test func registrationErrorIsReported() async {
        let launchd = FakeLaunchd()
        launchd.registrationFails = true
        await #expect(throws: CocoaError.self) { try await launchd.registration.run() }
        #expect(launchd.registrations == RenewalAgentRegistration.attempts)
    }
}
