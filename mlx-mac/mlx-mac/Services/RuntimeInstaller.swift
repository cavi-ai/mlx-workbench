import Foundation
import os

// MARK: - RuntimeInstaller
//
// Guided runtime setup ("click a button, it handles it"): runs the repo's
// `make install` — submodule check + .venv (Python 3.12) + convert/serve
// packages — with a live log tail. Only available when a checkout is known
// (WorkbenchPython.repoRoot(): the build checkout, or the checkout holding the
// configured agent path); otherwise the manual hint stays.

@MainActor
final class RuntimeInstaller: ObservableObject {
    enum State: Equatable {
        case idle
        case running, stopping, checking, cancelled
        case succeeded
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    /// Last lines of installer output, newest last. Capped so a long pip
    /// scroll can't grow memory unboundedly.
    @Published private(set) var logTail: [String] = []
    @Published private(set) var runtimeReport: RuntimeReport?
    @Published private(set) var stage = ""
    @Published private(set) var recoveryBlocked = false
    @Published private(set) var prerequisites: RuntimeInstallPrerequisites?
    @Published private(set) var isCheckingPrerequisites = false
    private let rootProvider: () -> URL?
    private let checkRuntime: (() async -> RuntimeReport)?
    private let checkPrerequisites: (@Sendable (URL) async -> RuntimeInstallPrerequisites)?
    private var cancellation: CLIInvocationCancellation?
    private var prerequisiteTask: Task<RuntimeInstallPrerequisites, Never>?

    init(repoRoot: @escaping () -> URL? = { WorkbenchPython.repoRoot() },
         checkRuntime: (() async -> RuntimeReport)? = nil,
         checkPrerequisites: (@Sendable (URL) async -> RuntimeInstallPrerequisites)? = nil) {
        rootProvider = repoRoot
        self.checkRuntime = checkRuntime
        self.checkPrerequisites = checkPrerequisites
    }

    private static let maxTailLines = 200

    /// The repo checkout the installer would operate on, if discoverable.
    var repoRoot: URL? { rootProvider() }

    var isBusy: Bool { state == .running || state == .stopping || state == .checking || isCheckingPrerequisites }
    var canCancel: Bool { state == .running }

    var canInstall: Bool {
        repoRoot != nil && checkRuntime != nil && !isBusy && !recoveryBlocked
    }

    var canInstallBaseRuntime: Bool {
        canInstall && (checkPrerequisites == nil || (prerequisites?.root == repoRoot?.path && prerequisites?.canInstall == true))
    }
    var hasPrerequisiteCheck: Bool { checkPrerequisites != nil }

    func refreshPrerequisites() async {
        guard !isBusy, let root = repoRoot, let checkPrerequisites else { return }
        isCheckingPrerequisites = true
        defer { isCheckingPrerequisites = false }
        let report = await checkPrerequisites(root)
        guard repoRoot?.path == root.path else { prerequisites = nil; return }
        prerequisites = report
    }

    var summary: String {
        switch state {
        case .idle: return "Not started"
        case .running: return stage
        case .stopping: return "Stopping installer…"
        case .checking: return "Checking base tools…"
        case .cancelled: return "Installation cancelled"
        case .succeeded: return "Install command finished"
        case .failed(let reason): return "Install failed: \(reason)"
        }
    }

    var readinessSummary: String? {
        runtimeReport.map {
            SetupReadiness(agentReady: true, convertReady: $0.convert.ok, serveReady: $0.serve.ok).runtimeMessage
        }
    }

    var recoveryMessage: String? {
        if recoveryBlocked {
            return "Installer shutdown could not be confirmed. Retry is disabled. Close Workbench and inspect the install log before repairing the environment."
        }
        switch state {
        case .cancelled, .failed:
            return "The environment may be partially installed. Review the tool checks and install log before retrying."
        case .succeeded where runtimeReport?.ok == false:
            return "The install command finished, but base tools still need setup. Review the tool checks and install log before retrying."
        default: return nil
        }
    }

    func cancel() {
        guard canCancel else { return }
        state = .stopping
        cancellation?.cancel()
        prerequisiteTask?.cancel()
    }

    func install(labAgentPath: String? = nil, inference: Bool = false) async {
        guard (labAgentPath == nil ? canInstallBaseRuntime : canInstall), let repoRoot, let checkRuntime else { return }
        let token = CLIInvocationCancellation()
        cancellation = token
        state = .running
        stage = "Preparing installation…"
        runtimeReport = nil
        logTail = []

        // Bound delivery and drain it before publishing the attempt's result.
        let (lines, delivery) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(Self.maxTailLines))
        let consumer = Task {
            for await line in lines {
                logTail.append(line)
                if logTail.count > Self.maxTailLines {
                    logTail.removeFirst(logTail.count - Self.maxTailLines)
                }
            }
        }
        let outcome: State
        do {
            var environment: [String: String]?
            if labAgentPath == nil, let checkPrerequisites {
                stage = "Checking installation prerequisites…"
                let task = Task { await checkPrerequisites(repoRoot) }
                prerequisiteTask = task
                let report = await task.value
                prerequisiteTask = nil
                if token.isRequested { throw CancellationError() }
                prerequisites = report
                guard self.repoRoot?.path == repoRoot.path else {
                    throw InstallError.prerequisitesChanged
                }
                guard report.canInstall else { throw InstallError.prerequisitesChanged }
                environment = report.environment
            }
            let executable: URL
            let arguments: [String]
            if let labAgentPath {
                guard let python = WorkbenchPython.preferredExecutable(repoRoot: repoRoot) else {
                    throw BridgeError.skillUnavailable
                }
                let requirements = URL(fileURLWithPath: labAgentPath).appendingPathComponent(
                    inference ? "requirements-lab-inference.txt" : "requirements-lab.txt")
                guard FileManager.default.fileExists(atPath: requirements.path) else {
                    throw BridgeError.skillOutputUnreadable
                }
                executable = python
                arguments = ["-m", "pip", "install", "-r", requirements.path]
                stage = inference ? "Installing video runtime…" : "Installing study tools…"
            } else {
                executable = URL(fileURLWithPath: "/usr/bin/make")
                arguments = ["install"]
                stage = "Installing base tools…"
            }
            try await Self.runInstall(repoRoot: repoRoot, executable: executable, arguments: arguments,
                environment: environment, cancellation: token, onLine: { delivery.yield($0) })
            outcome = .succeeded
        } catch is CancellationError {
            outcome = .cancelled
        } catch {
            if case InstallError.shutdownIncomplete = error { recoveryBlocked = true }
            outcome = .failed(AppHost.render(error))
        }
        delivery.finish()
        await consumer.value
        cancellation = nil
        guard !recoveryBlocked else { state = outcome; return }
        state = .checking
        runtimeReport = await checkRuntime()
        state = outcome
    }

    /// Runs `make install` in the repo root, streaming combined output
    /// line-by-line. Throws on non-zero exit with the last lines as context.
    nonisolated static func runMakeInstall(
        repoRoot: URL,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws {
        try await runInstall(repoRoot: repoRoot, executable: URL(fileURLWithPath: "/usr/bin/make"),
                             arguments: ["install"], onLine: onLine)
    }

    nonisolated static func runInstall(
        repoRoot: URL, executable: URL, arguments: [String],
        environment: [String: String]? = nil, timeout: TimeInterval? = nil,
        cancellation: CLIInvocationCancellation? = nil,
        registry: CLIProcessRegistry = .shared,
        terminationGrace: TimeInterval = CLIProcess.terminationGrace,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws {
        let token = cancellation ?? CLIInvocationCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try runOwnedInstall(repoRoot: repoRoot, executable: executable, arguments: arguments,
                            environment: environment, timeout: timeout,
                            cancellation: token, registry: registry, terminationGrace: terminationGrace, onLine: onLine)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    /// `ChildProcess` owns launch, group shutdown, exit and EOF. The registry keeps
    /// ownership through app termination, including an incomplete shutdown.
    nonisolated private static func runOwnedInstall(
        repoRoot: URL, executable: URL, arguments: [String],
        environment: [String: String]?, timeout: TimeInterval?,
        cancellation: CLIInvocationCancellation, registry: CLIProcessRegistry,
        terminationGrace: TimeInterval, includeStandardError: Bool = true,
        onLine: @escaping @Sendable (String) -> Void
    ) throws {
        if cancellation.isRequested { throw CancellationError() }
        let result: ChildProcess.Result
        do {
            result = try ChildProcess.run(
                ChildProcess.Command(executable: executable, arguments: arguments, environment: environment,
                                     currentDirectory: repoRoot, input: .inherit),
                output: .lines(includeStandardError: includeStandardError, onLine: onLine),
                deadline: timeout.map { ProcessInfo.processInfo.systemUptime + $0 },
                shutdown: .init(grace: terminationGrace, waitsForGroup: true, stopsWhenSignalled: true),
                cancellation: cancellation, registry: registry)
        } catch let interruption as ChildProcess.Interruption {
            if !interruption.reasons.isDisjoint(with: [.refused, .signalled]) { cancellation.cancel() }
            if interruption.incomplete { throw InstallError.shutdownIncomplete }
            if interruption.reasons.contains(.timedOut) { throw InstallError.timedOut }
            throw CancellationError()
        }
        if cancellation.isRequested { throw CancellationError() }
        guard result.status == 0 else { throw InstallError.exited(Int(result.status)) }
    }

    enum InstallError: LocalizedError {
        case exited(Int), shutdownIncomplete, timedOut, prerequisitesChanged, outputTooLarge

        var errorDescription: String? {
            switch self {
            case .outputTooLarge: return "The runtime check returned too much output."
            case .exited(let code): return "Runtime installation exited with status \(code)."
            case .shutdownIncomplete: return "Installer shutdown did not finish."
            case .timedOut: return "The installation prerequisite check timed out."
            case .prerequisitesChanged: return "Installation prerequisites changed. Review the checks before trying again."
            }
        }
    }

    nonisolated static func inspectPrerequisites(root: URL) async -> RuntimeInstallPrerequisites {
        await RuntimeInstallPrerequisites.inspect(root: root) { executable, arguments, environment in
            let output = PrerequisiteOutput()
            do {
                try await runInstall(repoRoot: root, executable: executable, arguments: arguments,
                    environment: environment, timeout: 5, onLine: { output.append($0) })
                return output.value
            } catch { return nil }
        }
    }

    /// A synchronous runtime probe shares the installer's bounded process-group
    /// ownership. Callers already run Health checks off the main actor.
    nonisolated static func probe(executable: URL, arguments: [String], environment: [String: String],
                                  timeout: TimeInterval) throws -> String {
        let output = PrerequisiteOutput()
        let cancellation = CLIInvocationCancellation()
        do {
            try runOwnedInstall(repoRoot: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                executable: executable, arguments: arguments, environment: environment, timeout: timeout,
                cancellation: cancellation, registry: .shared, terminationGrace: 0.2, includeStandardError: false,
                onLine: { line in
                    output.append(line)
                    if output.exceededLimit { cancellation.cancel() }
                })
        } catch {
            if output.exceededLimit { throw InstallError.outputTooLarge }
            throw error
        }
        if output.exceededLimit { throw InstallError.outputTooLarge }
        return output.value
    }

    private final class PrerequisiteOutput: Sendable {
        private struct Captured { var text = ""; var overflow = false }
        private let captured = OSAllocatedUnfairLock(initialState: Captured())
        var exceededLimit: Bool { captured.withLock { $0.overflow } }
        var value: String { captured.withLock { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) } }
        func append(_ line: String) {
            captured.withLock {
                let remaining = 16 * 1024 - $0.text.utf8.count
                if (line + "\n").utf8.count > remaining { $0.overflow = true }
                if remaining > 0 { $0.text += String(decoding: (line + "\n").utf8.prefix(remaining), as: UTF8.self) }
            }
        }
    }
}
