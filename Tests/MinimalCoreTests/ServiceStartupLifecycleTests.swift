import Foundation
import XCTest
@testable import MinimalCore

private let readyWithoutAccount = ProcessOutput(stdout: Data(#"{"loggedIn":false}"#.utf8), stderr: Data(), status: 0)

private actor PausedServiceProbe {
    private let started: () -> Void
    private var continuation: CheckedContinuation<ProcessOutput, Never>?
    private var didPause = false
    init(started: @escaping () -> Void) { self.started = started }
    func run(_ timeout: TimeInterval) async -> ProcessOutput {
        guard !didPause else { return readyWithoutAccount }
        didPause = true
        return await withCheckedContinuation {
            continuation = $0
            started()
        }
    }
    func resume() { continuation?.resume(returning: readyWithoutAccount); continuation = nil }
}

final class ServiceStartupLifecycleTests: XCTestCase {
    func testRestartWithoutOwnedServiceDoesNotValidateLaunchOrProbe() async {
        let service = ServiceController(executable: URL(fileURLWithPath: "/synthetic/unavailable"),
            validator: { _ in XCTFail("No owned service must not trigger a launch") },
            readinessProbe: { _ in XCTFail("No owned service must not be probed"); return readyWithoutAccount })
        do { _ = try await service.restartAndWait(timeout: 1); XCTFail("Expected no owner") }
        catch { XCTAssertEqual(error as? ServiceStartupError, .noOwnedService) }
        do { _ = try await service.waitUntilReady(timeout: 1); XCTFail("Expected no owner") }
        catch { XCTAssertEqual(error as? ServiceStartupError, .noOwnedService) }
        XCTAssertFalse(service.isRunning)
    }

    func testInvalidStartupTimeoutCannotLaunch() async {
        let service = ServiceController(executable: URL(fileURLWithPath: "/synthetic/unavailable"),
            validator: { _ in XCTFail("Invalid timeout must be checked before launch") })
        for timeout in [0.0, -1, .infinity, .nan, 601] {
            do { _ = try await service.startAndWait(timeout: timeout); XCTFail("Expected invalid timeout") }
            catch ProcessRunnerError.invalidParameters {} catch { XCTFail("Wrong error") }
        }
        XCTAssertFalse(service.isRunning)
    }

    func testInvalidRestartTimeoutDoesNotStopOwnedService() async throws {
        let fixture = try await ProcessFixture.make(.graceful)
        let service = ServiceController(executable: fixture.executable, validator: { _ in })
        defer { service.stop() }
        try service.start()
        _ = try await fixture.recordedPID()
        do { _ = try await service.restartAndWait(timeout: 0); XCTFail("Expected invalid timeout") }
        catch ProcessRunnerError.invalidParameters {} catch { XCTFail("Wrong error") }
        XCTAssertTrue(service.isRunning)
    }

    func testRestartReapsOldOwnedGroupAndLeavesOtherServiceAlone() async throws {
        let first = try await ProcessFixture.make(.ignoresSignals)
        let second = try await ProcessFixture.make(.graceful)
        let owned = ServiceController(executable: first.executable, validator: { _ in }, grace: 0.02,
            readinessProbe: { _ in readyWithoutAccount })
        let separate = ServiceController(executable: second.executable, validator: { _ in })
        defer { owned.stop(); separate.stop() }
        let initial = try await owned.startAndWait(timeout: 1)
        XCTAssertEqual(initial, .needsAccount)
        try separate.start()
        let oldPID = try await first.recordedPID(), oldDescendant = try await first.recordedPID("child")
        _ = try await second.recordedPID()
        try FileManager.default.removeItem(atPath: first.executable.path + ".pid")
        try FileManager.default.removeItem(atPath: first.executable.path + ".child")
        let result = try await owned.restartAndWait(timeout: 1)
        XCTAssertEqual(result, .needsAccount)
        let newPID = try await first.recordedPID()
        XCTAssertNotEqual(newPID, oldPID)
        XCTAssertTrue(owned.isRunning)
        XCTAssertTrue(separate.isRunning)
        await ProcessFixture.assertGone(oldPID)
        await ProcessFixture.assertGone(oldDescendant)
    }

    func testStoppedServiceCannotAcceptLateReadinessReply() async throws {
        let fixture = try await ProcessFixture.make(.graceful)
        let started = expectation(description: "Readiness reply suspended")
        let probe = PausedServiceProbe { started.fulfill() }
        let service = ServiceController(executable: fixture.executable, validator: { _ in },
            readinessProbe: { await probe.run($0) })
        defer { service.stop() }
        try service.start()
        let pid = try await fixture.recordedPID()
        let task = Task { try await service.waitUntilReady(timeout: 5) }
        await fulfillment(of: [started], timeout: 1)
        service.stop()
        await probe.resume()
        do { _ = try await task.value; XCTFail("Late reply must not reconnect") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(service.isRunning)
        await ProcessFixture.assertGone(pid)
    }

    func testRestartSupersedesOlderWaitWithoutStoppingReplacement() async throws {
        let fixture = try await ProcessFixture.make(.graceful)
        let started = expectation(description: "Old readiness reply suspended")
        let probe = PausedServiceProbe { started.fulfill() }
        let service = ServiceController(executable: fixture.executable, validator: { _ in },
            readinessProbe: { await probe.run($0) })
        defer { service.stop() }
        try service.start()
        _ = try await fixture.recordedPID()
        let task = Task { try await service.waitUntilReady(timeout: 5) }
        await fulfillment(of: [started], timeout: 1)
        let result = try await service.restartAndWait(timeout: 1)
        XCTAssertEqual(result, .needsAccount)
        await probe.resume()
        do { _ = try await task.value; XCTFail("Old reply must not reconnect") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(service.isRunning)
    }

    func testCancelledReadinessLeavesOwnedServiceAvailable() async throws {
        let fixture = try await ProcessFixture.make(.graceful)
        let started = expectation(description: "Cancellable readiness probe started")
        let service = ServiceController(executable: fixture.executable, validator: { _ in },
            readinessProbe: { _ in
                started.fulfill()
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return readyWithoutAccount
            })
        defer { service.stop() }
        try service.start()
        _ = try await fixture.recordedPID()
        let task = Task { try await service.waitUntilReady(timeout: 5) }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(service.isRunning)
    }

    func testObservedExitedLaunchCanStillCheckPreexistingReadiness() async throws {
        let fixture = try await ProcessFixture.make(.exitsLeavingChild)
        let service = ServiceController(executable: fixture.executable, validator: { _ in },
            readinessProbe: { _ in readyWithoutAccount })
        defer { service.stop() }
        try service.start()
        let pid = try await fixture.recordedPID(), descendant = try await fixture.recordedPID("child")
        for _ in 0..<100 where service.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(service.isRunning)
        let result = try await service.waitUntilReady(timeout: 1)
        XCTAssertEqual(result, .needsAccount)
        XCTAssertFalse(service.isRunning)
        await ProcessFixture.assertGone(pid)
        await ProcessFixture.assertGone(descendant)
    }
}
