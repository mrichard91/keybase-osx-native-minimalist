import Foundation

/// Retains official Keybase identity, key custody, encryption, and provisioning.
/// This adapter accepts only private chat operations and a bounded JSON response.
public actor KeybaseClient {
    public typealias CommandRunner = @Sendable (URL, [String], Data?, TimeInterval, Int) async throws -> ProcessOutput
    private let executable: URL
    private let runner: CommandRunner
    private let bundledBackend: Bool
    private var knownConversations: [String: Conversation] = [:]
    /// `--pinentry none` keeps the CLI from executing an external pinentry
    /// program for secret prompts; they stay on the app's own terminal flow.
    public static let arguments = ["--no-auto-fork", "--no-debug", "--app-start-mode", "minimalist",
                                   "--pinentry", "none"]

    public init(executable: URL) {
        self.executable = executable
        self.bundledBackend = KeybaseExecutable.isBundled(executable)
        self.runner = { executable, arguments, input, timeout, limit in
            try KeybaseExecutable.validate(executable)
            return try await ProcessRunner.run(executable: executable, arguments: arguments, input: input,
                                               timeout: timeout, outputLimit: limit)
        }
    }

    /// Test seam: production callers always use the signature-verifying initializer.
    init(executable: URL, bundledBackend: Bool = false, runner: @escaping CommandRunner) {
        self.executable = executable
        self.runner = runner
        self.bundledBackend = bundledBackend
    }

    public func account() async throws -> String {
        let output = try await runner(executable, Self.arguments + ["whoami"], nil, 15, 64 * 1024)
        try successful(output)
        guard let raw = String(data: output.stdout, encoding: .utf8), raw.utf8.allSatisfy({ $0 < 128 }) else {
            throw KeybaseClientError.invalidReply
        }
        let username = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validUsername(username) else { throw KeybaseClientError.invalidReply }
        return username
    }

    /// Compatibility mode is read-only and never changes shared preferences.
    public func prepareSecurity() async throws {
        guard bundledBackend else { return }
        let settings = try await api("getunfurlsettings") as? [String: Any]
        guard settings?["mode"] as? String == "never" else {
            throw KeybaseClientError.previewsNotDisabled
        }
    }

    public func conversations() async throws -> [Conversation] {
        let result = try await api("list", options: ["topic_type": "CHAT", "fail_offline": true])
        let conversations = try ChatDecoder.conversations(from: result)
        knownConversations = Dictionary(uniqueKeysWithValues: conversations.map { ($0.id, $0) })
        return conversations
    }

    public func read(conversationID: String, next: String? = nil) async throws -> MessagePage {
        try validateConversationID(conversationID)
        if knownConversations[conversationID] == nil { _ = try await refreshConversation(conversationID) }
        var pagination: [String: Any] = ["num": 100]
        if let next {
            guard ChatDecoder.validPageToken(next) else { throw KeybaseClientError.invalidReply }
            pagination["next"] = next
        }
        let result = try await api("read", options: ["conversation_id": conversationID, "pagination": pagination,
                                                   "peek": true, "fail_offline": true])
        return try ChatDecoder.page(from: result, conversationID: conversationID)
    }

    public func markRead(conversationID: String, messageID: String, expectedAccount: String) async throws {
        try requireGuardedMutations(expectedAccount)
        try validateConversationID(conversationID)
        guard let conversation = knownConversations[conversationID],
              let id = UInt32(messageID), id > 0 else { throw KeybaseClientError.invalidConversation }
        guard !conversation.hasRestrictedMembership else { throw KeybaseClientError.restrictedMembership }
        _ = try await api("mark_guarded", options: ["conversation_id": conversationID, "message_id": id, "expected_account": expectedAccount])
    }

    public func send(conversationID: String, body: String, expectedAccount: String) async throws {
        try requireGuardedMutations(expectedAccount)
        try validateConversationID(conversationID)
        let plainBody = try ASCIIText.validateOutgoing(body)
        let conversation = try await refreshConversation(conversationID)
        guard !conversation.hasRestrictedMembership else { throw KeybaseClientError.restrictedMembership }
        try await prepareSecurity()
        // Explicit false prevents the CLI ChatUI from approving inline Stellar payments.
        let result = try await api("send_guarded", options: ["conversation_id": conversationID,
                                                     "message": ["body": plainBody], "nonblock": false,
                                                     "confirm_lumen_send": false, "expected_account": expectedAccount])
        guard let dictionary = result as? [String: Any], ChatDecoder.messageID(dictionary["id"]) != nil else {
            // Never retry automatically: a failed response can follow a successful send.
            throw KeybaseClientError.service("The send result could not be confirmed. Refresh the conversation before trying again.")
        }
    }

    public func openDirect(usernames: String, expectedAccount: String) async throws -> Conversation {
        try requireGuardedMutations(expectedAccount)
        // Validate before case folding: Unicode characters such as Kelvin sign
        // can lowercase to ASCII and otherwise target an unintended account.
        guard usernames.utf8.count <= 4096, usernames.utf8.allSatisfy({ $0 < 128 }) else {
            throw KeybaseClientError.invalidRecipients
        }
        let users = usernames.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard !users.isEmpty, users.count <= 20, users.allSatisfy(Self.validUsername),
              Set(users).count == users.count else { throw KeybaseClientError.invalidRecipients }
        let result = try await api("newconv_guarded", options: ["expected_account": expectedAccount, "channel": ["name": users.joined(separator: ","),
                                    "public": false, "members_type": "impteamnative", "topic_type": "CHAT"]])
        guard let id = (result as? [String: Any])?["id"] as? String else { throw KeybaseClientError.invalidReply }
        return try await refreshConversation(id)
    }

    /// Only joins an existing channel. It never creates teams or channels.
    public func openTeam(name: String, channel: String, expectedAccount: String) async throws -> Conversation {
        try requireGuardedMutations(expectedAccount)
        guard name.utf8.count <= 255, channel.utf8.count <= 255,
              name.utf8.allSatisfy({ $0 < 128 }), channel.utf8.allSatisfy({ $0 < 128 }) else {
            throw KeybaseClientError.invalidChannel
        }
        let team = name.trimmingCharacters(in: .whitespaces).lowercased()
        let topic = channel.trimmingCharacters(in: .whitespaces).lowercased()
        guard Self.validName(team, extra: "_."), Self.validName(topic, extra: "_-") else {
            throw KeybaseClientError.invalidChannel
        }
        let result = try await api("listconvsonname", options: ["name": team, "members_type": "team", "topic_type": "CHAT"])
        let matches = try ChatDecoder.conversations(from: result).filter {
            $0.isTeam && $0.name == team && $0.topic == topic
        }
        guard matches.count == 1, let conversation = matches.first else { throw KeybaseClientError.channelNotFound }
        _ = try await api("join_guarded", options: ["conversation_id": conversation.id, "expected_account": expectedAccount])
        return try await refreshConversation(conversation.id)
    }

    private func refreshConversation(_ id: String) async throws -> Conversation {
        try validateConversationID(id)
        let result = try await api("list", options: ["conversation_id": id, "topic_type": "CHAT", "fail_offline": true])
        let list = try ChatDecoder.conversations(from: result)
        guard list.count == 1, let conversation = list.first, conversation.id == id else {
            knownConversations.removeValue(forKey: id)
            throw KeybaseClientError.invalidConversation
        }
        knownConversations[id] = conversation
        return conversation
    }

    private func requireGuardedMutations(_ expectedAccount: String) throws {
        guard bundledBackend else { throw KeybaseClientError.readOnlyBackend }
        guard Self.validUsername(expectedAccount) else { throw KeybaseClientError.invalidExpectedAccount }
    }

    private func validateConversationID(_ id: String) throws {
        guard ChatDecoder.validConversationID(id) else { throw KeybaseClientError.invalidConversation }
    }

    static func validUsername(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return (2...16).contains(bytes.count) && bytes.first.map { (97...122).contains($0) || (48...57).contains($0) } == true &&
            bytes.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }

    private static func validName(_ value: String, extra: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || extra.utf8.contains($0)
        }
    }

    private func api(_ method: String, options: [String: Any]? = nil) async throws -> Any {
        var request: [String: Any] = ["method": method]
        if let options { request["params"] = ["options": options] }
        var input = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        input.append(10)
        let output = try await runner(executable, Self.arguments + ["chat", "api"], input, 45, ChatDecoder.maximumReplyBytes)
        try successful(output)
        return try ChatDecoder.result(from: output.stdout)
    }

    private func successful(_ output: ProcessOutput) throws {
        guard output.status == 0 else {
            // CLI stderr can contain account details; only the bounded sanitized error is shown.
            let detail = String(data: output.stderr.prefix(2048), encoding: .utf8) ?? "The Keybase service command failed."
            throw KeybaseClientError.service(detail.isEmpty ? "The Keybase service command failed." : detail)
        }
    }
}
