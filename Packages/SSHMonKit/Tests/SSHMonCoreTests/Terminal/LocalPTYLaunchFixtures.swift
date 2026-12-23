import SSHMonShared
import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

final class ScriptedLocalPTYLauncher: AirTTYLocalPTYLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>]
    private var recorded: [AirTTYLocalPTYLaunchRequest] = []

    init(results: [Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>]) {
        self.queued = results
    }

    var requests: [AirTTYLocalPTYLaunchRequest] { lock.withLock { recorded } }

    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        let next: Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError> = lock.withLock {
            recorded.append(request)
            if !queued.isEmpty { return queued.removeFirst() }
            return .failure(.daemonUnavailable(message: "no scripted result"))
        }
        return try next.get()
    }
}

actor AsyncLaunchGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiters = enterWaiters
        enterWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enterWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

final class GatedLocalPTYLauncher: AirTTYLocalPTYLaunching, @unchecked Sendable {
    private let gate: AsyncLaunchGate
    private let result: Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>

    init(gate: AsyncLaunchGate, result: Result<AirTTYLocalPTYLaunchResult, AirTTYLocalPTYLaunchError>) {
        self.gate = gate
        self.result = result
    }

    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        _ = request
        await gate.enterAndWait()
        return try result.get()
    }
}
