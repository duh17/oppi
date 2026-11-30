import Testing
@testable import Oppi

@MainActor
@Suite("BundledServerAgent")
struct BundledServerAgentTests {
    @MainActor
    final class FakeRegistration: LoginAgentRegistration {
        var status: LoginAgentStatus
        private(set) var registers = 0
        private(set) var unregisters = 0

        init(_ status: LoginAgentStatus) { self.status = status }

        func register() throws {
            registers += 1
            status = .enabled
        }

        func unregister() throws {
            unregisters += 1
            status = .notRegistered
        }
    }

    @Test func showsWhatMacOSSaysWhileNoCLIServerIsInstalled() {
        let expected: [(LoginAgentStatus, BundledServerAgent.State)] = [
            (.notRegistered, .off), (.notFound, .off), (.enabled, .on), (.requiresApproval, .requiresApproval),
        ]
        for (status, state) in expected {
            let agent = BundledServerAgent(registration: FakeRegistration(status), cliInstalled: { false })
            #expect(agent.state == state, "\(status)")
        }
    }

    /// One server per Mac: the CLI's LaunchAgent owns it while installed, so the app never
    /// registers its own then, but can still remove one it registered before.
    @Test func neverRegistersWhileTheCLIServerIsInstalled() throws {
        var cliInstalled = true
        let registration = FakeRegistration(.notRegistered)
        let agent = BundledServerAgent(registration: registration, cliInstalled: { cliInstalled })

        #expect(agent.state == .cliInstalled)
        #expect(throws: BundledServerAgent.Failure.cliInstalled) { try agent.turnOn() }
        #expect(registration.registers == 0)

        cliInstalled = false
        try agent.turnOn()
        #expect(agent.state == .on)

        cliInstalled = true
        #expect(agent.state == .cliInstalled)
        #expect(agent.isRegistered)
        try agent.turnOff()
        #expect(registration.unregisters == 1)
        #expect(!agent.isRegistered)
    }
}
