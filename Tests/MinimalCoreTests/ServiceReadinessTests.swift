import Foundation
import XCTest
@testable import MinimalCore

private let loggedOutReply = ProcessOutput(stdout: Data(#"{"configured":true,"registered":false,"loggedIn":false,"sessionIsValid":false,"deviceName":""}"#.utf8), stderr: Data(), status: 0)
private let loggedInReply = ProcessOutput(stdout: Data(#"{"configured":true,"registered":true,"loggedIn":true,"sessionIsValid":true,"user":{"username":"fixture_user","uid":"synthetic"},"deviceName":"synthetic"}"#.utf8), stderr: Data(), status: 0)
private let unavailableReply = ProcessOutput(stdout: Data(), stderr: Data("synthetic unavailable".utf8), status: 1)

private actor ReadinessScript {
    enum Step { case output(ProcessOutput), timeout, wait }
    private var steps: [Step]
    private(set) var budgets: [TimeInterval] = []
    private let started: (() -> Void)?
    init(_ steps: [Step], started: (() -> Void)? = nil) { self.steps = steps; self.started = started }
    func run(_ budget: TimeInterval) async throws -> ProcessOutput {
        budgets.append(budget)
        started?()
        let step = steps.isEmpty ? .output(unavailableReply) : steps.removeFirst()
        switch step {
        case .output(let output): return output
        case .timeout: throw ProcessRunnerError.timedOut
        case .wait:
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return loggedOutReply
        }
    }
}

private final class ReadinessStates: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ServiceProcessState]
    init(_ states: [ServiceProcessState]) { self.states = states }
    func next() -> ServiceProcessState {
        lock.lock(); defer { lock.unlock() }
        return states.count > 1 ? states.removeFirst() : states[0]
    }
}

final class ServiceReadinessTests: XCTestCase {
    func testOfficialStatusDistinguishesReachableLoggedOutFromUnavailable() throws {
        XCTAssertEqual(try ServiceReadinessCheck.parse(loggedOutReply), .needsAccount)
        XCTAssertEqual(try ServiceReadinessCheck.parse(loggedInReply), .signedIn)
        XCTAssertNil(try ServiceReadinessCheck.parse(unavailableReply))
        let cachedUser = ProcessOutput(stdout: Data(#"{"loggedIn":false,"user":{"username":"fixture_user"}}"#.utf8), stderr: Data(), status: 0)
        XCTAssertEqual(try ServiceReadinessCheck.parse(cachedUser), .needsAccount)
    }

    func testMalformedSuccessNeverBecomesAProvisioningPrompt() {
        for raw in ["", "{}", "[]", #"{"loggedIn":0}"#, #"{"loggedIn":"false"}"#,
                    #"{"loggedIn":true}"#, #"{"loggedIn":true,"user":{"username":"BAD USER"}}"#] {
            XCTAssertThrowsError(try ServiceReadinessCheck.parse(ProcessOutput(stdout: Data(raw.utf8), stderr: Data(), status: 0))) {
                XCTAssertEqual($0 as? ServiceStartupError, .invalidReply)
            }
        }
    }

    func testSlowStartupRetriesTimeoutsAndUnavailableUntilReady() async throws {
        let script = ReadinessScript([.timeout, .output(unavailableReply), .output(loggedOutReply)])
        let result = try await ServiceReadinessCheck.wait(timeout: 1, retryInterval: 0.01,
            state: { .running }, probe: { try await script.run($0) })
        XCTAssertEqual(result, .needsAccount)
        let budgets = await script.budgets
        XCTAssertEqual(budgets.count, 3)
        XCTAssertTrue(budgets.allSatisfy { $0 > 0 && $0 <= 1 })
        XCTAssertLessThan(budgets[2], budgets[0])
    }

    func testStartupHasAnOverallDeadline() async {
        let script = ReadinessScript([])
        let start = Date()
        do {
            _ = try await ServiceReadinessCheck.wait(timeout: 0.06, retryInterval: 0.01,
                state: { .running }, probe: { try await script.run($0) })
            XCTFail("Expected deadline")
        } catch { XCTAssertEqual(error as? ServiceStartupError, .timedOut) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        let budgets = await script.budgets
        XCTAssertGreaterThan(budgets.count, 1)
        XCTAssertTrue(budgets.allSatisfy { $0 <= 0.06 })
    }

    func testCancellationInterruptsAnActiveProbeWithoutRetry() async {
        let started = expectation(description: "Synthetic readiness probe started")
        let script = ReadinessScript([.wait], started: { started.fulfill() })
        let task = Task {
            try await ServiceReadinessCheck.wait(timeout: 20, state: { .running }, probe: { try await script.run($0) })
        }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        let count = await script.budgets.count
        XCTAssertEqual(count, 1)
    }

    func testCancellationInterruptsRetryDelay() async {
        let started = expectation(description: "Synthetic probe finished unavailable")
        let script = ReadinessScript([], started: { started.fulfill() })
        let task = Task {
            try await ServiceReadinessCheck.wait(timeout: 20, retryInterval: 5,
                state: { .running }, probe: { try await script.run($0) })
        }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        let count = await script.budgets.count
        XCTAssertEqual(count, 1)
    }

    func testTrustAndSafetyFailuresDoNotRetry() async {
        do {
            _ = try await ServiceReadinessCheck.wait(timeout: 1, state: { .running },
                probe: { _ in throw KeybaseExecutableError.bundledBackendRejected })
            XCTFail("Expected trust failure")
        } catch { XCTAssertTrue(error is KeybaseExecutableError) }
        do {
            _ = try await ServiceReadinessCheck.wait(timeout: 1, state: { .running },
                probe: { _ in throw ProcessRunnerError.outputLimitExceeded })
            XCTFail("Expected safety limit")
        } catch ProcessRunnerError.outputLimitExceeded {} catch { XCTFail("Wrong error") }
    }

    func testExitedLaunchCanDiscoverPreexistingReadyService() async throws {
        let script = ReadinessScript([.output(loggedInReply)])
        let result = try await ServiceReadinessCheck.wait(timeout: 1, state: { .exited }, probe: { try await script.run($0) })
        XCTAssertEqual(result, .signedIn)
        let count = await script.budgets.count
        XCTAssertEqual(count, 1)
    }

    func testExitDuringProbeGetsOneFinalReadinessAttempt() async throws {
        let states = ReadinessStates([.running, .exited])
        let script = ReadinessScript([.output(unavailableReply), .output(loggedOutReply)])
        let result = try await ServiceReadinessCheck.wait(timeout: 1, state: { states.next() }, probe: { try await script.run($0) })
        XCTAssertEqual(result, .needsAccount)
        let count = await script.budgets.count
        XCTAssertEqual(count, 2)
    }

    func testExitedServiceDoesNotRetryForever() async {
        let script = ReadinessScript([])
        do {
            _ = try await ServiceReadinessCheck.wait(timeout: 1, state: { .exited }, probe: { try await script.run($0) })
            XCTFail("Expected exit")
        } catch { XCTAssertEqual(error as? ServiceStartupError, .exited) }
        let count = await script.budgets.count
        XCTAssertEqual(count, 1)
    }
}
