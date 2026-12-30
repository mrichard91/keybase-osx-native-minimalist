import AppKit
import XCTest
import MinimalCore
@testable import MinimalKeybase

@MainActor
private final class VisibleChatWindow: ChatWindow {
    var tailVisible: Bool? = true
    var readingFocus = true
    var renderedScrollRequests: [Bool] = []
    override var hasReadingFocus: Bool { readingFocus }
    override var isTranscriptAtEnd: Bool { tailVisible ?? super.isTranscriptAtEnd }
    override func showMessages(_ messages: [Message], scrollToEnd: Bool) {
        renderedScrollRequests.append(scrollToEnd)
        super.showMessages(messages, scrollToEnd: scrollToEnd)
    }
}

private actor MemoryChat: ChatService {
    let first = Conversation(id: String(repeating: "a", count: 64), name: "alice,bob", topic: "", isTeam: false, unread: true, membership: .active)
    let second = Conversation(id: String(repeating: "b", count: 64), name: "alice,charlie", topic: "", isTeam: false, unread: true, membership: .active)
    var username = "alice"
    var inbox: [Conversation]
    var page = MessagePage(messages: [Message(id: "1", sender: "bob", body: "Verified message", timestamp: nil, isNotice: false)], next: nil, hasMore: false)
    var marks: [String] = []
    var receiptFails = false
    var prepareFails = false
    var accountFails = false
    var readFailsAfterSend = false
    var changeAccountOnSend: String?
    var expectedAccounts: [String] = []
    var suspendAccount = false
    var accountStarted: (@Sendable () -> Void)?
    var pendingAccount: CheckedContinuation<String, Error>?
    var sent: [(conversationID: String, body: String)] = []
    var inboxAfterSend: [Conversation]?
    var inboxFailsAfterSend = false
    var sendAttempts = 0
    var pendingSendFailure = false
    var pendingReadFailure = false
    func failReadForReview(_ fails: Bool) { pendingReadFailure = fails }
    func failSendForReview(_ fails: Bool = true) { pendingSendFailure = fails }
    var inboxReads = 0
    var suspendNextInbox = false
    var inboxStarted: (@Sendable () -> Void)?
    var pendingInbox: CheckedContinuation<[Conversation], Error>?
    var capturedInbox: [Conversation] = []
    var suspendNext = false
    var readStarted: (@Sendable () -> Void)?
    var pendingRead: CheckedContinuation<MessagePage, Error>?
    var capturedRead: MessagePage?
    var readCursors: [String?] = []

    init() { inbox = [first, second] }
    func account() async throws -> String {
        if suspendAccount {
            suspendAccount = false
            return try await withCheckedThrowingContinuation { continuation in
                pendingAccount = continuation
                accountStarted?()
            }
        }
        if accountFails { throw KeybaseClientError.service("No account is signed in.") }
        return username
    }
    func prepareSecurity() throws { if prepareFails { throw KeybaseClientError.offline } }
    func conversations() async throws -> [Conversation] {
        inboxReads += 1
        if suspendNextInbox {
            suspendNextInbox = false
            capturedInbox = inbox
            return try await withCheckedThrowingContinuation { continuation in
                pendingInbox = continuation
                inboxStarted?()
            }
        }
        if !sent.isEmpty && inboxFailsAfterSend { throw KeybaseClientError.offline }
        return inbox
    }
    func read(conversationID: String, next: String?) async throws -> MessagePage {
        if pendingReadFailure { throw KeybaseClientError.offline }
        readCursors.append(next)
        if readFailsAfterSend && !sent.isEmpty { throw KeybaseClientError.identityFailure }
        if suspendNext {
            suspendNext = false
            capturedRead = page
            return try await withCheckedThrowingContinuation { continuation in
                pendingRead = continuation
                readStarted?()
            }
        }
        return page
    }
    func markRead(conversationID: String, messageID: String, expectedAccount: String) throws {
        expectedAccounts.append(expectedAccount)
        guard expectedAccount == username else { throw KeybaseClientError.service("Expected account does not match") }
        if receiptFails { throw KeybaseClientError.offline }
        marks.append(conversationID + ":" + messageID)
    }
    func send(conversationID: String, body: String, expectedAccount: String) throws {
        sendAttempts += 1
        if pendingSendFailure { throw ProcessRunnerError.timedOut }
        if let changeAccountOnSend { username = changeAccountOnSend }
        expectedAccounts.append(expectedAccount)
        guard expectedAccount == username else { throw KeybaseClientError.service("Expected account does not match") }
        sent.append((conversationID, body))
        if let inboxAfterSend { inbox = inboxAfterSend }
    }
    func openDirect(usernames: String, expectedAccount: String) -> Conversation { first }
    func openTeam(name: String, channel: String, expectedAccount: String) -> Conversation { first }
    func changeAccount(_ name: String) { username = name }
    func setInbox(_ value: [Conversation]) { inbox = value }
    func configureSendRefresh(inbox: [Conversation]? = nil, fails: Bool = false) {
        inboxAfterSend = inbox
        inboxFailsAfterSend = fails
    }
    func pauseInbox(_ notify: @escaping @Sendable () -> Void) { suspendNextInbox = true; inboxStarted = notify }
    func finishInbox(failing: Bool = false) {
        if failing { pendingInbox?.resume(throwing: KeybaseClientError.offline) }
        else { pendingInbox?.resume(returning: capturedInbox) }
        pendingInbox = nil
        capturedInbox = []
    }
    func setPage(_ value: MessagePage) { page = value }
    func failReceipts() { receiptFails = true }
    func setPrepareFailure(_ fails: Bool) { prepareFails = fails }
    func setAccountFailure(_ fails: Bool) { accountFails = fails }
    func failReadsAfterSending() { readFailsAfterSend = true }
    func switchAccountOnSend(to value: String) { changeAccountOnSend = value }
    func hasPendingRead() -> Bool { pendingRead != nil }
    func pauseAccount(_ notify: @escaping @Sendable () -> Void) { suspendAccount = true; accountStarted = notify }
    func failPendingAccount() { pendingAccount?.resume(throwing: KeybaseClientError.offline); pendingAccount = nil }
    func pauseRead(_ notify: @escaping @Sendable () -> Void) { suspendNext = true; readStarted = notify }
    func finishRead() {
        pendingRead?.resume(returning: capturedRead ?? page)
        pendingRead = nil
        capturedRead = nil
    }
}

@MainActor
final class AppControllerTests: XCTestCase {
    private func context(backend: BackendPresentation = .bundled) -> (VisibleChatWindow, MemoryChat, AppController) {
        _ = NSApplication.shared
        let window = VisibleChatWindow()
        let chat = MemoryChat()
        let controller = AppController(window: window, client: chat, backend: backend)
        return (window, chat, controller)
    }

    func testCancelledReadCannotClearNewAccountSession() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        let started = expectation(description: "Old read is awaiting its reply")
        await chat.pauseRead { started.fulfill() }
        let stale = Task { await controller.loadPage(scrollToEnd: true) }
        await fulfillment(of: [started], timeout: 2)
        controller.clearSession()
        await chat.changeAccount("bob")
        await controller.connect()
        await chat.finishRead()
        _ = await stale.value
        XCTAssertEqual(window.accountLabel.stringValue, "@bob")
        XCTAssertEqual(window.conversations.count, 2)
        XCTAssertFalse(window.composer.isEditable)
    }

    func testUnprovisionedBundledAccountLeavesSetupAvailableAndChatDisabled() async {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await chat.setAccountFailure(true)
        await controller.connect()
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertFalse(window.sendButton.isEnabled)
        XCTAssertTrue(window.startButton.isEnabled)
        XCTAssertTrue(window.loginButton.isEnabled)
        XCTAssertTrue(window.connectButton.isEnabled)
        XCTAssertTrue(window.transcript.string.contains("new device"))
        XCTAssertTrue(window.statusLabel.stringValue.contains("Account..."))
        XCTAssertEqual(window.accountLabel.stringValue, "KEYBASE / MINIMAL")
    }

    func testInstalledCompatibilityAccountIsVisiblyDistinguished() async {
        let (window, chat, controller) = context(backend: .compatibility)
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        XCTAssertEqual(window.accountLabel.stringValue, "@alice / COMPATIBILITY")
        XCTAssertTrue(window.statusLabel.stringValue.contains("read-only compatibility"))
        XCTAssertFalse(window.newButton.isEnabled)
        XCTAssertTrue(window.transcript.string.contains("broader feature set"))
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        XCTAssertTrue(window.transcript.string.contains("Verified message"))
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertFalse(window.sendButton.isEnabled)
        let marks = await chat.marks
        XCTAssertTrue(marks.isEmpty)
    }

    func testExternalLogoutClearsTranscriptDraftsAndAccountEvenWhileInactive() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Synthetic private draft")
        XCTAssertFalse(window.isVisible)
        await chat.setAccountFailure(true)
        await controller.pollOnce(refreshInbox: true)
        XCTAssertFalse(window.transcript.string.contains("Verified message"))
        XCTAssertEqual(window.composer.string, "")
        XCTAssertTrue(window.conversations.isEmpty)
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertFalse(window.sendButton.isEnabled)
        XCTAssertEqual(window.accountLabel.stringValue, "KEYBASE / MINIMAL")
        XCTAssertTrue(window.statusLabel.stringValue.contains("could not be verified"))
        await chat.setAccountFailure(false)
        await controller.connect()
        controller.select(chat.first, load: false)
        XCTAssertEqual(window.composer.string, "", "Logged-out drafts must not reappear on reconnect")
    }

    func testInboxAccountProbeFailureClearsSensitiveState() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Synthetic private draft")
        await chat.setAccountFailure(true)
        do { try await controller.refreshInbox(); XCTFail("Expected account failure") } catch {}
        XCTAssertFalse(window.transcript.string.contains("Verified message"))
        XCTAssertEqual(window.composer.string, "")
        XCTAssertFalse(window.composer.isEditable)
    }

    func testOlderFailedAccountProbeCannotClearNewerVerifiedSession() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        let started = expectation(description: "Old account probe suspended")
        await chat.pauseAccount { started.fulfill() }
        let old = Task { await controller.pollOnce(refreshInbox: false) }
        await fulfillment(of: [started], timeout: 2)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("New verified draft")
        await chat.failPendingAccount()
        await old.value
        XCTAssertEqual(window.accountLabel.stringValue, "@alice")
        XCTAssertTrue(window.transcript.string.contains("Verified message"))
        XCTAssertEqual(window.composer.string, "New verified draft")
        XCTAssertTrue(window.composer.isEditable)
    }

    func testSendPassesOriginalAccountToAtomicBackendGuard() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        await chat.switchAccountOnSend(to: "bob")
        window.composer.replaceDraft("Draft prepared as Alice")
        controller.sendClicked()
        for _ in 0..<200 {
            if window.statusLabel.stringValue.hasPrefix("Send was not confirmed") && window.connectButton.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let sent = await chat.sent
        let expectedAccounts = await chat.expectedAccounts
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(expectedAccounts.last, "alice")
        XCTAssertEqual(window.composer.string, "Draft prepared as Alice")
    }

    func testSendDuringRefreshDoesNotLeaveCancelledTaskBlockingFuturePolls() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        let started = expectation(description: "Refresh is awaiting old thread")
        await chat.pauseRead { started.fulfill() }
        window.refreshButton.performClick(nil)
        await fulfillment(of: [started], timeout: 2)
        window.composer.replaceDraft("Synthetic outgoing fixture")
        controller.sendClicked()
        try await waitForSendCompletion(window)
        await chat.finishRead()
        await Task.yield()
        await chat.setPage(MessagePage(messages: [Message(id: "2", sender: "bob", body: "New message after send", timestamp: nil, isNotice: false)], next: nil, hasMore: false))
        await controller.refreshCurrentPageIfIdle()
        XCTAssertTrue(window.transcript.string.contains("New message after send"))
    }

    func testPostSendIdentityFailureKeepsBothConfirmationAndFailureVisible() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        await chat.failReadsAfterSending()
        window.composer.replaceDraft("Confirmed outgoing fixture")
        controller.sendClicked()
        try await waitForSendCompletion(window)
        XCTAssertTrue(window.transcript.string.contains("Messages are unavailable"))
        XCTAssertTrue(window.statusLabel.stringValue.contains("Conversation refresh failed"))
        XCTAssertTrue(window.statusLabel.stringValue.contains("identity verification failure"))
        XCTAssertFalse(window.sendButton.isEnabled)
        XCTAssertEqual(window.composer.string, "")
        let sent = await chat.sent
        XCTAssertEqual(sent.count, 1)
    }

    func testUnavailableConversationClosesEditorAndKeepsItsDraft() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        let first = chat.first
        let second = chat.second
        controller.select(first, load: false)
        window.composer.insertText("unsent private draft", replacementRange: NSRange(location: 0, length: 0))
        await chat.setInbox([second])
        try await controller.refreshInbox()
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertFalse(window.sendButton.isEnabled)
        XCTAssertEqual(window.sidebar.selectedRow, -1)
        XCTAssertEqual(window.composer.string, "")
        await chat.setInbox([first, second])
        try await controller.refreshInbox()
        controller.select(first, load: false)
        XCTAssertEqual(window.composer.string, "unsent private draft")
        XCTAssertFalse(window.composer.undoManager?.canUndo == true)
    }

    func testReconnectKeepsDraftAcrossFailureOnlyForSameAccount() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        window.composer.insertText("keep this draft", replacementRange: NSRange(location: 0, length: 0))
        await chat.setPrepareFailure(true)
        await controller.connect()
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertEqual(window.composer.string, "")
        await chat.setPrepareFailure(false)
        await controller.connect()
        XCTAssertEqual(window.accountLabel.stringValue, "@alice")
        XCTAssertEqual(window.composer.string, "keep this draft")
        XCTAssertEqual(window.sidebar.selectedRow, 0)
        XCTAssertFalse(window.composer.undoManager?.canUndo == true)
        await chat.changeAccount("bob")
        await controller.connect()
        controller.select(chat.first, load: false)
        XCTAssertEqual(window.accountLabel.stringValue, "@bob")
        XCTAssertEqual(window.composer.string, "")
    }

    func testSidebarRefreshKeepsIdentityWithoutSelectingIntermediateRow() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        let first = withRecency(chat.first, 20)
        let second = withRecency(chat.second, 10)
        var selections: [String] = []
        window.onSelection = { selections.append($0.id) }
        window.replaceConversations([first, second], selectedID: first.id)
        window.replaceConversations([withRecency(second, 30), first], selectedID: first.id)
        XCTAssertEqual(window.sidebar.selectedRow, 1)
        XCTAssertTrue(selections.isEmpty)
    }

    func testConfirmedSendRefreshesRecencyAndPreservesSelectionAndOtherDraft() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        let first = withRecency(chat.first, 10)
        let second = withRecency(chat.second, 20)
        await chat.setInbox([first, second])
        await chat.configureSendRefresh(inbox: [second, withRecency(first, 30)])
        await controller.connect()
        XCTAssertEqual(window.conversations.map(\.id), [second.id, first.id])
        controller.select(second, load: false)
        window.composer.replaceDraft("Other conversation's unsent draft")
        controller.select(first, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Inert outgoing fixture")
        controller.sendClicked()
        try await waitForSendCompletion(window)
        XCTAssertEqual(window.conversations.map(\.id), [first.id, second.id])
        XCTAssertEqual(window.sidebar.selectedRow, 0)
        XCTAssertEqual(window.titleLabel.stringValue, first.displayName)
        XCTAssertEqual(window.composer.string, "")
        XCTAssertEqual(window.statusLabel.stringValue, "Sent to " + first.displayName + ".")
        let sends = await chat.sent
        let inboxReads = await chat.inboxReads
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(sends.first?.conversationID, first.id)
        XCTAssertEqual(inboxReads, 2)
        controller.select(second, load: false)
        XCTAssertEqual(window.composer.string, "Other conversation's unsent draft")
    }

    func testInboxRefreshFailureKeepsSendConfirmedAndClearsSentDraft() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        await chat.configureSendRefresh(fails: true)
        window.composer.replaceDraft("Confirmed inert fixture")
        controller.sendClicked()
        try await waitForSendCompletion(window)
        XCTAssertTrue(window.statusLabel.stringValue.hasPrefix("Sent to " + chat.first.displayName + "."))
        XCTAssertTrue(window.statusLabel.stringValue.contains("Inbox refresh failed"))
        XCTAssertFalse(window.statusLabel.stringValue.contains("Send was not confirmed"))
        XCTAssertFalse(window.statusLabel.stringValue.contains("draft has been kept"))
        XCTAssertEqual(window.composer.string, "")
        XCTAssertEqual(window.conversations.count, 2)
        let sends = await chat.sent
        let inboxReads = await chat.inboxReads
        XCTAssertEqual(sends.count, 1)
        XCTAssertEqual(inboxReads, 2)
        controller.select(chat.second, load: false)
        controller.select(chat.first, load: false)
        XCTAssertEqual(window.composer.string, "")
    }

    func testOlderInboxCannotOverwriteConfirmedSendOrderOrNewDraft() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        let first = withRecency(chat.first, 10)
        let second = withRecency(chat.second, 20)
        await chat.setInbox([first, second])
        await controller.connect()
        controller.select(first, load: false)
        await controller.loadPage(scrollToEnd: true)
        let started = expectation(description: "Older inbox captured before send")
        await chat.pauseInbox { started.fulfill() }
        let stale = Task { try await controller.refreshInbox() }
        await fulfillment(of: [started], timeout: 2)
        await chat.configureSendRefresh(inbox: [second, withRecency(first, 30)])
        window.composer.replaceDraft("Inert outgoing fixture")
        controller.sendClicked()
        try await waitForSendCompletion(window)
        window.composer.replaceDraft("New unsent draft after confirmation")
        let confirmation = window.statusLabel.stringValue
        await chat.finishInbox()
        try await stale.value
        XCTAssertEqual(window.conversations.map(\.id), [first.id, second.id])
        XCTAssertEqual(window.conversations.first?.lastMessageAt, Date(timeIntervalSince1970: 30))
        XCTAssertEqual(window.sidebar.selectedRow, 0)
        XCTAssertEqual(window.titleLabel.stringValue, first.displayName)
        XCTAssertEqual(window.composer.string, "New unsent draft after confirmation")
        XCTAssertEqual(window.statusLabel.stringValue, confirmation)
        let sends = await chat.sent
        XCTAssertEqual(sends.count, 1)
    }

    func testSupersededInboxErrorIsDiscardedAfterNewerSuccess() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        let started = expectation(description: "Older inbox suspended")
        await chat.pauseInbox { started.fulfill() }
        let stale = Task { try await controller.refreshInbox() }
        await fulfillment(of: [started], timeout: 2)
        try await controller.refreshInbox()
        await chat.finishInbox(failing: true)
        try await stale.value
        XCTAssertEqual(window.conversations.count, 2)
        XCTAssertEqual(window.accountLabel.stringValue, "@alice")
    }

    func testOverlappingBackgroundReadCannotRepaintThreadAfterConfirmedSend() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        window.tailVisible = nil // Use AppKit's actual scroll geometry here.
        window.contentView?.layoutSubtreeIfNeeded()
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        let inboxStarted = expectation(description: "Confirmed send is refreshing inbox")
        await chat.pauseInbox { inboxStarted.fulfill() }
        window.composer.replaceDraft("Inert outgoing fixture")
        controller.sendClicked()
        await fulfillment(of: [inboxStarted], timeout: 2)

        // Polling can begin while the send's inbox request is in flight. Both
        // page requests then belong to the same conversation generation.
        let readStarted = expectation(description: "Background read captured old thread")
        await chat.pauseRead { readStarted.fulfill() }
        let stale = Task { await controller.loadPage(scrollToEnd: false) }
        await fulfillment(of: [readStarted], timeout: 2)
        let longThread = (1...100).map { id in
            Message(id: String(id), sender: "alice", body: "Newest confirmed fixture \(id): " + String(repeating: "Long synthetic plain text wraps across the window. ", count: 5), timestamp: nil, isNotice: false)
        }
        await chat.setPage(MessagePage(messages: longThread, next: nil, hasMore: false))
        await chat.finishInbox()
        try await waitForSendCompletion(window)
        try await settleTranscript(window)
        XCTAssertTrue(window.transcript.string.contains("Newest confirmed fixture"))
        XCTAssertTrue(window.isTranscriptAtEnd)
        let endOrigin = window.transcriptScroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(endOrigin, window.transcriptScroll.contentView.bounds.height)
        let renderCount = window.renderedScrollRequests.count
        window.composer.replaceDraft("Next unsent draft")
        await chat.finishRead()
        _ = await stale.value
        try await settleTranscript(window)
        XCTAssertTrue(window.transcript.string.contains("Newest confirmed fixture"))
        XCTAssertEqual(window.renderedScrollRequests.count, renderCount)
        XCTAssertEqual(window.composer.string, "Next unsent draft")
        XCTAssertTrue(window.statusLabel.stringValue.hasPrefix("Sent to "))
        XCTAssertTrue(window.isTranscriptAtEnd)
        XCTAssertEqual(window.transcriptScroll.contentView.bounds.origin.y, endOrigin, accuracy: 1)
    }

    func testNewerBackgroundReadKeepsPendingExplicitTailRequestOnlyOnce() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        window.tailVisible = false
        let started = expectation(description: "Explicit tail read suspended")
        await chat.pauseRead { started.fulfill() }
        let explicit = Task { await controller.loadPage(scrollToEnd: true) }
        await fulfillment(of: [started], timeout: 2)
        await chat.setPage(MessagePage(messages: [Message(id: "2", sender: "bob", body: "Newer overlapping fixture", timestamp: nil, isNotice: false)], next: nil, hasMore: false))
        await controller.loadPage(scrollToEnd: false)
        XCTAssertEqual(window.renderedScrollRequests, [true])
        await chat.finishRead()
        _ = await explicit.value
        XCTAssertTrue(window.transcript.string.contains("Newer overlapping fixture"))
        XCTAssertEqual(window.renderedScrollRequests, [true])

        await chat.setPage(MessagePage(messages: [Message(id: "3", sender: "bob", body: "Later ordinary fixture", timestamp: nil, isNotice: false)], next: nil, hasMore: false))
        await controller.loadPage(scrollToEnd: false)
        XCTAssertEqual(window.renderedScrollRequests, [true, false])
    }

    func testSendInboxCompletionRespectsEarlierPageChosenWhileWaiting() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await chat.setPage(MessagePage(messages: [Message(id: "100", sender: "bob", body: "Latest fixture", timestamp: nil, isNotice: false)], next: "earlier-token", hasMore: true))
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        let started = expectation(description: "Send is awaiting inbox refresh")
        await chat.pauseInbox { started.fulfill() }
        window.composer.replaceDraft("Inert outgoing fixture")
        controller.sendClicked()
        await fulfillment(of: [started], timeout: 2)

        await chat.setPage(MessagePage(messages: [Message(id: "50", sender: "bob", body: "Earlier page chosen by user", timestamp: nil, isNotice: false)], next: nil, hasMore: false))
        window.tailVisible = false
        XCTAssertTrue(window.olderButton.isEnabled)
        window.olderButton.performClick(nil)
        for _ in 0..<200 {
            if window.statusLabel.stringValue.hasPrefix("Viewing earlier messages") { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(window.transcript.string.contains("Earlier page chosen by user"))
        XCTAssertEqual(window.renderedScrollRequests, [true, false])
        await chat.finishInbox()
        try await waitForSendCompletion(window)
        XCTAssertTrue(window.transcript.string.contains("Earlier page chosen by user"))
        XCTAssertEqual(window.renderedScrollRequests, [true, false])
        let cursors = await chat.readCursors
        XCTAssertEqual(cursors, [nil, "earlier-token"])
    }

    private func withRecency(_ conversation: Conversation, _ seconds: TimeInterval) -> Conversation {
        Conversation(id: conversation.id, name: conversation.name, topic: conversation.topic,
                     isTeam: conversation.isTeam, unread: conversation.unread,
                     lastMessageAt: Date(timeIntervalSince1970: seconds), membership: conversation.membership)
    }

    private func settleTranscript(_ window: ChatWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded()
        if let container = window.transcript.textContainer {
            window.transcript.layoutManager?.ensureLayout(for: container)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    private func waitForSendCompletion(_ window: ChatWindow) async throws {
        for _ in 0..<200 {
            if window.statusLabel.stringValue.hasPrefix("Sent to ") && window.connectButton.isEnabled { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Fake-service send did not finish")
    }

    func testReadReceiptRequiresVisibleTailAndFailureKeepsVerifiedText() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        window.tailVisible = false
        await controller.loadPage(scrollToEnd: false)
        let initiallyMarked = await chat.marks
        XCTAssertTrue(initiallyMarked.isEmpty)
        window.tailVisible = true
        window.readingFocus = false
        await controller.loadPage(scrollToEnd: false)
        let backgroundMarks = await chat.marks
        XCTAssertTrue(backgroundMarks.isEmpty)
        window.readingFocus = true
        await controller.loadPage(scrollToEnd: false)
        let visibleMarks = await chat.marks
        XCTAssertEqual(visibleMarks.count, 1)
        await chat.setPage(MessagePage(messages: [Message(id: "2", sender: "bob", body: "Still verified", timestamp: nil, isNotice: false)], next: nil, hasMore: false))
        await chat.failReceipts()
        await controller.loadPage(scrollToEnd: false)
        XCTAssertTrue(window.transcript.string.contains("Still verified"))
        XCTAssertTrue(window.statusLabel.stringValue.contains("read receipt"))
        XCTAssertFalse(window.sendButton.isEnabled)
    }
}

extension AppControllerTests {
    func testReviewReconnectRestoresSidebarSelectionWithComposer() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        window.sidebar.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        window.composer.replaceDraft("Reconnection fixture")
        XCTAssertEqual(window.sidebar.selectedRow, 0)
        await controller.connect()
        for _ in 0..<100 {
            if window.sendButton.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(window.composer.string, "Reconnection fixture")
        XCTAssertEqual(window.titleLabel.stringValue, chat.first.displayName)
        XCTAssertTrue(window.sendButton.isEnabled)
        XCTAssertEqual(window.sidebar.selectedRow, 0)
    }

    func testReviewUnconfirmedSendKeepsWarningOnRefresh() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Unconfirmed fixture")
        await chat.failSendForReview()
        controller.sendClicked()
        for _ in 0..<100 {
            if window.connectButton.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(window.statusLabel.stringValue.hasPrefix("Send was not confirmed"))
        await controller.refreshCurrentPageIfIdle()
        XCTAssertTrue(window.statusLabel.stringValue.hasPrefix("Send was not confirmed"),
                      "A successful poll cannot resolve a timed-out send")
        XCTAssertEqual(window.composer.string, "Unconfirmed fixture")
    }

    func testAmbiguousSendRequiresExplicitDismissalAndSeparateRetry() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Synthetic pending send")
        await chat.failSendForReview()
        controller.sendClicked()
        for _ in 0..<200 where !window.connectButton.isEnabled {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(window.dismissButton.isHidden)
        controller.select(chat.second, load: false)
        await controller.loadPage(scrollToEnd: true)
        XCTAssertTrue(window.dismissButton.isHidden)
        window.composer.replaceDraft("Other draft")
        XCTAssertTrue(window.sendButton.isEnabled)
        controller.select(chat.first, load: false)
        await controller.connect()
        for _ in 0..<200 where !window.transcript.string.contains("Verified message") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(window.composer.string, "Synthetic pending send")
        XCTAssertFalse(window.dismissButton.isHidden)
        XCTAssertFalse(window.sendButton.isEnabled)
        await chat.failSendForReview(false)
        window.composer.onSend?()
        XCTAssertTrue(window.connectButton.isEnabled)
        window.dismissButton.performClick(nil)
        XCTAssertTrue(window.dismissButton.isHidden)
        XCTAssertTrue(window.sendButton.isEnabled)
        let attempts = await chat.sendAttempts
        XCTAssertEqual(attempts, 1)
        controller.sendClicked()
        try await waitForSendCompletion(window)
        let retries = await chat.sent
        XCTAssertEqual(retries.count, 1)
        XCTAssertEqual(retries.first?.conversationID, chat.first.id)
        XCTAssertEqual(window.composer.string, "")
    }

    func testAmbiguousSendWarningAndDraftCannotFollowAnAccountChange() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Alice's unconfirmed draft")
        await chat.failSendForReview()
        controller.sendClicked()
        for _ in 0..<200 where !window.connectButton.isEnabled {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(window.dismissButton.isHidden)
        await chat.changeAccount("bob")
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        XCTAssertEqual(window.accountLabel.stringValue, "@bob")
        XCTAssertTrue(window.dismissButton.isHidden)
        XCTAssertEqual(window.composer.string, "")
        XCTAssertEqual(window.hintLabel.stringValue, ChatWindow.composerHint)
        await chat.changeAccount("alice")
        await controller.connect()
        controller.select(chat.first, load: false)
        XCTAssertTrue(window.dismissButton.isHidden)
        XCTAssertEqual(window.composer.string, "")
        let attempts = await chat.sendAttempts
        XCTAssertEqual(attempts, 1)
    }

    func testFailedOlderSendProbeReportsNoSubmissionAndPreservesDraft() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Not yet submitted")
        let started = expectation(description: "Waiting to verify the sender")
        await chat.pauseAccount { started.fulfill() }
        controller.sendClicked()
        await fulfillment(of: [started], timeout: 2)
        await controller.pollOnce(refreshInbox: false)
        await chat.failPendingAccount()
        for _ in 0..<200 where !window.connectButton.isEnabled {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let attempts = await chat.sendAttempts
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(window.statusLabel.stringValue.hasPrefix("Message not submitted"))
        XCTAssertTrue(window.dismissButton.isHidden)
        XCTAssertEqual(window.accountLabel.stringValue, "@alice")
        XCTAssertEqual(window.composer.string, "Not yet submitted")
    }

    func testReviewSuccessfulEmptyPageReplacesPreviousError() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        await chat.failReadForReview(true)
        await controller.refreshCurrentPageIfIdle()
        XCTAssertTrue(window.transcript.string.contains("unavailable"))
        await chat.failReadForReview(false)
        await chat.setPage(MessagePage(messages: [], next: nil, hasMore: false))
        await controller.refreshCurrentPageIfIdle()
        window.composer.replaceDraft("New fixture")
        XCTAssertTrue(window.sendButton.isEnabled)
        XCTAssertTrue(window.statusLabel.stringValue.hasPrefix("Connected"))
        XCTAssertTrue(window.transcript.string.contains("No messages yet"))
    }

    func testMembershipChangesUpdateChatWithoutLosingTheDraftOrSendingReceipts() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        let id = chat.first.id
        let member = Conversation(id: id, name: "group", topic: "", isTeam: false, unread: true, membership: .active)
        let reset = Conversation(id: id, name: "group", topic: "", isTeam: false, unread: true,
                                 membership: .reset, resetUsers: ["bob"])
        await chat.setInbox([member, chat.second])
        await controller.connect()
        controller.select(member, load: false)
        await controller.loadPage(scrollToEnd: true)
        XCTAssertTrue(window.membershipLabel.isHidden)
        window.composer.replaceDraft("Keep this draft")
        await chat.setInbox([reset, chat.second])
        try await controller.refreshInbox()
        await chat.setPage(MessagePage(messages: [
            Message(id: "2", sender: "alice", body: "Fixture", timestamp: nil, isNotice: false)
        ], next: nil, hasMore: false))
        await controller.loadPage(scrollToEnd: true)
        XCTAssertFalse(window.membershipLabel.isHidden)
        XCTAssertTrue(window.membershipLabel.stringValue.contains("reset"))
        XCTAssertTrue(window.membershipLabel.stringValue.contains("bob"))
        XCTAssertFalse(window.composer.isEditable)
        XCTAssertFalse(window.sendButton.isEnabled)
        controller.sendClicked()
        XCTAssertTrue(window.connectButton.isEnabled)
        let marks = await chat.marks
        let attempts = await chat.sendAttempts
        XCTAssertEqual(marks, [id + ":1"])
        XCTAssertEqual(attempts, 0)
        await chat.setInbox([member, chat.second])
        try await controller.refreshInbox()
        XCTAssertTrue(window.membershipLabel.isHidden)
        XCTAssertNil(window.membershipLabel.toolTip)
        XCTAssertTrue(window.composer.isEditable)
        XCTAssertTrue(window.sendButton.isEnabled)
        XCTAssertEqual(window.composer.string, "Keep this draft")
        controller.clearSession()
        XCTAssertEqual(window.membershipLabel.stringValue, "")
        XCTAssertNil(window.membershipLabel.toolTip)
    }

    func testReviewReopeningAfterExternalUnreadMarksAgain() async throws {
        let (window, chat, controller) = context()
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        let initialMarks = await chat.marks.count
        XCTAssertEqual(initialMarks, 1)
        func makeConversation(_ unread: Bool) -> Conversation {
            Conversation(id: chat.first.id, name: chat.first.name, topic: "", isTeam: false, unread: unread, membership: .active)
        }
        await chat.setInbox([makeConversation(false), chat.second])
        try await controller.refreshInbox()
        controller.select(chat.second, load: false)
        await chat.setInbox([makeConversation(true), chat.second])
        try await controller.refreshInbox()
        XCTAssertTrue(window.conversations.contains { $0.id == chat.first.id && $0.unread })
        controller.select(chat.first, load: false)
        await controller.loadPage(scrollToEnd: true)
        let finalMarks = await chat.marks.count
        XCTAssertEqual(finalMarks, 2, "A read to unread transition should invalidate the cached receipt")
    }
}
