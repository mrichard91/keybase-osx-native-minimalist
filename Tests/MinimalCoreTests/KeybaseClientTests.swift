import XCTest
@testable import MinimalCore

private let testConversationID = String(repeating: "a", count: 64)

private func conversation(_ id: String = testConversationID, name: String = "alice,bob", topic: String = "",
                          members: String = "impteamnative", isPublic: Bool = false) -> [String: Any] {
    ["id": id, "channel": ["name": name, "topic_name": topic, "members_type": members,
                              "topic_type": "chat", "public": isPublic], "unread": true, "member_status": "active"]
}

private func listResult(_ entries: [[String: Any]]) -> [String: Any] {
    ["conversations": entries, "offline": false]
}

private func reply(_ result: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["result": result])
}

private func rawMessage(id: Int, kind: String = "text", body: String = "hello") -> [String: Any] {
    ["msg": ["id": id, "conversation_id": testConversationID,
              "channel": conversation()["channel"]!, "sender": ["username": "alice"],
              "sent_at": 1_700_000_000, "content": ["type": kind, "text": ["body": body]]]]
}

private actor FakeCommands {
    var responses: [Data]
    var inputs: [Data] = []
    var arguments: [[String]] = []

    init(_ results: [Any]) throws { responses = try results.map(reply) }

    func run(_ executable: URL, _ args: [String], _ input: Data?, _ timeout: TimeInterval, _ limit: Int) throws -> ProcessOutput {
        guard !responses.isEmpty else { throw KeybaseClientError.invalidReply }
        arguments.append(args)
        inputs.append(input ?? Data())
        return ProcessOutput(stdout: responses.removeFirst(), stderr: Data(), status: 0)
    }

    func requests() throws -> [[String: Any]] {
        try inputs.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] }
    }

    func methods() throws -> [String] { try requests().compactMap { $0["method"] as? String } }
    func recordedArguments() -> [[String]] { arguments }
}

/// Models the boundary that the bundled backend must enforce, including an
/// account switch between the settings response and the mutation request.
private actor GuardedCommands {
    var account = "alice"
    let supportsGuard: Bool
    var effects = 0
    var methods: [String] = []
    var expectedAccounts: [String] = []

    init(supportsGuard: Bool = true) { self.supportsGuard = supportsGuard }

    func run(_ input: Data?) throws -> ProcessOutput {
        guard let input else { return ProcessOutput(stdout: Data((account + "\n").utf8), stderr: Data(), status: 0) }
        let request = try JSONSerialization.jsonObject(with: input) as! [String: Any]
        let method = request["method"] as! String
        methods.append(method)
        let options = (request["params"] as? [String: Any])?["options"] as? [String: Any] ?? [:]
        let data: Data
        switch method {
        case "list": data = try reply(listResult([conversation()]))
        case "getunfurlsettings":
            account = "bob"
            data = try reply(["mode": "never"])
        case "send_guarded":
            let expected = options["expected_account"] as? String ?? ""
            expectedAccounts.append(expected)
            if !supportsGuard || expected != account {
                data = try JSONSerialization.data(withJSONObject: ["error": ["message": supportsGuard ? "Expected account does not match" : "Unknown method"]])
            } else { effects += 1; data = try reply(["id": 1]) }
        case "send": effects += 1; data = try reply(["id": 1])
        default: throw KeybaseClientError.invalidReply
        }
        return ProcessOutput(stdout: data, stderr: Data(), status: 0)
    }
}

final class KeybaseClientTests: XCTestCase {
    private func client(_ commands: FakeCommands, bundledBackend: Bool = true) -> KeybaseClient {
        KeybaseClient(executable: URL(fileURLWithPath: "/test/keybase"), bundledBackend: bundledBackend, runner: { url, args, input, timeout, limit in
            try await commands.run(url, args, input, timeout, limit)
        })
    }

    func testInboxFiltersPublicUnknownAndNonChatConversations() throws {
        var development = conversation(String(repeating: "b", count: 64))
        var channel = development["channel"] as! [String: Any]
        channel["topic_type"] = "dev"
        development["channel"] = channel
        let result = listResult([conversation(), conversation(String(repeating: "c", count: 64), isPublic: true),
                                 development, conversation(String(repeating: "d", count: 64), members: "unknown")])
        let values = try ChatDecoder.conversations(from: result)
        XCTAssertEqual(values.map(\.id), [testConversationID])
        XCTAssertEqual(values.first?.displayName, "alice,bob")
        XCTAssertTrue(values.first?.unread == true)
    }

    func testEmptyInboxIsNullInOfficialGoJSON() throws {
        XCTAssertEqual(try ChatDecoder.conversations(from: ["conversations": NSNull()]), [])
    }

    func testInboxRecencyUsesMillisecondsWithSecondsFallbackAndStableTies() throws {
        var older = conversation(String(repeating: "a", count: 64))
        older["active_at"] = 1_700_000_000
        var newest = conversation(String(repeating: "b", count: 64))
        newest["active_at"] = 1_700_000_000
        newest["active_at_ms"] = 1_700_000_000_900 as Int64
        newest["unread"] = false
        var sameTime = conversation(String(repeating: "c", count: 64), members: "team")
        sameTime["active_at_ms"] = 1_700_000_000_900 as Int64
        let undated = conversation(String(repeating: "d", count: 64))
        let entries = [older, undated, sameTime, newest]
        for input in [entries, Array(entries.reversed())] {
            let data = try reply(listResult(input))
            let items = try ChatDecoder.conversations(from: ChatDecoder.result(from: data))
                .sorted(by: Conversation.mostRecentFirst)
            XCTAssertEqual(items.map(\.id), [newest, sameTime, older, undated].map { $0["id"] as! String })
            XCTAssertEqual(items[0].lastMessageAt!.timeIntervalSince1970, 1_700_000_000.9, accuracy: 0.0001)
            XCTAssertEqual(items[2].lastMessageAt, Date(timeIntervalSince1970: 1_700_000_000))
            XCTAssertNil(items[3].lastMessageAt)
        }
    }

    func testInboxRejectsMalformedActivityTimestamps() throws {
        for field in ["active_at", "active_at_ms"] {
            let upperBound = field == "active_at_ms" ? 253_402_300_800_000 as Int64 : 253_402_300_800
            for value in [true, false, "1700000000", -1, 1.5, NSNull(), [], [:], upperBound] as [Any] {
                var entry = conversation()
                entry[field] = value
                let data = try reply(listResult([entry]))
                XCTAssertThrowsError(try ChatDecoder.conversations(from: ChatDecoder.result(from: data))) {
                    XCTAssertEqual($0 as? KeybaseClientError, .invalidReply)
                }
            }
        }
    }

    func testIdentityFailuresAndOfflineAreNotIgnored() throws {
        XCTAssertThrowsError(try ChatDecoder.result(from: reply(["identify_failures": [["username": "alice"]]]))) {
            XCTAssertEqual($0 as? KeybaseClientError, .identityFailure)
        }
        XCTAssertThrowsError(try ChatDecoder.result(from: reply(["offline": true]))) {
            XCTAssertEqual($0 as? KeybaseClientError, .offline)
        }
    }

    func testTextDecodedAsPlainASCIIAndMediaPayloadNeverDisplayed() throws {
        let result: [String: Any] = ["messages": [
            rawMessage(id: 4, kind: "attachment", body: "file:///etc/passwd"),
            rawMessage(id: 3, kind: "unfurl", body: "<script>secret</script>"),
            rawMessage(id: 2, kind: "edit", body: "old removed secret"),
            rawMessage(id: 1, body: "<b>hello</b> 😀\u{202e}"),
        ], "pagination": ["next": "b2xk", "last": false]]
        let page = try ChatDecoder.page(from: result, conversationID: testConversationID)
        XCTAssertEqual(page.messages.map(\.id), ["1", "2", "3", "4"])
        XCTAssertTrue(page.messages[0].body.hasPrefix("<b>hello</b> :grinning:"))
        XCTAssertTrue(page.messages.allSatisfy { $0.body.unicodeScalars.allSatisfy(\.isASCII) })
        XCTAssertEqual(page.messages[1].body, "[Message edited]")
        XCTAssertEqual(page.messages[2].body, "[Link preview omitted]")
        XCTAssertEqual(page.messages[3].body, "[Attachment omitted]")
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.next, "b2xk")
    }

    func testEphemeralAndRevokedContentIsNeverRetained() throws {
        var ephemeral = rawMessage(id: 1)
        var first = ephemeral["msg"] as! [String: Any]
        first["is_ephemeral"] = true
        ephemeral["msg"] = first
        var revoked = rawMessage(id: 2)
        var second = revoked["msg"] as! [String: Any]
        second["revoked_device"] = true
        revoked["msg"] = second
        let page = try ChatDecoder.page(from: ["messages": [revoked, ephemeral]], conversationID: testConversationID)
        XCTAssertEqual(page.messages.map(\.body), ["[Disappearing message omitted]", "[Message from a revoked device hidden]"])
    }

    func testUnverifiableMessagesKeepTheirPlaceInTheThread() throws {
        // Newest first, as the official API lists a thread.
        let unverifiable: [String: Any] = ["error": "could not decrypt"]
        let page = try ChatDecoder.page(from: ["messages": [unverifiable, rawMessage(id: 10), unverifiable,
                                                             unverifiable, rawMessage(id: 8)]],
                                        conversationID: testConversationID)
        XCTAssertEqual(page.messages.map(\.id), ["8", "error-3", "error-2", "10", "error-0"])
        XCTAssertEqual(page.messages.map(\.isNotice), [false, true, true, false, true])
        let onlyErrors = try ChatDecoder.page(from: ["messages": [unverifiable, unverifiable]],
                                              conversationID: testConversationID)
        XCTAssertEqual(onlyErrors.messages.map(\.id), ["error-1", "error-0"])
    }

    func testCrossConversationAndMalformedIDsFailClosed() throws {
        XCTAssertThrowsError(try ChatDecoder.page(from: ["messages": [rawMessage(id: 1)]], conversationID: String(repeating: "b", count: 64)))
        var value = rawMessage(id: 1)
        var inner = value["msg"] as! [String: Any]
        inner["id"] = true
        value["msg"] = inner
        XCTAssertThrowsError(try ChatDecoder.page(from: ["messages": [value]], conversationID: testConversationID))
        XCTAssertThrowsError(try ChatDecoder.page(from: ["messages": [rawMessage(id: 1), rawMessage(id: 1)]], conversationID: testConversationID))
    }

    func testReadUsesPeekAndBoundedPagination() async throws {
        let commands = try FakeCommands([listResult([conversation()]), ["messages": [], "pagination": ["last": true]]])
        _ = try await client(commands).read(conversationID: testConversationID, next: "b2xk")
        let requests = try await commands.requests()
        XCTAssertEqual(requests[1]["method"] as? String, "read")
        let options = (requests[1]["params"] as! [String: Any])["options"] as! [String: Any]
        XCTAssertEqual(options["peek"] as? Bool, true)
        XCTAssertEqual(options["fail_offline"] as? Bool, true)
        let pagination = options["pagination"] as! [String: Any]
        XCTAssertEqual(pagination["num"] as? Int, 100)
        XCTAssertEqual(pagination["next"] as? String, "b2xk")
        let args = await commands.recordedArguments()
        XCTAssertEqual(args[1], KeybaseClient.arguments + ["chat", "api"])
        // Literal on purpose: no external pinentry program may be executed.
        XCTAssertEqual(args[1], ["--no-auto-fork", "--no-debug", "--app-start-mode", "minimalist",
                                 "--pinentry", "none", "chat", "api"])
    }

    func testReadFollowsOfficialPaginationWithOmittedLast() async throws {
        // chat1.Pagination.Last is json:"last,omitempty": real nonfinal pages
        // omit it. Exercise the serialized reply and subsequent read request.
        let commands = try FakeCommands([
            listResult([conversation()]),
            ["messages": [rawMessage(id: 100)], "pagination": ["num": 100, "next": "b2xk"]],
            ["messages": [rawMessage(id: 1)], "pagination": ["num": 100, "next": "ZW5k", "last": true]],
        ])
        let service = client(commands)
        let latest = try await service.read(conversationID: testConversationID)
        XCTAssertEqual(latest.messages.map(\.id), ["100"])
        XCTAssertTrue(latest.hasMore)
        XCTAssertEqual(latest.next, "b2xk")
        let earlier = try await service.read(conversationID: testConversationID, next: latest.next)
        XCTAssertEqual(earlier.messages.map(\.id), ["1"])
        XCTAssertFalse(earlier.hasMore)
        let requests = try await commands.requests()
        let options = (requests[2]["params"] as! [String: Any])["options"] as! [String: Any]
        XCTAssertEqual((options["pagination"] as? [String: Any])?["next"] as? String, "b2xk")
    }

    func testPaginationRequiresBothNonfinalStatusAndNextToken() throws {
        for (pagination, hasMore) in [
            (["last": false, "next": "b2xk"] as [String: Any], true),
            (["last": true, "next": "b2xk"], false),
            (["num": 100], false),
            (["last": false, "next": ""], false),
        ] {
            let data = try reply(["messages": [], "pagination": pagination])
            let page = try ChatDecoder.page(from: ChatDecoder.result(from: data), conversationID: testConversationID)
            XCTAssertEqual(page.hasMore, hasMore)
        }
    }

    func testPaginationRejectsNonBooleanLastValues() throws {
        for value in [0, 1, -1, 1.5, "false", "true", NSNull(), [], [:]] as [Any] {
            let data = try reply(["messages": [], "pagination": ["next": "b2xk", "last": value]])
            XCTAssertThrowsError(try ChatDecoder.page(from: ChatDecoder.result(from: data), conversationID: testConversationID)) {
                XCTAssertEqual($0 as? KeybaseClientError, .invalidReply)
            }
        }
    }

    func testSendUsesGuardedMethodAndNormalizesEmoji() async throws {
        let commands = try FakeCommands([listResult([conversation()]), ["mode": "never"], ["id": 7, "message": "message sent"]])
        try await client(commands).send(conversationID: testConversationID, body: "hello 😀", expectedAccount: "alice")
        let methods = try await commands.methods()
        XCTAssertEqual(methods, ["list", "getunfurlsettings", "send_guarded"])
        let requests = try await commands.requests()
        let options = (requests.last!["params"] as! [String: Any])["options"] as! [String: Any]
        XCTAssertEqual((options["message"] as! [String: Any])["body"] as? String, "hello :grinning:")
        XCTAssertEqual(options["confirm_lumen_send"] as? Bool, false)
        XCTAssertEqual(options["nonblock"] as? Bool, false)
        XCTAssertEqual(options["expected_account"] as? String, "alice")
    }

    func testAccountSwitchAtMutationBoundaryFailsWithoutSendingOrFallback() async throws {
        for supported in [true, false] {
            let commands = GuardedCommands(supportsGuard: supported)
            let service = KeybaseClient(executable: URL(fileURLWithPath: "/test/keybase"), bundledBackend: true) { _, _, input, _, _ in
                try await commands.run(input)
            }
            let account = try await service.account()
            XCTAssertEqual(account, "alice")
            do {
                try await service.send(conversationID: testConversationID, body: "Draft prepared as Alice", expectedAccount: account)
                XCTFail("A switched account or old backend must not send")
            } catch { XCTAssertTrue(error is KeybaseClientError) }
            let effects = await commands.effects
            let methods = await commands.methods
            let expected = await commands.expectedAccounts
            XCTAssertEqual(effects, 0)
            XCTAssertEqual(expected, ["alice"])
            XCTAssertEqual(methods, ["list", "getunfurlsettings", "send_guarded"])
        }
    }

    func testOtherMutationsCarryExpectedAccountOnlyThroughGuardedMethods() async throws {
        let team = conversation(name: "fixture", topic: "general", members: "team")
        let commands = try FakeCommands([listResult([conversation()]), [String: Any](), ["id": testConversationID],
                                        listResult([conversation()]), listResult([team]), [String: Any](), listResult([team])])
        let service = client(commands)
        _ = try await service.conversations()
        try await service.markRead(conversationID: testConversationID, messageID: "1", expectedAccount: "alice")
        _ = try await service.openDirect(usernames: "bob", expectedAccount: "alice")
        _ = try await service.openTeam(name: "fixture", channel: "general", expectedAccount: "alice")
        let requests = try await commands.requests()
        let mutations = requests.filter { ["mark_guarded", "newconv_guarded", "join_guarded"].contains($0["method"] as? String ?? "") }
        XCTAssertEqual(mutations.count, 3)
        for request in mutations {
            let options = (request["params"] as! [String: Any])["options"] as! [String: Any]
            XCTAssertEqual(options["expected_account"] as? String, "alice")
        }
    }

    func testSendBlockedIfPreviewSettingDoesNotStick() async throws {
        let commands = try FakeCommands([listResult([conversation()]), ["mode": "always"], true, ["mode": "always"]])
        do {
            try await client(commands).send(conversationID: testConversationID, body: "hello", expectedAccount: "alice")
            XCTFail("Unsafe send was accepted")
        } catch { XCTAssertEqual(error as? KeybaseClientError, .previewsNotDisabled) }
        let methods = try await commands.methods()
        XCTAssertFalse(methods.contains("send_guarded"))
    }

    func testCompatibilityMutationsAndPreviewChangesFailClosedBeforeAnyProcess() async throws {
        let commands = try FakeCommands([])
        let service = client(commands, bundledBackend: false)
        try await service.prepareSecurity()
        for body in ["ordinary text", "https://example.com/", "/giphy dogs", ":custom-emoji:"] {
            do { try await service.send(conversationID: testConversationID, body: body, expectedAccount: "alice"); XCTFail("Read-only backend sent") }
            catch { XCTAssertEqual(error as? KeybaseClientError, .readOnlyBackend) }
        }
        do { try await service.markRead(conversationID: testConversationID, messageID: "1", expectedAccount: "alice"); XCTFail("Read-only backend marked") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .readOnlyBackend) }
        do { _ = try await service.openDirect(usernames: "bob", expectedAccount: "alice"); XCTFail("Read-only backend created") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .readOnlyBackend) }
        do { _ = try await service.openTeam(name: "fixture", channel: "general", expectedAccount: "alice"); XCTFail("Read-only backend joined") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .readOnlyBackend) }
        let methods = try await commands.methods()
        XCTAssertTrue(methods.isEmpty)
    }

    func testInvalidExpectedAccountAndUnicodeFailBeforeAnyProcess() async throws {
        for expected in ["", "Alice", "alice,bob", "al\u{202e}ice"] {
            let commands = try FakeCommands([])
            do { try await client(commands).send(conversationID: testConversationID, body: "hello", expectedAccount: expected); XCTFail("Invalid account accepted") }
            catch { XCTAssertEqual(error as? KeybaseClientError, .invalidExpectedAccount) }
            let methods = try await commands.methods()
            XCTAssertTrue(methods.isEmpty)
        }
        let commands = try FakeCommands([])
        do { try await client(commands).send(conversationID: testConversationID, body: "hello 中文", expectedAccount: "alice"); XCTFail("Unicode body accepted") }
        catch { XCTAssertTrue(error is ASCIIText.ValidationError) }
        let methods = try await commands.methods()
        XCTAssertTrue(methods.isEmpty)
    }

    func testSendIdentityFailureStopsBeforeMutation() async throws {
        let commands = try FakeCommands([["identify_failures": [["username": "alice"]], "conversations": [conversation()]]])
        do { try await client(commands).send(conversationID: testConversationID, body: "hello", expectedAccount: "alice"); XCTFail("Unsafe identity accepted") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .identityFailure) }
        let methods = try await commands.methods()
        XCTAssertEqual(methods, ["list"])
    }

    func testBundledBackendSendsLiteralASCIIWithoutOptionalServiceActions() async throws {
        let body = "/literal 18:00:00 :custom-emoji: https://giphy.com/image 😀"
        let commands = try FakeCommands([listResult([conversation()]), ["mode": "never"], ["id": 8]])
        try await client(commands, bundledBackend: true).send(conversationID: testConversationID, body: body, expectedAccount: "alice")
        let methods = try await commands.methods()
        XCTAssertEqual(methods, ["list", "getunfurlsettings", "send_guarded"])
        let requests = try await commands.requests()
        let options = (requests.last!["params"] as! [String: Any])["options"] as! [String: Any]
        XCTAssertEqual((options["message"] as! [String: Any])["body"] as? String,
                       "/literal 18:00:00 :custom-emoji: https://giphy.com/image :grinning:")
    }

    func testBundledBackendUnexpectedPreviewModeFailsWithoutChangingAccountPreference() async throws {
        let commands = try FakeCommands([["mode": "always"]])
        do { try await client(commands, bundledBackend: true).prepareSecurity(); XCTFail("Unsafe backend accepted") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .previewsNotDisabled) }
        let methods = try await commands.methods()
        XCTAssertEqual(methods, ["getunfurlsettings"])
    }

    func testExistingTeamChannelJoinedByIDWithoutCreation() async throws {
        var item = conversation(name: "example", topic: "general", members: "team")
        item["member_status"] = "left"
        var joined = item
        joined["member_status"] = "active"
        let commands = try FakeCommands([listResult([item]), [String: Any](), listResult([joined])])
        let value = try await client(commands).openTeam(name: "example", channel: "general", expectedAccount: "alice")
        XCTAssertEqual(value.displayName, "example #general")
        XCTAssertEqual(value.membership, .active)
        XCTAssertFalse(value.hasRestrictedMembership)
        let methods = try await commands.methods()
        XCTAssertEqual(methods, ["listconvsonname", "join_guarded", "list"])
    }

    func testMissingTeamChannelNeverCreated() async throws {
        let commands = try FakeCommands([listResult([])])
        do { _ = try await client(commands).openTeam(name: "example", channel: "new-channel", expectedAccount: "alice"); XCTFail("Missing channel created") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .channelNotFound) }
        let methods = try await commands.methods()
        XCTAssertEqual(methods, ["listconvsonname"])
    }

    func testUnicodeRecipientsRejectedBeforeCaseFoldingOrServiceCalls() async throws {
        let commands = try FakeCommands([])
        let client = client(commands)
        do { _ = try await client.openDirect(usernames: "\u{212a}atie", expectedAccount: "alice"); XCTFail("Unicode username was case-folded") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .invalidRecipients) }
        do { _ = try await client.openTeam(name: "\u{212a}eybase", channel: "general", expectedAccount: "alice"); XCTFail("Unicode team was case-folded") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .invalidChannel) }
        do { _ = try await client.openTeam(name: "keybase", channel: "\u{212a}eys", expectedAccount: "alice"); XCTFail("Unicode channel was case-folded") }
        catch { XCTAssertEqual(error as? KeybaseClientError, .invalidChannel) }
        let methods = try await commands.methods()
        XCTAssertTrue(methods.isEmpty)
    }
}

extension KeybaseClientTests {
    func testReviewNewestErrorRemainsAfterOlderMessages() throws {
        let result: [String: Any] = ["messages": [
            ["error": "synthetic message failed to decrypt"], rawMessage(id: 100), rawMessage(id: 99)
        ]]
        let page = try ChatDecoder.page(from: result, conversationID: testConversationID)
        XCTAssertEqual(page.messages.map(\.id), ["99", "100", "error-0"])
    }

    func testErrorNoticesKeepTheirPositionsAcrossTheWholeThread() throws {
        let result: [String: Any] = ["messages": [
            ["error": "private newest detail"], rawMessage(id: 100),
            ["error": "private middle detail"], ["error": "private adjacent detail"],
            rawMessage(id: 96), ["error": "private oldest detail"]
        ]]
        let page = try ChatDecoder.page(from: result, conversationID: testConversationID)
        XCTAssertEqual(page.messages.map(\.id), ["error-5", "96", "error-3", "error-2", "100", "error-0"])
        let notices = page.messages.filter(\.isNotice)
        XCTAssertEqual(notices.count, 4)
        XCTAssertTrue(notices.allSatisfy { $0.body == "[Message could not be verified or decrypted]" && $0.timestamp == nil })
        XCTAssertEqual(page.messages.last(where: { UInt32($0.id) != nil })?.id, "100")
    }

    func testSystemChangesUseFixedNoticesWithoutEmbeddingNestedContent() throws {
        func event(_ kind: String, tag: Any) throws -> String {
            var wrapper = rawMessage(id: 99)
            var message = wrapper["msg"] as! [String: Any]
            message["content"] = ["type": kind, "system": ["systemType": tag, "text": "Ignored"]]
            wrapper["msg"] = message
            let page = try ChatDecoder.page(from: ["messages": [wrapper]], conversationID: testConversationID)
            let rendered = try XCTUnwrap(page.messages.first)
            XCTAssertTrue(rendered.isNotice)
            XCTAssertFalse(rendered.body.contains("Ignored"))
            return rendered.body
        }
        XCTAssertEqual(try event("join", tag: 0), "[A participant joined the conversation]")
        XCTAssertEqual(try event("leave", tag: 0), "[A participant left the conversation]")
        XCTAssertEqual(try event("system", tag: 1), "[Team or conversation membership updated]")
        XCTAssertEqual(try event("system", tag: 6), "[Message retention policy changed]")
        XCTAssertEqual(try event("system", tag: 8), "[Keybase identity linked to this conversation]")
        for unknown in [true, "1", 0.1, 91] as [Any] {
            XCTAssertEqual(try event("system", tag: unknown), "[Conversation updated]")
        }
    }

    func testMembershipAndResetParticipantsAreExplicitAndASCII() throws {
        for status in ["active", "preview", "reset", "left", "removed", "never_joined"] {
            var item = conversation()
            item["member_status"] = status
            item["reset_users"] = ["alice", "bo\u{202e}b"]
            let value = try XCTUnwrap(ChatDecoder.conversations(from: listResult([item])).first)
            XCTAssertEqual(value.membership.rawValue, status)
            XCTAssertEqual(value.resetUsers, ["alice", "bo[U+202E]b"])
            XCTAssertEqual(value.hasRestrictedMembership, ["reset", "left", "removed"].contains(status))
            let notice = try XCTUnwrap(value.membershipNotice)
            XCTAssertTrue(notice.contains("Participants with reset accounts include alice, bo[U+202E]b"))
            XCTAssertTrue(notice.utf8.allSatisfy { $0 < 128 })
        }
        var active = conversation()
        active["member_status"] = "active"
        let value = try XCTUnwrap(ChatDecoder.conversations(from: listResult([active])).first)
        XCTAssertNil(value.membershipNotice)
        XCTAssertFalse(value.hasRestrictedMembership)
    }

    func testMissingAndUnknownMembershipDoNotPretendToBeActive() throws {
        for status in [nil, "future_status", "ACTIVE"] as [String?] {
            var item = conversation()
            item["member_status"] = status
            let value = try XCTUnwrap(ChatDecoder.conversations(from: listResult([item])).first)
            XCTAssertEqual(value.membership, .unknown)
            XCTAssertEqual(value.membershipNotice, "Membership status is unavailable. This conversation is read-only.")
            XCTAssertTrue(value.hasRestrictedMembership)
        }
    }

    func testFinalizedConversationCarriesResetContextAndCannotSend() throws {
        var item = conversation(members: "kbfs")
        item["member_status"] = "active"
        item["finalize_info"] = ["resetUser": "al\u{202e}ice", "resetDate": "2026-12-14",
                                 "resetFull": "unused official description", "resetTimestamp": 1_797_206_400_000] as [String: Any]
        let value = try XCTUnwrap(ChatDecoder.conversations(from: listResult([item])).first)
        XCTAssertTrue(value.hasRestrictedMembership)
        XCTAssertEqual(value.finalization?.resetUser, "al[U+202E]ice")
        XCTAssertEqual(value.finalization?.resetDate, "2026-12-14")
        XCTAssertTrue(value.membershipNotice?.contains("Sending is disabled") == true)
        XCTAssertTrue(value.membershipNotice?.contains("unused official description") == false)
        // Preserve the existing policy that does not expose successor history.
        item["superseded_by"] = [String(repeating: "b", count: 64)]
        XCTAssertTrue(try ChatDecoder.conversations(from: listResult([item])).isEmpty)
    }

    func testMalformedMembershipMetadataIsRejected() throws {
        let fields: [(String, [Any])] = [
            ("member_status", [true, 1, NSNull(), [], String(repeating: "a", count: 121)]),
            ("reset_users", [true, "alice", [1], [String(repeating: "a", count: 4_097)]]),
            ("finalize_info", [true, "reset", [], ["resetUser": 1], ["resetDate": NSNull()]])
        ]
        for (key, values) in fields {
            for malformed in values {
                var item = conversation()
                item[key] = malformed
                XCTAssertThrowsError(try ChatDecoder.conversations(from: listResult([item]))) {
                    XCTAssertEqual($0 as? KeybaseClientError, .invalidReply)
                }
            }
        }
        var item = conversation()
        item["reset_users"] = NSNull()
        item["finalize_info"] = NSNull()
        let value = try XCTUnwrap(ChatDecoder.conversations(from: listResult([item])).first)
        XCTAssertEqual(value.resetUsers, [])
        XCTAssertNil(value.finalization)
    }

    func testSendRechecksExplicitMembershipRestrictionsBeforeMutation() async throws {
        let restrictions: [[String: Any]] = [["member_status": "reset"], ["member_status": "left"],
                                            ["member_status": "removed"], ["member_status": "future_status"],
                                            ["finalize_info": [String: Any]()]]
        for metadata in restrictions {
            var active = conversation()
            active["member_status"] = "active"
            var restricted = active
            for (key, value) in metadata { restricted[key] = value }
            let commands = try FakeCommands([listResult([active]), listResult([restricted])])
            let service = client(commands)
            _ = try await service.conversations()
            do {
                try await service.send(conversationID: testConversationID, body: "fixture", expectedAccount: "alice")
                XCTFail("A changed membership must block the send")
            } catch { XCTAssertEqual(error as? KeybaseClientError, .restrictedMembership) }
            do {
                try await service.markRead(conversationID: testConversationID, messageID: "1", expectedAccount: "alice")
                XCTFail("A restricted conversation must not send a receipt")
            } catch { XCTAssertEqual(error as? KeybaseClientError, .restrictedMembership) }
            let methods = try await commands.methods()
            XCTAssertEqual(methods, ["list", "list"])
        }
    }

    func testPreviewAndNeverJoinedConversationsKeepGuardedSending() async throws {
        for status in ["preview", "never_joined"] {
            var item = conversation()
            item["member_status"] = status
            let commands = try FakeCommands([listResult([item]), ["mode": "never"], ["id": 8]])
            try await client(commands).send(conversationID: testConversationID, body: "fixture", expectedAccount: "alice")
            let methods = try await commands.methods()
            XCTAssertEqual(methods, ["list", "getunfurlsettings", "send_guarded"])
        }
    }
}
