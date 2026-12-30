import AppKit
import Foundation
import XCTest
import MinimalCore
@testable import MinimalKeybase

/// Deliberately permits a reply after cancellation so the UI must reject stale
/// completion itself. This fixture never starts a process or opens an account.
private final class ManualServiceStarter: ServiceStarting, @unchecked Sendable {
    private let lock = NSLock()
    private var running: Bool
    private var pending: [CheckedContinuation<ServiceReadiness, Error>] = []
    private var starts = 0
    private var restarts = 0
    private var completed = 0
    private var timeouts: [TimeInterval] = []

    init(running: Bool = false) { self.running = running }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return pending.count }
    var startCount: Int { lock.lock(); defer { lock.unlock() }; return starts }
    var restartCount: Int { lock.lock(); defer { lock.unlock() }; return restarts }
    var completedCount: Int { lock.lock(); defer { lock.unlock() }; return completed }
    var requestedTimeouts: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return timeouts }

    func startAndWait(timeout: TimeInterval) async throws -> ServiceReadiness {
        try await wait(restart: false, timeout: timeout)
    }
    func restartAndWait(timeout: TimeInterval) async throws -> ServiceReadiness {
        try await wait(restart: true, timeout: timeout)
    }
    private func wait(restart: Bool, timeout: TimeInterval) async throws -> ServiceReadiness {
        defer { didComplete() }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); defer { lock.unlock() }
            if restart { restarts += 1 } else { starts += 1 }
            timeouts.append(timeout)
            running = true
            pending.append(continuation)
        }
    }
    private func didComplete() { lock.lock(); completed += 1; lock.unlock() }
    func finish(_ result: Result<ServiceReadiness, Error>, running: Bool? = nil) {
        lock.lock()
        if let running { self.running = running }
        let continuation = pending.isEmpty ? nil : pending.removeFirst()
        lock.unlock()
        continuation?.resume(with: result)
    }
    func stop() { lock.lock(); running = false; lock.unlock() }
    func cancelPending() {
        lock.lock()
        let continuations = pending
        pending.removeAll()
        lock.unlock()
        continuations.forEach { $0.resume(throwing: CancellationError()) }
    }
}

private actor StartupChatFixture: ChatService {
    let conversation = Conversation(id: String(repeating: "a", count: 64), name: "alice,bob", topic: "", isTeam: false, unread: false, membership: .active)
    private(set) var calls: [String] = []
    private var policyFails = false
    func account() -> String { calls.append("account"); return "alice" }
    func prepareSecurity() throws {
        calls.append("policy")
        if policyFails { throw KeybaseClientError.previewsNotDisabled }
    }
    func conversations() -> [Conversation] { calls.append("inbox"); return [conversation] }
    func read(conversationID: String, next: String?) -> MessagePage {
        calls.append("read")
        return MessagePage(messages: [Message(id: "1", sender: "bob", body: "Synthetic startup fixture", timestamp: nil, isNotice: false)], next: nil, hasMore: false)
    }
    func markRead(conversationID: String, messageID: String, expectedAccount: String) { calls.append("mark") }
    func send(conversationID: String, body: String, expectedAccount: String) { calls.append("send") }
    func openDirect(usernames: String, expectedAccount: String) -> Conversation { calls.append("open"); return conversation }
    func openTeam(name: String, channel: String, expectedAccount: String) -> Conversation { calls.append("open"); return conversation }
    func failPolicy() { policyFails = true }
    func clearCalls() { calls.removeAll() }
}

@MainActor
final class ServiceControlsTests: XCTestCase {
    private func context(running: Bool = false) -> (ChatWindow, StartupChatFixture, ManualServiceStarter, AppController) {
        _ = NSApplication.shared
        let window = ChatWindow()
        let chat = StartupChatFixture()
        let starter = ManualServiceStarter(running: running)
        let controller = AppController(window: window, client: chat, service: starter)
        return (window, chat, starter, controller)
    }

    private func waitFor(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                         _ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail(description, file: file, line: line)
        throw NSError(domain: "ServiceControlFixtureTimeout", code: 1)
    }

    func testNeedsAccountEnablesProvisioningWithoutCallingChat() async throws {
        let (window, chat, starter, controller) = context()
        defer { starter.cancelPending(); controller.clearSession(); window.close() }
        XCTAssertEqual(window.startButton.title, "Start service")
        window.startButton.performClick(nil)
        try await waitFor("Readiness did not start") { starter.pendingCount == 1 }
        XCTAssertEqual(window.startButton.title, "Cancel wait")
        XCTAssertTrue(window.startButton.isEnabled)
        XCTAssertFalse(window.connectButton.isEnabled)
        XCTAssertFalse(window.loginButton.isEnabled)
        XCTAssertFalse(window.sendButton.isEnabled)
        let before = await chat.calls
        XCTAssertTrue(before.isEmpty)
        starter.finish(.success(.needsAccount))
        try await waitFor("Provisioning controls did not return") {
            window.loginButton.isEnabled && window.startButton.title == "Restart service"
        }
        XCTAssertTrue(window.connectButton.isEnabled)
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertFalse(window.sendButton.isEnabled)
        XCTAssertFalse(window.newButton.isEnabled)
        XCTAssertTrue(window.statusLabel.stringValue.contains("Account"))
        let after = await chat.calls
        XCTAssertTrue(after.isEmpty, "A reachable logged-out service must not trigger chat/account calls")
        XCTAssertEqual(starter.startCount, 1)
        XCTAssertEqual(starter.restartCount, 0)
        XCTAssertTrue(starter.requestedTimeouts.allSatisfy { $0 > 0 && $0 <= 600 })
    }

    func testSignedInReadinessConnectsAndChecksPolicyBeforeInbox() async throws {
        let (window, chat, starter, controller) = context()
        defer { starter.cancelPending(); controller.clearSession(); window.close() }
        window.startButton.performClick(nil)
        try await waitFor("Readiness did not start") { starter.pendingCount == 1 }
        let before = await chat.calls
        XCTAssertTrue(before.isEmpty)
        starter.finish(.success(.signedIn))
        try await waitFor("Ready service did not connect") {
            window.accountLabel.stringValue == "@alice" && window.conversations.count == 1 && window.connectButton.isEnabled
        }
        let calls = await chat.calls
        guard let account = calls.firstIndex(of: "account"),
              let policy = calls.firstIndex(of: "policy"),
              let inbox = calls.firstIndex(of: "inbox") else { XCTFail("Missing account/policy/inbox verification"); return }
        XCTAssertLessThan(account, policy)
        XCTAssertLessThan(policy, inbox)
        XCTAssertEqual(calls.filter { $0 == "policy" }.count, 1)
        XCTAssertEqual(window.startButton.title, "Restart service")
        XCTAssertTrue(window.loginButton.isEnabled)
        XCTAssertTrue(window.newButton.isEnabled)
        XCTAssertFalse(calls.contains("send"))
    }

    func testReadyServiceCannotBypassFailedPolicyVerification() async throws {
        let (window, chat, starter, controller) = context()
        defer { starter.cancelPending(); controller.clearSession(); window.close() }
        await chat.failPolicy()
        window.startButton.performClick(nil)
        try await waitFor("Readiness did not start") { starter.pendingCount == 1 }
        starter.finish(.success(.signedIn))
        try await waitFor("Policy failure did not finish connecting") {
            let calls = await chat.calls
            return calls.contains("policy") && window.connectButton.isEnabled
        }
        let calls = await chat.calls
        XCTAssertFalse(calls.contains("inbox"))
        XCTAssertTrue(window.conversations.isEmpty)
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertFalse(window.sendButton.isEnabled)
        XCTAssertTrue(window.loginButton.isEnabled)
    }

    func testOwnedRestartRestoresSameAccountConversationDraft() async throws {
        let (window, chat, starter, controller) = context(running: true)
        defer { starter.cancelPending(); controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.conversation, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Synthetic draft to restore after restart")
        await chat.clearCalls()
        XCTAssertEqual(window.startButton.title, "Restart service")
        window.startButton.performClick(nil)
        try await waitFor("Restart did not begin") { starter.pendingCount == 1 }
        XCTAssertEqual(starter.restartCount, 1)
        XCTAssertEqual(starter.startCount, 0)
        XCTAssertEqual(window.startButton.title, "Cancel wait")
        XCTAssertFalse(window.sendButton.isEnabled)
        starter.finish(.success(.signedIn))
        try await waitFor("Same-account draft was not restored") {
            window.accountLabel.stringValue == "@alice" &&
                window.composer.string == "Synthetic draft to restore after restart" && window.connectButton.isEnabled
        }
        XCTAssertEqual(window.conversations.count, 1)
        XCTAssertEqual(window.titleLabel.stringValue, chat.conversation.displayName)
        XCTAssertEqual(window.startButton.title, "Restart service")
        let calls = await chat.calls
        XCTAssertTrue(calls.contains("policy"))
        XCTAssertFalse(calls.contains("send"))
    }

    func testStartupTimeoutOffersOwnedRestartWithoutPromptingForLogin() async throws {
        let (window, chat, starter, controller) = context()
        defer { starter.cancelPending(); controller.clearSession(); window.close() }
        window.startButton.performClick(nil)
        try await waitFor("Readiness did not start") { starter.pendingCount == 1 }
        starter.finish(.failure(ServiceStartupError.timedOut))
        try await waitFor("Timed-out startup did not restore controls") {
            window.startButton.title == "Restart service" && window.connectButton.isEnabled
        }
        XCTAssertTrue(window.startButton.isEnabled)
        XCTAssertTrue(window.loginButton.isEnabled)
        XCTAssertTrue(window.statusLabel.stringValue.contains("ready"))
        XCTAssertFalse(window.statusLabel.stringValue.contains("Account..."))
        let calls = await chat.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testExitedStartupOffersStartAgainWithoutChatCalls() async throws {
        let (window, chat, starter, controller) = context()
        defer { starter.cancelPending(); controller.clearSession(); window.close() }
        window.startButton.performClick(nil)
        try await waitFor("Readiness did not start") { starter.pendingCount == 1 }
        starter.finish(.failure(ServiceStartupError.exited), running: false)
        try await waitFor("Exited startup did not restore Start service") {
            window.startButton.title == "Start service" && window.connectButton.isEnabled
        }
        XCTAssertTrue(window.startButton.isEnabled)
        XCTAssertTrue(window.loginButton.isEnabled)
        let calls = await chat.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testCancelWaitRejectsLateSignedInReply() async throws {
        let (window, chat, starter, controller) = context()
        defer { starter.cancelPending(); controller.clearSession(); window.close() }
        window.startButton.performClick(nil)
        try await waitFor("Readiness did not start") { starter.pendingCount == 1 }
        XCTAssertEqual(window.startButton.title, "Cancel wait")
        window.startButton.performClick(nil)
        try await waitFor("Cancel did not restore controls") {
            window.startButton.title == "Restart service" && window.connectButton.isEnabled && window.loginButton.isEnabled
        }
        XCTAssertTrue(starter.isRunning, "Cancelling readiness should leave the owned service available")
        starter.finish(.success(.signedIn))
        try await waitFor("Late synthetic reply was not delivered") { starter.completedCount == 1 }
        // The ignored-cancellation fixture has returned; allow the awaiting UI
        // task to finish its completion branch before checking no stale connect.
        for _ in 0..<10 { await Task.yield() }
        let calls = await chat.calls
        XCTAssertTrue(calls.isEmpty, "A late ready reply must not connect after Cancel wait")
        XCTAssertTrue(window.conversations.isEmpty)
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertEqual(window.startButton.title, "Restart service")
        XCTAssertTrue(window.connectButton.isEnabled)
    }
}
