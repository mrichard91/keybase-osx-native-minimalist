import AppKit
import XCTest
import MinimalCore
@testable import MinimalKeybase

private actor EverydayService: ChatService {
    let conversation = Conversation(id: String(repeating: "a", count: 64), name: "fixture", topic: "general", isTeam: true, unread: false, membership: .active)
    var pauseNextAccount = false
    var pendingAccount: CheckedContinuation<String, Never>?
    var sendCount = 0
    var pauseNextSend = false
    var pendingSend: CheckedContinuation<Void, Never>?
    func account() async -> String {
        if pauseNextAccount {
            pauseNextAccount = false
            return await withCheckedContinuation { pendingAccount = $0 }
        }
        return "alice"
    }
    func prepareSecurity() {}
    func conversations() -> [Conversation] { [conversation] }
    func read(conversationID: String, next: String?) -> MessagePage {
        MessagePage(messages: [Message(id: "1", sender: "bob", body: "Synthetic incoming fixture", timestamp: nil, isNotice: false)], next: nil, hasMore: false)
    }
    func markRead(conversationID: String, messageID: String, expectedAccount: String) {}
    func send(conversationID: String, body: String, expectedAccount: String) async {
        sendCount += 1
        if pauseNextSend {
            pauseNextSend = false
            await withCheckedContinuation { pendingSend = $0 }
        }
    }
    func openDirect(usernames: String, expectedAccount: String) -> Conversation { conversation }
    func openTeam(name: String, channel: String, expectedAccount: String) -> Conversation { conversation }
    func pauseAccount() { pauseNextAccount = true }
    func hasPendingAccount() -> Bool { pendingAccount != nil }
    func finishAccount() { pendingAccount?.resume(returning: "alice"); pendingAccount = nil }
    func pauseSend() { pauseNextSend = true }
    func hasPendingSend() -> Bool { pendingSend != nil }
    func finishSend() { pendingSend?.resume(); pendingSend = nil }
}

@MainActor
final class EverydayReviewTests: XCTestCase {
    func testNewDraftWithSameTextSurvivesEarlierConfirmation() async throws {
        _ = NSApplication.shared
        let window = ChatWindow()
        let service = EverydayService()
        let controller = AppController(window: window, client: service)
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(service.conversation, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Same text")
        await service.pauseSend()
        controller.sendClicked()
        for _ in 0..<200 {
            if await service.hasPendingSend() { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let paused = await service.hasPendingSend()
        XCTAssertTrue(paused)
        window.composer.selectAll(nil)
        window.composer.insertText("Different new draft", replacementRange: window.composer.selectedRange())
        window.composer.selectAll(nil)
        window.composer.insertText("Same text", replacementRange: window.composer.selectedRange())
        await service.finishSend()
        for _ in 0..<200 {
            if window.connectButton.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(window.statusLabel.stringValue.hasPrefix("Sent to "))
        let sends = await service.sendCount
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(window.composer.string, "Same text", "A later edit must survive confirmation of an earlier draft")
    }

    func testSameAccountPollDoesNotCancelSend() async throws {
        _ = NSApplication.shared
        let window = ChatWindow()
        let service = EverydayService()
        let controller = AppController(window: window, client: service)
        defer { controller.clearSession(); window.close() }
        await controller.connect()
        controller.select(service.conversation, load: false)
        await controller.loadPage(scrollToEnd: true)
        window.composer.replaceDraft("Synthetic outgoing fixture")
        await service.pauseAccount()
        controller.sendClicked()
        for _ in 0..<200 {
            if await service.hasPendingAccount() { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let paused = await service.hasPendingAccount()
        XCTAssertTrue(paused)
        // A faster periodic probe checks the same unchanged account.
        await controller.pollOnce(refreshInbox: false)
        await service.finishAccount()
        for _ in 0..<200 {
            if window.connectButton.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let sends = await service.sendCount
        XCTAssertTrue(window.connectButton.isEnabled, "Send did not finish")
        XCTAssertEqual(sends, 1, "A successful poll for the same account should not abandon a send")
    }

    func testRollingLatestPageKeepsVisibleMessage() async throws {
        _ = NSApplication.shared
        let window = ChatWindow()
        defer { window.close() }
        func messages(_ range: ClosedRange<Int>) -> [Message] {
            range.map { value in Message(id: String(value), sender: "fixture", body: String(format: "Message %03d: ", value) + String(repeating: "Same-sized synthetic line. ", count: 10), timestamp: nil, isNotice: false) }
        }
        window.showMessages(messages(1...100), scrollToEnd: true)
        window.contentView?.layoutSubtreeIfNeeded()
        guard let manager = window.transcript.layoutManager, let container = window.transcript.textContainer else { XCTFail(); return }
        let anchor = (window.transcript.string as NSString).range(of: "Message 040:")
        let anchorGlyphs = manager.glyphRange(forCharacterRange: anchor, actualCharacterRange: nil)
        let anchorRect = manager.boundingRect(forGlyphRange: anchorGlyphs, in: container)
        let clip = window.transcriptScroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: anchorRect.minY + window.transcript.textContainerOrigin.y))
        window.transcriptScroll.reflectScrolledClipView(clip)
        func textAtViewport() -> String {
            let origin = NSPoint(x: window.transcript.textContainerOrigin.x + 1, y: clip.bounds.origin.y + 3)
            let index = window.transcript.characterIndexForInsertion(at: origin)
            let text = window.transcript.string as NSString
            return text.substring(with: NSRange(location: index, length: min(120, text.length - index)))
        }
        let before = textAtViewport()
        XCTAssertTrue(before.hasPrefix("Message 040:"), before)
        XCTAssertFalse(window.isTranscriptAtEnd)
        // The API requests the latest 100 messages, so the first message drops.
        window.showMessages(messages(2...101), scrollToEnd: false)
        let after = textAtViewport()
        XCTAssertEqual(before, after, "The same message should remain at the top of the viewport")
    }
}
