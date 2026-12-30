import Foundation

/// This is a readiness hint, not authorization for chat. Connect must still
/// verify the current account and the backend's policy before loading messages.
public enum ServiceReadiness: Equatable, Sendable {
    case signedIn
    case needsAccount
}

public enum ServiceStartupError: LocalizedError, Equatable {
    case noOwnedService
    case timedOut
    case exited
    case invalidReply

    public var errorDescription: String? {
        switch self {
        case .noOwnedService:
            return "This app has no service to restart. Choose Start service, or Connect to an existing service."
        case .timedOut:
            return "The service has not become ready within the startup limit. Try Connect again, or restart the service started by this app."
        case .exited:
            return "The service started by this app exited before it became ready. Try Start service again."
        case .invalidReply:
            return "The service returned an invalid readiness response. Reinstall the complete app if this continues."
        }
    }
}

enum ServiceProcessState { case running, exited }

/// The only live probe is the official CLI's local GetCurrentStatus RPC. Its
/// JSON form succeeds even when logged out; stderr is never interpreted as an
/// account state. No usernames, device names or raw command errors are retained.
enum ServiceReadinessCheck {
    typealias Probe = @Sendable (TimeInterval) async throws -> ProcessOutput

    static func validateTimeout(_ timeout: TimeInterval) throws {
        guard timeout.isFinite, timeout > 0, timeout <= 600 else {
            throw ProcessRunnerError.invalidParameters
        }
    }

    static func parse(_ output: ProcessOutput) throws -> ServiceReadiness? {
        guard output.status == 0 else { return nil }
        guard !output.stdout.isEmpty, output.stdout.count <= 64 * 1024 else {
            throw ServiceStartupError.invalidReply
        }
        struct User: Decodable { let username: String }
        struct CurrentStatus: Decodable { let loggedIn: Bool; let user: User? }
        guard let status = try? JSONDecoder().decode(CurrentStatus.self, from: output.stdout) else {
            throw ServiceStartupError.invalidReply
        }
        guard status.loggedIn else { return .needsAccount }
        guard let username = status.user?.username else { throw ServiceStartupError.invalidReply }
        guard KeybaseClient.validUsername(username) else { throw ServiceStartupError.invalidReply }
        return .signedIn
    }

    static func wait(timeout: TimeInterval, retryInterval: TimeInterval = 1,
                     probeTimeout: TimeInterval = 5,
                     state: @Sendable () throws -> ServiceProcessState,
                     probe: Probe) async throws -> ServiceReadiness {
        try validateTimeout(timeout)
        guard retryInterval.isFinite, retryInterval > 0, retryInterval <= 5,
              probeTimeout.isFinite, probeTimeout > 0, probeTimeout <= 15 else {
            throw ProcessRunnerError.invalidParameters
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        func remaining() -> TimeInterval {
            let now = DispatchTime.now().uptimeNanoseconds
            return now < deadline ? Double(deadline - now) / 1_000_000_000 : 0
        }
        while true {
            try Task.checkCancellation()
            let before = try state()
            let budget = min(probeTimeout, remaining())
            guard budget > 0 else { throw ServiceStartupError.timedOut }
            let output: ProcessOutput?
            do { output = try await probe(budget) }
            catch ProcessRunnerError.timedOut { output = nil }
            // Cancellation, trust failures and process safety limits are final;
            // only a command timeout/nonzero status indicates "not ready yet".
            try Task.checkCancellation()
            let after = try state()
            guard remaining() > 0 else { throw ServiceStartupError.timedOut }
            if let output, let readiness = try parse(output) { return readiness }
            // A duplicate launch may exit because another service already owns
            // the socket. Always allow one probe after exit before reporting it.
            if case .exited = before { throw ServiceStartupError.exited }
            if case .exited = after { continue }
            try await Task.sleep(nanoseconds: UInt64(min(retryInterval, remaining()) * 1_000_000_000))
        }
    }
}
