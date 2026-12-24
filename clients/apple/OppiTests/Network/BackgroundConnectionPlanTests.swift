import Testing
@testable import Oppi

@Suite("BackgroundConnectionPlan")
struct BackgroundConnectionPlanTests {
    @Test func suspendingAppHoldsSocketsWhileAgentsWork() {
        #expect(BackgroundConnectionPlan.resolve(
            hasActiveAgent: true, hasLiveAudio: true
        ) == .keepAliveForAgents)
    }

    @Test func suspendingAppDrainsLiveAudioWhenNoAgentWorks() {
        #expect(BackgroundConnectionPlan.resolve(
            hasActiveAgent: false, hasLiveAudio: true
        ) == .drainLiveAudio)
    }

    @Test func idleSuspendingAppClosesAfterGrace() {
        #expect(BackgroundConnectionPlan.resolve(
            hasActiveAgent: false, hasLiveAudio: false
        ) == .closeAfterGrace)
    }
}
