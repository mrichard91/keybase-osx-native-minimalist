import Foundation
import MinimalCore

/// The UI depends on chat operations rather than process execution. The production
/// implementation always uses KeybaseClient; UI tests provide an in-memory actor.
protocol ChatService: Sendable {
    func account() async throws -> String
    func prepareSecurity() async throws
    func conversations() async throws -> [Conversation]
    func read(conversationID: String, next: String?) async throws -> MessagePage
    func markRead(conversationID: String, messageID: String, expectedAccount: String) async throws
    func send(conversationID: String, body: String, expectedAccount: String) async throws
    func openDirect(usernames: String, expectedAccount: String) async throws -> Conversation
    func openTeam(name: String, channel: String, expectedAccount: String) async throws -> Conversation
}

extension KeybaseClient: ChatService {}

/// Service ownership is separate from chat operations and account verification.
protocol ServiceStarting: AnyObject, Sendable {
    var isRunning: Bool { get }
    func startAndWait(timeout: TimeInterval) async throws -> ServiceReadiness
    func restartAndWait(timeout: TimeInterval) async throws -> ServiceReadiness
    func stop()
}

extension ServiceController: ServiceStarting {}
