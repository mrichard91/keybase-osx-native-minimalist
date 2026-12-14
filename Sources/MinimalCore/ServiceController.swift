import Foundation
import Darwin
import CKeybaseProcess

/// Owns only the foreground Go service it starts. Never controls a shared service
/// through `keybase ctl stop` and never launches the Electron app, KBFS or updater.
public final class ServiceController: @unchecked Sendable {
    private let executable: URL
    private let validator: (URL) throws -> Void
    private let registry: ChildProcessRegistry
    private let grace: TimeInterval
    private let readinessProbe: ServiceReadinessCheck.Probe
    private let lock = NSLock()
    private var child: OwnedChildProcess?
    private var generation: UInt64 = 0

    public convenience init(executable: URL) {
        self.init(executable: executable, validator: KeybaseExecutable.validate,
                  registry: .shared, grace: 2)
    }

    /// Internal seam uses inert fixtures without weakening production validation.
    init(executable: URL, validator: @escaping (URL) throws -> Void,
         registry: ChildProcessRegistry = ChildProcessRegistry(), grace: TimeInterval = 0.1,
         readinessProbe: ServiceReadinessCheck.Probe? = nil) {
        self.executable = executable
        self.validator = validator
        self.registry = registry
        self.grace = grace
        self.readinessProbe = readinessProbe ?? { timeout in
            try validator(executable)
            return try await ProcessRunner.run(executable: executable,
                arguments: KeybaseClient.arguments + ["whoami", "--json"],
                timeout: timeout, outputLimit: 64 * 1024)
        }
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        if case .running = processStateLocked() { return true }
        return false
    }

    public func start() throws {
        lock.lock(); defer { lock.unlock() }
        _ = try startLocked()
    }

    private func startLocked() throws -> UInt64 {
        try Task.checkCancellation()
        if let child {
            if case .running = child.observe() { return generation }
            child.stop()
            self.child = nil
        }
        try validator(executable)
        try Task.checkCancellation()
        let arguments = [executable.path, "--no-auto-fork", "--no-debug", "--app-start-mode", "minimalist", "service"]
        child = try registry.launch {
            var pid: pid_t = 0
            let result = withCStringArray(arguments) { argv in
                withCStringArray(ProcessRunner.environment.map { "\($0.key)=\($0.value)" }) { env in
                    executable.path.withCString { path in
                        NSHomeDirectory().withCString { directory in
                            kb_spawn_quiet(path, argv, env, directory, &pid)
                        }
                    }
                }
            }
            guard result == 0 else { throw ProcessRunnerError.launchFailed }
            return OwnedChildProcess(pid: pid)
        }
        generation &+= 1
        return generation
    }

    /// Call only after an explicit user action. Validation/spawn and bounded
    /// retries execute away from the main actor. Cancelling ends the probes,
    /// leaving the owned service available for a later Connect or explicit stop.
    public func startAndWait(timeout: TimeInterval = 180) async throws -> ServiceReadiness {
        try Task.checkCancellation()
        try ServiceReadinessCheck.validateTimeout(timeout)
        let token = try beginStart(restart: false)
        return try await waitUntilReady(generation: token, timeout: timeout)
    }

    /// A restart can stop only our recorded child/process group. In particular,
    /// a ready pre-existing service discovered after a duplicate launch is never
    /// targeted through a socket, command or process-name lookup.
    public func restartAndWait(timeout: TimeInterval = 180) async throws -> ServiceReadiness {
        try Task.checkCancellation()
        try ServiceReadinessCheck.validateTimeout(timeout)
        let token = try beginStart(restart: true)
        return try await waitUntilReady(generation: token, timeout: timeout)
    }

    public func waitUntilReady(timeout: TimeInterval = 180) async throws -> ServiceReadiness {
        let token = try currentGeneration()
        return try await waitUntilReady(generation: token, timeout: timeout)
    }

    private func beginStart(restart: Bool) throws -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        try Task.checkCancellation()
        if restart {
            guard child != nil else { throw ServiceStartupError.noOwnedService }
            // A replaced/damaged executable must not first destroy a working
            // service. Validate before stopping, then again before its launch.
            try validator(executable)
            try Task.checkCancellation()
            child?.stop(signal: SIGTERM, grace: grace)
            child = nil
            generation &+= 1
        }
        return try startLocked()
    }

    private func currentGeneration() throws -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        guard child != nil else { throw ServiceStartupError.noOwnedService }
        return generation
    }

    private func processStateLocked() -> ServiceProcessState {
        guard let child else { return .exited }
        if case .running = child.observe() { return .running }
        child.stop()
        // Retain the stopped handle until the next start/stop so a readiness
        // waiter can make its final probe even after isRunning observes exit.
        return .exited
    }

    private func processState(generation token: UInt64) throws -> ServiceProcessState {
        lock.lock(); defer { lock.unlock() }
        guard token == generation, child != nil else { throw CancellationError() }
        return processStateLocked()
    }

    private func waitUntilReady(generation token: UInt64, timeout: TimeInterval) async throws -> ServiceReadiness {
        try await ServiceReadinessCheck.wait(timeout: timeout,
            state: { try self.processState(generation: token) }, probe: readinessProbe)
    }

    /// Give the owned service up to two seconds to exit, then kill its process
    /// group and reap the leader before returning. This is safe to call repeatedly.
    public func stop() {
        lock.lock(); defer { lock.unlock() }
        child?.stop(signal: SIGTERM, grace: grace)
        child = nil
        generation &+= 1
    }

    deinit { stop() }
}
