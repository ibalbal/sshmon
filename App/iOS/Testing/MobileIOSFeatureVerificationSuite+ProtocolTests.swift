#if DEBUG
import Foundation
import SSHMonCore

extension MobileIOSFeatureVerificationSuite {
    static func runProtocolAndLifecycleChecks(check: (String, () throws -> Void) -> Void) {
        check("8. Terminal Activity Detection & On-Demand Mesh Hibernation") {
            guard let approvalProbe = TerminalScreenActivityProbe.analyzeViewport(
                text: "Vite ready at http://localhost:5173/\nDo you want to proceed?\n❯ 1. Yes\n  2. No"
            ), approvalProbe.activity.isWaitingApproval, approvalProbe.detectedLocalhostPort == 5173 else {
                throw TestFailure("AI approval / localhost port detection failed")
            }

            let idlePolicy = MobileMeshHibernationPolicy(
                hasLoggedInMeshBundle: true,
                activeMeshTerminalCount: 0,
                activeMeshDemandTokens: 0,
                isMeshSettingsVisible: false
            )
            let activePolicy = MobileMeshHibernationPolicy(
                hasLoggedInMeshBundle: true,
                activeMeshTerminalCount: 1,
                activeMeshDemandTokens: 0,
                isMeshSettingsVisible: false
            )
            guard idlePolicy.shouldHibernate && !activePolicy.shouldHibernate && activePolicy.requiresAwakeMesh else {
                throw TestFailure("On-demand Mesh hibernation policy mismatch")
            }
        }

        runTerminalSplitChecks(check: check)
    }
}
#endif
