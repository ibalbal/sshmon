import Darwin
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import SSHMonApp

@Suite
struct DaemonLaunchAgentJobParsingTests {
    private static let fixedStartTime: @Sendable (Int32) -> (UInt64, UInt64)? = { pid in
        (1_735_260_000 + UInt64(pid), 42_000)
    }

    // MARK: - Top-Level vs Nested Field Separation

    @Test
    func ignoresNestedFieldsInsideEnvironmentAndEndpoints() {
        let startTimeCalls = Mutex(0)
        let stdout = """
        gui/501/com.airtty.netd = {
        \tactive count = 0
        \tstate = not running
        \truns = 1
        \tlast exit code = 0
        \tenvironment = {
        \t\tpid = 9999
        \t\tstate = running
        \t\tjob state = spawn failed
        \t\truns = 42
        \t\tlast exit code = 78: EX_CONFIG
        \t}
        \tendpoints = {
        \t\t"com.airtty.nested" = {
        \t\t\tpid = 8888
        \t\t\tstate = running
        \t\t}
        \t}
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(stdout: stdout) { pid in
            startTimeCalls.withLock { $0 += 1 }
            return Self.fixedStartTime(pid)
        }

        #expect(state == .stopped)
        #expect(startTimeCalls.withLock { $0 } == 0)
    }

    @Test
    func ignoresNestedSpawnFailedAppearingBeforeTopLevelRunning() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tendpoints = {
        \t\t"com.airtty.nested" = {
        \t\t\tstate = not running
        \t\t\tjob state = spawn failed
        \t\t\truns = 99
        \t\t\tlast exit code = 78: EX_CONFIG
        \t\t}
        \t}
        \tstate = running
        \tpid = 4242
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .running(DaemonLaunchAgentJobIdentity(
            pid: 4242,
            startSeconds: 1_735_264_242,
            startMicroseconds: 42_000
        )))
    }

    @Test
    func ignoresNestedSpawnFailedWhenTopLevelIsNormalStarting() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \truns = 1
        \tlast exit code = (never exited)
        \tresource coalition = {
        \t\tjob state = spawn failed
        \t\truns = 50
        \t\tlast exit code = 78: EX_CONFIG
        \t}
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .starting)
    }

    @Test
    func handlesEnvironmentArrowValuesContainingBracesAndEquals() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tenvironment = {
        \t\tTRICKY_OPEN => value = {
        \t\tTRICKY_CLOSE => }
        \t\tJSON => {"a": 1}
        \t}
        \tstate = spawn scheduled
        \truns = 3435
        \tlast exit code = 78: EX_CONFIG
        \tjob state = spawn failed
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .spawnFailed(runs: 3435, lastExitCode: 78))
    }

    @Test
    func ignoresUnbracedDoubleTabIndentedLinesAtDepthOne() {
        let startTimeCalls = Mutex(0)
        let stdout = """
        gui/501/com.airtty.netd = {
        \tstate = not running
        \t\tpid = 7777
        \t\tjob state = spawn failed
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(stdout: stdout) { pid in
            startTimeCalls.withLock { $0 += 1 }
            return Self.fixedStartTime(pid)
        }

        #expect(state == .stopped)
        #expect(startTimeCalls.withLock { $0 } == 0)
    }

    // MARK: - Running, Starting, Stopped & Spawn Failed

    @Test
    func parsesRunningJobEvenWithHistoricalNonZeroExitCode() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tactive count = 1
        \tstate = running
        \tpid = 5150
        \truns = 3
        \tlast exit code = 78: EX_CONFIG
        \tjob state = running
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .running(DaemonLaunchAgentJobIdentity(
            pid: 5150,
            startSeconds: 1_735_265_150,
            startMicroseconds: 42_000
        )))
    }

    @Test
    func parsesSpawningAndXpcproxyStates() {
        let spawningWithPID = """
        gui/501/com.airtty.netd = {
        \tstate = spawning
        \tpid = 6000
        }
        """
        let spawningWithoutPID = """
        gui/501/com.airtty.netd = {
        \tstate = spawning
        \truns = 1
        }
        """
        let xpcproxyWithoutPID = """
        gui/501/com.airtty.netd = {
        \tstate = xpcproxy
        \truns = 1
        }
        """

        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: spawningWithPID, processStartTime: Self.fixedStartTime
            ) == .running(DaemonLaunchAgentJobIdentity(
                pid: 6000, startSeconds: 1_735_266_000, startMicroseconds: 42_000
            ))
        )
        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: spawningWithoutPID, processStartTime: Self.fixedStartTime
            ) == .starting
        )
        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: xpcproxyWithoutPID, processStartTime: Self.fixedStartTime
            ) == .starting
        )
    }

    @Test
    func parsesFaultMachineSampleAsSpawnFailed() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \tparent bundle version = 28
        \truns = 3435
        \tlast exit code = 78: EX_CONFIG
        \tjob state = spawn failed
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .spawnFailed(runs: 3435, lastExitCode: 78))
    }

    @Test
    func parsesSpawnFailedForStoppedOrWaitingStatesWithPlainNumericExitCode() {
        let stoppedFailed = """
        gui/501/com.airtty.netd = {
        \tstate = not running
        \truns = 7
        \tlast exit code = 126
        \tjob state = spawn failed
        }
        """
        let waitingFailed = """
        gui/501/com.airtty.netd = {
        \tstate = waiting
        \truns = 2
        \tlast exit code = 1
        \tjob state = spawn failed
        }
        """

        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: stoppedFailed, processStartTime: Self.fixedStartTime
            ) == .spawnFailed(runs: 7, lastExitCode: 126)
        )
        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: waitingFailed, processStartTime: Self.fixedStartTime
            ) == .spawnFailed(runs: 2, lastExitCode: 1)
        )
    }

    @Test
    func parsesSingleScheduledSpawnAndHistoricalExitWithoutSpawnFailedAsStarting() {
        let freshScheduled = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \truns = 1
        \tlast exit code = (never exited)
        }
        """
        let historicalExitWithoutSpawnFailed = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \truns = 5
        \tlast exit code = 78: EX_CONFIG
        \tjob state = exited
        }
        """

        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: freshScheduled, processStartTime: Self.fixedStartTime
            ) == .starting
        )
        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: historicalExitWithoutSpawnFailed, processStartTime: Self.fixedStartTime
            ) == .starting
        )
    }

    @Test
    func parsesStoppedAndWaitingWithoutSpawnFailedAsStopped() {
        let cleanStopped = """
        gui/501/com.airtty.netd = {
        \tstate = not running
        \truns = 1
        \tlast exit code = 0
        \tjob state = exited
        }
        """
        let waitingNeverRan = """
        gui/501/com.airtty.netd = {
        \tstate = waiting
        \truns = 0
        \tlast exit code = (never exited)
        }
        """
        let historicalFailureStopped = """
        gui/501/com.airtty.netd = {
        \tstate = not running
        \truns = 4
        \tlast exit code = 78: EX_CONFIG
        \tjob state = exited
        }
        """

        for sample in [cleanStopped, waitingNeverRan, historicalFailureStopped] {
            #expect(
                SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                    stdout: sample, processStartTime: Self.fixedStartTime
                ) == .stopped
            )
        }
    }

    // MARK: - Exit 76 (Normal Binary Replacement Handoff)

    @Test
    func parsesExit76ScheduledRespawnAsStarting() {
        let plain76 = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \truns = 2
        \tlast exit code = 76
        }
        """
        let named76 = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \truns = 2
        \tlast exit code = 76: EX_PROTOCOL
        \tjob state = exited
        }
        """

        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: plain76, processStartTime: Self.fixedStartTime
            ) == .starting
        )
        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: named76, processStartTime: Self.fixedStartTime
            ) == .starting
        )
    }

    @Test
    func neverClassifiesExit76AsSpawnFailed() {
        let spawnFailedWithPlain76 = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \truns = 2
        \tlast exit code = 76
        \tjob state = spawn failed
        }
        """
        let spawnFailedWithNamed76 = """
        gui/501/com.airtty.netd = {
        \tstate = spawn scheduled
        \truns = 2
        \tlast exit code = 76: EX_PROTOCOL
        \tjob state = spawn failed
        }
        """
        let stoppedWith76 = """
        gui/501/com.airtty.netd = {
        \tstate = not running
        \truns = 2
        \tlast exit code = 76: EX_PROTOCOL
        \tjob state = exited
        }
        """

        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: spawnFailedWithPlain76, processStartTime: Self.fixedStartTime
            ) == .indeterminate
        )
        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: spawnFailedWithNamed76, processStartTime: Self.fixedStartTime
            ) == .indeterminate
        )
        #expect(
            SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                stdout: stoppedWith76, processStartTime: Self.fixedStartTime
            ) == .stopped
        )
    }

    // MARK: - Observation Uncertainty, Contradictions & Format Changes

    @Test
    func returnsIndeterminateWhenKernelStartTimeUnavailable() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tstate = running
        \tpid = 9001
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(stdout: stdout) { _ in nil }
        #expect(state == .indeterminate)
    }

    @Test
    func returnsIndeterminateForRunningStateWithoutPIDOrContradictoryFields() {
        let samples = [
            "gui/501/com.airtty.netd = {\n\tstate = running\n}",
            "gui/501/com.airtty.netd = {\n\tstate = not running\n\tjob state = running\n}",
            "gui/501/com.airtty.netd = {\n\tstate = not running\n\tpid = 1234\n}",
            "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\tpid = 1234\n}",
            "gui/501/com.airtty.netd = {\n\tstate = running\n\tpid = 1234\n\tjob state = spawn failed\n}",
            "gui/501/com.airtty.netd = {\n\tstate = running\n\tpid = 1234\n\tjob state = exited\n}",
        ]

        for sample in samples {
            #expect(
                SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                    stdout: sample, processStartTime: Self.fixedStartTime
                ) == .indeterminate
            )
        }
    }

    @Test
    func returnsIndeterminateWhenSpawnFailedEvidenceIsIncompleteOrCleanExit() {
        let samples = [
            "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\truns = 5\n\tlast exit code = 0\n\tjob state = spawn failed\n}",
            "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\truns = 5\n\tlast exit code = (never exited)\n\tjob state = spawn failed\n}",
            "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\truns = 5\n\tjob state = spawn failed\n}",
            "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\tlast exit code = 78: EX_CONFIG\n\tjob state = spawn failed\n}",
            "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\truns = 0\n\tlast exit code = 78: EX_CONFIG\n\tjob state = spawn failed\n}",
        ]

        for sample in samples {
            #expect(
                SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                    stdout: sample, processStartTime: Self.fixedStartTime
                ) == .indeterminate
            )
        }
    }

    @Test
    func returnsIndeterminateOnMalformedTruncatedOrChangedOutputFormat() {
        let samples = [
            "",
            "gui/501/com.airtty.netd = {\n\tstate = not running\n",
            "\tstate = not running\n",
            "{\"state\": \"not running\"}",
            "gui/501/com.airtty.netd = {\n\tstate = not running\n}\nextra = {\n}",
            "gui/501/com.airtty.netd = {\n\tstate = future_launchd_state\n}",
            "gui/501/com.airtty.netd = {\n\tstate = running\n\tpid = 0\n}",
            "gui/501/com.airtty.netd = {\n\tstate = running\n\tpid = -5\n}",
            "gui/501/com.airtty.netd = {\n\tstate = running\n\tpid = invalid\n}",
            "gui/501/com.airtty.netd = {\n\tstate = not running\n\truns = -1\n}",
            "gui/501/com.airtty.netd = {\n\tstate = not running\n\tlast exit code = EX_CONFIG\n}",
            "gui/501/com.airtty.netd = {\n\tstate = running\n\tstate = not running\n\tpid = 123\n}",
        ]

        for sample in samples {
            #expect(
                SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
                    stdout: sample, processStartTime: Self.fixedStartTime
                ) == .indeterminate
            )
        }
    }

    // MARK: - macOS 27.2.1 Nested LWCR & Indentation-Framing Regression Coverage

    @Test
    func parsesMacOS27FullLWCRSampleAsSpawnFailed() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tactive count = 0
        \tpath = (submitted by smd.501)
        \ttype = Bundle
        \tstate = spawn scheduled
        \tbundle id = com.airtty.mac
        \tprogram = Contents/Helpers/sshmon-netd
        \tparent bundle version = 28
        \tBTM uuid = 00000000-0000-0000-0000-000000000001
        \targuments = {
        \t\tContents/Helpers/sshmon-netd
        \t}
        \tinherited environment = {
        \t\tSSH_AUTH_SOCK => /private/tmp/com.apple.launchd.example/Listeners
        \t\tTMPDIR => /var/folders/example/T/
        \t}
        \tdefault environment = {
        \t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin
        \t}
        \tenvironment = {
        \t\tXPC_SERVICE_NAME => com.airtty.netd
        \t}
        \tLWCR = {
        \t\t"reqs" => {
        \t\t\t"cdhash" => {
        \t\t\t\t"$in" => [
        \t\t\t\t\t0 = \t\t\t\t]
        \t\t\t}
        \t\t}
        \t\t"vers" => 1
        \t\t"comp" => 1
        \t\t"ccat" => 0
        \t}
        \tdomain = gui/501 [100003]
        \tasid = 100003
        \tminimum runtime = 10
        \tbase timeout = 30
        \truns = 5079
        \tlast exit code = 78: EX_CONFIG
        \tendpoints = {
        \t\t0x10001 M A com.airtty.netd
        \t}
        \tresource coalition = {
        \t\tID = 401
        \t\tstate = active
        \t}
        \tjob state = spawn failed
        \tproperties = partial import | runatload | resolve program | needs LWCR update | has LWCR
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .spawnFailed(runs: 5079, lastExitCode: 78))
    }

    @Test
    func parsesMacOS27RunningLaunchAgentWithNestedLWCRBlock() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tactive count = 1
        \tpath = (submitted by smd.501)
        \ttype = Bundle
        \tstate = running
        \tpid = 51234
        \targuments = {
        \t\tContents/Helpers/sshmon-netd
        \t}
        \tenvironment = {
        \t\tTRICKY_OPEN => value = {
        \t\tTRICKY_CLOSE => }
        \t}
        \tLWCR = {
        \t\t"reqs" => {
        \t\t\t"cdhash" => {
        \t\t\t\t"$in" => [
        \t\t\t\t\t0 = \t\t\t\t]
        \t\t\t}
        \t\t\t"$and" => {
        \t\t\t\t"team-identifier" => "TEAMID0001"
        \t\t\t\t"signing-identifier" => "com.airtty.mac.netd"
        \t\t\t}
        \t\t}
        \t\t"vers" => 1
        \t\t"comp" => 1
        \t\t"ccat" => 0
        \t}
        \truns = 1
        \tlast exit code = (never exited)
        \tresource coalition = {
        \t\tpid = 99999
        \t\tstate = not running
        \t\tjob state = spawn failed
        \t}
        \tjob state = running
        \tproperties = runatload | has LWCR
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .running(DaemonLaunchAgentJobIdentity(
            pid: 51234,
            startSeconds: 1_735_311_234,
            startMicroseconds: 42_000
        )))
    }

    @Test
    func handlesEmptyBlocksAnonymousSubBlocksAndEmbeddedOpenBraceScalars() {
        let stdout = """
        gui/501/com.airtty.netd = {
        \tfoo = {}
        \tbar = { }
        \t{}
        \tworking directory = /tmp/dir = {
        \targuments = {
        \t}
        \t{
        \t\t"nested" => {
        \t\t\t"deeper" => {
        \t\t\t\tpid = 9999
        \t\t\t\tstate = running
        \t\t\t}
        \t\t}
        \t}
        \tstate = spawn scheduled
        \truns = 12
        \tlast exit code = 78: EX_CONFIG
        \tjob state = spawn failed
        }
        """

        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: stdout,
            processStartTime: Self.fixedStartTime
        )

        #expect(state == .spawnFailed(runs: 12, lastExitCode: 78))
    }

    @Test(arguments: [
        // Unclosed LWCR sub-block truncated directly at 0-tab root close (even with nested closing braces).
        "gui/501/com.airtty.netd = {\n\tstate = not running\n\tLWCR = {\n\t\t\"reqs\" => {\n\t\t}\n}",
        // Unclosed LWCR sub-block truncated at EOF.
        "gui/501/com.airtty.netd = {\n\tstate = not running\n\tLWCR = {\n\t\t\"reqs\" => {\n",
        // Unclosed sub-block colliding with subsequent 1-tab scalar field.
        "gui/501/com.airtty.netd = {\n\tLWCR = {\n\t\t\"reqs\" => {\n\tstate = not running\n}",
        // Unclosed sub-block colliding with subsequent 1-tab sub-block that closes.
        "gui/501/com.airtty.netd = {\n\tstate = running\n\tpid = 1234\n\tLWCR = {\n\t\t\"reqs\" => {\n\tenvironment = {\n\t\tFOO => bar\n\t}\n}",
        // Unmatched 1-tab closing brace in root when no sub-block is open.
        "gui/501/com.airtty.netd = {\n\tstate = not running\n\t}\n}",
        // Indented root opener (tab or space).
        "\tgui/501/com.airtty.netd = {\n\tstate = not running\n}",
        " gui/501/com.airtty.netd = {\n\tstate = not running\n}",
        // Space-indented root close or tab+space sub-block close.
        "gui/501/com.airtty.netd = {\n\tstate = not running\n }",
        "gui/501/com.airtty.netd = {\n\tLWCR = {\n\t\t\"vers\" => 1\n\t }\n\tstate = not running\n}",
        // Column-0 non-closing lines inside root.
        "gui/501/com.airtty.netd = {\nstate = not running\n}",
        "gui/501/com.airtty.netd = {\n\tstate = not running\npid = 1234\n}",
        // Malformed root header.
        "= {\n\tstate = not running\n}",
        "gui/501/com.airtty.netd => {\n\tstate = not running\n}",
        // Malformed indentation (tab+space or leading spaces) must fail closed, never silently drop contradicting fields.
        "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\t pid = 1234\n\truns = 5079\n\tlast exit code = 78: EX_CONFIG\n\tjob state = spawn failed\n}",
        "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n  pid = 1234\n\truns = 5079\n\tlast exit code = 78: EX_CONFIG\n\tjob state = spawn failed\n}",
        "gui/501/com.airtty.netd = {\n\tstate = not running\n\t state = running\n}",
        "gui/501/com.airtty.netd = {\n\tstate = spawn scheduled\n\truns = 5079\n\t last exit code = 76\n\tlast exit code = 78: EX_CONFIG\n\tjob state = spawn failed\n}",
        "gui/501/com.airtty.netd = {\n\tstate = not running\n\t LWCR = {\n\t\t\"vers\" => 1\n}",
        "gui/501/com.airtty.netd = {\n\tstate = not running\n  LWCR = {\n\t\t\"vers\" => 1\n}",
        // Conservative fail-closed policy: unindented, 1-tab, or space-indented continuation lines inside a sub-block.
        "gui/501/com.airtty.netd = {\n\tenvironment = {\n\t\tFOO => first\nsecond\n\t}\n\tstate = not running\n}",
        "gui/501/com.airtty.netd = {\n\tenvironment = {\n\t\tFOO => first\n  second\n\t}\n\tstate = not running\n}",
        "gui/501/com.airtty.netd = {\n\tenvironment = {\n\t\tFOO => first\n\tsecond\n\t}\n\tstate = not running\n}",
    ])
    func rejectsMalformedIndentationAndUnclosedSubBlocks(sample: String) {
        let state = SystemDaemonLaunchAgentService.parseLaunchctlPrintJobState(
            stdout: sample,
            processStartTime: Self.fixedStartTime
        )
        #expect(state == .indeterminate)
    }

    // MARK: - Default-Root Guard & System Service Adapter

    @Test
    func defaultRootGuardBlocksXCTestAndOverriddenRoots() async {
        #expect(!SystemDaemonLaunchAgentService.defaultAllowsLaunchdAccess())
        #expect(!SystemDaemonLaunchAgentService.allowsLaunchdAccess(isXCTestHost: true) { false })
        #expect(!SystemDaemonLaunchAgentService.allowsLaunchdAccess(isXCTestHost: false) { true })
        #expect(SystemDaemonLaunchAgentService.allowsLaunchdAccess(isXCTestHost: false) { false })

        let service = SystemDaemonLaunchAgentService()
        #expect(await service.currentJobState() == .indeterminate)
    }

    @Test
    func nonDefaultRootNeverInvokesProcessRunner() async {
        let runnerCalls = Mutex(0)
        let service = SystemDaemonLaunchAgentService(
            allowsLaunchdAccess: { false },
            isPlistBundled: { true },
            processRunner: { _, _ in
                runnerCalls.withLock { $0 += 1 }
                return LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 0, stdout: Data())
            },
            processStartTime: Self.fixedStartTime
        )

        #expect(await service.currentJobState() == .indeterminate)
        #expect(runnerCalls.withLock { $0 } == 0)

        do {
            try await service.kickstart(restarting: false)
            Issue.record("expected kickstart to reject non-default root")
        } catch let error as POSIXError {
            #expect(error.code == .ENOTSUP)
        } catch {
            Issue.record("unexpected kickstart error: \(error)")
        }

        do {
            try service.register()
            Issue.record("expected register to reject non-default root")
        } catch let error as POSIXError {
            #expect(error.code == .ENOTSUP)
        } catch {
            Issue.record("unexpected register error: \(error)")
        }
        #expect(runnerCalls.withLock { $0 } == 0)
    }

    #if SSHMON_MAS
    @Test
    func masBuildDisablesLaunchdAccessAndReturnsSandboxStatus() async {
        let service = SystemDaemonLaunchAgentService()
        #expect(!service.isPlistBundled)
        #expect(service.currentStatus() == .unsupportedInSandbox)
        #expect(await service.currentJobState() == .indeterminate)
        do {
            try service.register()
            Issue.record("expected MAS register to throw ENOTSUP")
        } catch let error as POSIXError {
            #expect(error.code == .ENOTSUP)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        do {
            try await service.kickstart(restarting: false)
            Issue.record("expected MAS kickstart to throw ENOTSUP")
        } catch let error as POSIXError {
            #expect(error.code == .ENOTSUP)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
    #else
    @Test
    func launchctlPrintMapsExit113ToMissingAndOtherFailuresToIndeterminate() async {
        let recordedArgs = Mutex<[[String]]>([])
        let recordedCapture = Mutex<[Bool]>([])

        func makeService(
            result: @escaping @Sendable () throws -> LaunchctlProcessOutput
        ) -> SystemDaemonLaunchAgentService {
            SystemDaemonLaunchAgentService(
                plistName: "com.airtty.netd.plist",
                allowsLaunchdAccess: { true },
                isPlistBundled: { true },
                processRunner: { args, capture in
                    recordedArgs.withLock { $0.append(args) }
                    recordedCapture.withLock { $0.append(capture) }
                    return try result()
                },
                processStartTime: Self.fixedStartTime
            )
        }

        let missingState = await makeService {
            LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 113, stdout: Data())
        }.currentJobState()
        #expect(missingState == .missing)
        #expect(recordedArgs.withLock { $0.first } == ["print", "gui/\(getuid())/com.airtty.netd"])
        #expect(recordedCapture.withLock { $0.first } == true)

        // Non-zero command exit (including 78) must never be mistaken for a job exit code.
        let commandExit78 = await makeService {
            LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 78, stdout: Data())
        }.currentJobState()
        #expect(commandExit78 == .indeterminate)

        let signaled = await makeService {
            LaunchctlProcessOutput(terminationReason: .uncaughtSignal, terminationStatus: SIGTERM, stdout: Data())
        }.currentJobState()
        #expect(signaled == .indeterminate)

        let thrown = await makeService {
            throw POSIXError(.EIO)
        }.currentJobState()
        #expect(thrown == .indeterminate)

        let invalidUTF8 = await makeService {
            LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 0, stdout: Data([0xFF, 0xFE]))
        }.currentJobState()
        #expect(invalidUTF8 == .indeterminate)

        let running = await makeService {
            let text = "gui/501/com.airtty.netd = {\n\tstate = running\n\tpid = 321\n}\n"
            return LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 0, stdout: Data(text.utf8))
        }.currentJobState()
        #expect(running == .running(DaemonLaunchAgentJobIdentity(
            pid: 321, startSeconds: 1_735_260_321, startMicroseconds: 42_000
        )))
    }

    @Test
    func kickstartPassesRestartFlagAndPreservesExitCodes() async throws {
        let captured = Mutex<[(args: [String], captureStdout: Bool)]>([])
        let target = "gui/\(getuid())/com.airtty.netd"

        let successService = SystemDaemonLaunchAgentService(
            plistName: "com.airtty.netd.plist",
            allowsLaunchdAccess: { true },
            isPlistBundled: { true },
            processRunner: { args, capture in
                captured.withLock { $0.append((args, capture)) }
                return LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 0, stdout: Data())
            },
            processStartTime: Self.fixedStartTime
        )

        try await successService.kickstart(restarting: false)
        try await successService.kickstart(restarting: true)
        let recorded = captured.withLock { $0 }
        #expect(recorded.count == 2)
        #expect(recorded[0].args == ["kickstart", target])
        #expect(recorded[0].captureStdout == false)
        #expect(recorded[1].args == ["kickstart", "-k", target])
        #expect(recorded[1].captureStdout == false)

        let notFoundService = SystemDaemonLaunchAgentService(
            allowsLaunchdAccess: { true },
            isPlistBundled: { true },
            processRunner: { _, _ in
                LaunchctlProcessOutput(terminationReason: .exit, terminationStatus: 113, stdout: Data())
            }
        )
        do {
            try await notFoundService.kickstart(restarting: false)
            Issue.record("expected exit 113 error")
        } catch let error as AirTTYLaunchAgentStartError {
            #expect(error == .exitCode(113))
            #expect(error.isServiceNotFound)
        }

        let signalService = SystemDaemonLaunchAgentService(
            allowsLaunchdAccess: { true },
            isPlistBundled: { true },
            processRunner: { _, _ in
                LaunchctlProcessOutput(terminationReason: .uncaughtSignal, terminationStatus: SIGKILL, stdout: Data())
            }
        )
        do {
            try await signalService.kickstart(restarting: true)
            Issue.record("expected signal exit error")
        } catch let error as AirTTYLaunchAgentStartError {
            #expect(error == .exitCode(128 + SIGKILL))
            #expect(!error.isServiceNotFound)
        }
    }

    @Test
    @MainActor
    func asyncProcessRunnerExecutesOffMainThreadAndCancelsPromptly() async throws {
        let output = try await SystemDaemonLaunchAgentService.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/echo"),
            arguments: ["airtty-launchctl-ok"],
            captureStdout: true
        )
        #expect(output.terminationReason == .exit)
        #expect(output.terminationStatus == 0)
        #expect(String(data: output.stdout, encoding: .utf8) == "airtty-launchctl-ok\n")

        let launched = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            try await SystemDaemonLaunchAgentService.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                captureStdout: true,
                onLaunch: {
                    launched.continuation.yield(())
                    launched.continuation.finish()
                }
            )
        }

        var iterator = launched.stream.makeAsyncIterator()
        _ = await iterator.next()
        let clock = ContinuousClock()
        let startedCancel = clock.now
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("expected sleep process cancellation")
        } catch is CancellationError {
            let elapsed = startedCancel.duration(to: clock.now)
            #expect(elapsed < .seconds(5))
        }
    }
    #endif

    // MARK: - Controller Async Wrapping & Off-Main-Thread Isolation

    @Test
    @MainActor
    func controllerRunsSyncServiceMethodsOffMainThreadAndPropagatesErrors() async throws {
        let stub = OffMainThreadCheckService(statusToReturn: .requiresApproval)
        let controller = DaemonLaunchAgentController(service: stub)

        #expect(controller.plistName == stub.plistName)
        #expect(controller.isPlistBundled == true)

        let status = await controller.currentStatus()
        #expect(status == .requiresApproval)
        #expect(stub.statusRanOnMainThread == false)

        try await controller.register()
        #expect(stub.registerRanOnMainThread == false)
        #expect(stub.registerCallCount == 1)

        let failingStub = OffMainThreadCheckService(registerError: POSIXError(.EACCES))
        let failingController = DaemonLaunchAgentController(service: failingStub)
        do {
            try await failingController.register()
            Issue.record("expected register error to propagate")
        } catch let error as POSIXError {
            #expect(error.code == .EACCES)
        }
    }

    @Test
    @MainActor
    func controllerHonorsCancellationForBlockedSyncCallsAndAsyncCalls() async {
        let enteredStatus = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let releaseStatus = BlockingGate()
        let statusStub = OffMainThreadCheckService(
            onStatusEnter: {
                enteredStatus.continuation.yield(())
                enteredStatus.continuation.finish()
            },
            statusGate: releaseStatus
        )
        let statusController = DaemonLaunchAgentController(service: statusStub)
        let statusTask = Task { @MainActor in
            await statusController.currentStatus()
        }
        var statusIter = enteredStatus.stream.makeAsyncIterator()
        _ = await statusIter.next()
        statusTask.cancel()
        let cancelledStatus = await statusTask.value
        releaseStatus.signal()
        #expect(cancelledStatus == .unknown)

        let enteredRegister = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let releaseRegister = BlockingGate()
        let registerStub = OffMainThreadCheckService(
            onRegisterEnter: {
                enteredRegister.continuation.yield(())
                enteredRegister.continuation.finish()
            },
            registerGate: releaseRegister
        )
        let registerController = DaemonLaunchAgentController(service: registerStub)
        let registerTask = Task { @MainActor in
            try await registerController.register()
        }
        var registerIter = enteredRegister.stream.makeAsyncIterator()
        _ = await registerIter.next()
        registerTask.cancel()
        do {
            try await registerTask.value
            Issue.record("expected cancelled register to throw CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        releaseRegister.signal()

        let preCancelledStub = OffMainThreadCheckService()
        let preCancelledController = DaemonLaunchAgentController(service: preCancelledStub)
        let preCancelledJobTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await preCancelledController.currentJobState()
        }
        #expect(await preCancelledJobTask.value == .indeterminate)
        #expect(preCancelledStub.jobStateCallCount == 0)

        let preCancelledKickstartTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await preCancelledController.kickstart(restarting: false)
        }
        do {
            try await preCancelledKickstartTask.value
            Issue.record("expected pre-cancelled kickstart to throw CancellationError")
        } catch is CancellationError {
            #expect(preCancelledStub.kickstartCallCount == 0)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}

private final class BlockingGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func signal() { semaphore.signal() }
}

private final class OffMainThreadCheckService: DaemonLaunchAgentServicing {
    private struct State {
        var statusRanOnMainThread: Bool?
        var registerRanOnMainThread: Bool?
        var registerCallCount = 0
        var jobStateCallCount = 0
        var kickstartCallCount = 0
    }

    let plistName = "com.airtty.netd.plist"
    let isPlistBundled = true

    private let statusToReturn: DaemonLaunchAgentStatus
    private let registerError: (any Error)?
    private let onStatusEnter: (@Sendable () -> Void)?
    private let statusGate: BlockingGate?
    private let onRegisterEnter: (@Sendable () -> Void)?
    private let registerGate: BlockingGate?
    private let state = Mutex(State())

    init(
        statusToReturn: DaemonLaunchAgentStatus = .enabled,
        registerError: (any Error)? = nil,
        onStatusEnter: (@Sendable () -> Void)? = nil,
        statusGate: BlockingGate? = nil,
        onRegisterEnter: (@Sendable () -> Void)? = nil,
        registerGate: BlockingGate? = nil
    ) {
        self.statusToReturn = statusToReturn
        self.registerError = registerError
        self.onStatusEnter = onStatusEnter
        self.statusGate = statusGate
        self.onRegisterEnter = onRegisterEnter
        self.registerGate = registerGate
    }

    var statusRanOnMainThread: Bool? { state.withLock { $0.statusRanOnMainThread } }
    var registerRanOnMainThread: Bool? { state.withLock { $0.registerRanOnMainThread } }
    var registerCallCount: Int { state.withLock { $0.registerCallCount } }
    var jobStateCallCount: Int { state.withLock { $0.jobStateCallCount } }
    var kickstartCallCount: Int { state.withLock { $0.kickstartCallCount } }

    func currentStatus() -> DaemonLaunchAgentStatus {
        let onMain = Thread.isMainThread
        state.withLock { $0.statusRanOnMainThread = onMain }
        onStatusEnter?()
        statusGate?.wait()
        return statusToReturn
    }

    func matchesPeer(_ pid: Int32, expected: DaemonLaunchAgentJobIdentity) -> Bool {
        false
    }
    func currentJobState() async -> DaemonLaunchAgentJobState {
        state.withLock { $0.jobStateCallCount += 1 }
        return .stopped
    }

    func register() throws {
        let onMain = Thread.isMainThread
        state.withLock {
            $0.registerRanOnMainThread = onMain
            $0.registerCallCount += 1
        }
        onRegisterEnter?()
        registerGate?.wait()
        if let registerError { throw registerError }
    }

    func kickstart(restarting: Bool) async throws {
        state.withLock { $0.kickstartCallCount += 1 }
    }

    func openLoginItemsSettings() {}
}
