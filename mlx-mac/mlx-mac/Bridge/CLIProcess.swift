import AppKit
import Foundation
import os

// MARK: - AgentProcessGroup
//
// One launched mlx-agent child. Foundation launches it as the leader of its
// own process group, and the backend Python it runs for media work stays in
// that group, so signalling the group reaches both. A child that does not
// lead a group is signalled alone, like `_kill_process_group` in
// mlx_workbench/bridge.py.

struct AgentProcessGroup: Hashable {
    let pid: pid_t
    let leadsGroup: Bool

    init(pid: pid_t) {
        self.pid = pid
        leadsGroup = getpgid(pid) == pid
    }

    var isAlive: Bool {
        (leadsGroup ? killpg(pid, 0) : kill(pid, 0)) == 0
    }

    func signal(_ number: Int32) {
        _ = leadsGroup ? killpg(pid, number) : kill(pid, number)
    }

    /// SIGTERM every group, then SIGKILL whatever is still alive after `grace`.
    static func stop(_ groups: [AgentProcessGroup], grace: TimeInterval) {
        groups.forEach { $0.signal(SIGTERM) }
        let deadline = Date().addingTimeInterval(grace)
        var living = groups.filter(\.isAlive)
        while !living.isEmpty && Date() < deadline {
            usleep(20_000)
            living = living.filter(\.isAlive)
        }
        living.forEach { $0.signal(SIGKILL) }
    }
}

// MARK: - CLIProcessRegistry
//
// Live mlx-agent children. App termination stops every live group so no
// agent or backend keeps running (and writing outputs) after quit.

final class CLIProcessRegistry: NSObject, Sendable {
    static let shared = CLIProcessRegistry(notificationCenter: .default)

    private struct State: Sendable {
        var groups: [pid_t: AgentProcessGroup] = [:]
        var terminating = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let notificationCenter: NotificationCenter
    private let terminationGrace: TimeInterval

    init(notificationCenter: NotificationCenter, terminationGrace: TimeInterval = CLIProcess.terminationGrace) {
        self.notificationCenter = notificationCenter
        self.terminationGrace = terminationGrace
        super.init()
        // Delivered synchronously on the posting (main) thread, so the
        // groups are stopped before the app exits.
        notificationCenter.addObserver(self, selector: #selector(applicationWillTerminate(_:)),
                                       name: NSApplication.willTerminateNotification, object: nil)
    }

    deinit {
        notificationCenter.removeObserver(self)
    }

    @objc private func applicationWillTerminate(_ notification: Notification) {
        terminateAll(grace: terminationGrace)
    }

    /// Tracks a launched child. Returns false once termination has begun;
    /// the caller then stops the child itself.
    func register(_ group: AgentProcessGroup) -> Bool {
        state.withLock {
            guard !$0.terminating else { return false }
            $0.groups[group.pid] = group
            return true
        }
    }

    func unregister(_ group: AgentProcessGroup) {
        state.withLock { _ = $0.groups.removeValue(forKey: group.pid) }
    }

    func terminateAll(grace: TimeInterval) {
        let live = state.withLock { state -> [AgentProcessGroup] in
            state.terminating = true
            return Array(state.groups.values)
        }
        AgentProcessGroup.stop(live, grace: grace)
    }
}

/// One invocation's cancellation request. Process shutdown stays on its owning worker.
final class CLIInvocationCancellation: Sendable {
    private let requested = OSAllocatedUnfairLock(initialState: false)
    var isRequested: Bool { requested.withLock { $0 } }
    func cancel() { requested.withLock { $0 = true } }
}

// MARK: - CLIProcess
//
// Runs the vendored (or configured) mlx-agent CLI with --json and returns the
// unwrapped `data` payload. Throws a classified BridgeError on any failure,
// mirroring mlx_workbench/bridge.py.

struct CLIProcess {
    private let cliRelative = "scripts/mlx-agent"
    private let defaultTimeout: TimeInterval = 300
    private let scoutTimeout: TimeInterval = 600
    static let maxOutputBytes = 8 * 1024 * 1024
    /// Wait between SIGTERM and SIGKILL when stopping an agent's group.
    static let terminationGrace: TimeInterval = 2

    private let registry: CLIProcessRegistry
    private let terminationGrace: TimeInterval
    private let worker: AgentWorker

    init(registry: CLIProcessRegistry = .shared, terminationGrace: TimeInterval = CLIProcess.terminationGrace,
         worker: AgentWorker = .shared) {
        self.registry = registry
        self.terminationGrace = terminationGrace
        self.worker = worker
    }

    /// Absolute path to the interpreter (env override → repo .venv → PATH).
    /// Process.executableURL requires an absolute path; a bare "python3"
    /// would throw at launch.
    private func pythonExecutable(agentPath: String) throws -> URL {
        let repoRoot = WorkbenchPython.repoRoot(agentPath: agentPath)
        guard let url = WorkbenchPython.preferredExecutable(repoRoot: repoRoot) else {
            throw BridgeError.skillUnavailable
        }
        return url
    }

    private static func normalizePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.hasPrefix("~") {
            return NSString(string: trimmed).expandingTildeInPath
        }
        return trimmed
    }

    private func expandedURL(_ path: String) -> URL {
        if path.hasPrefix("~") {
            let expanded = NSString(string: path).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        return URL(fileURLWithPath: path)
    }

    func cliScript(agentPath: String) throws -> URL {
        let normalizedPath = Self.normalizePath(agentPath)
        guard !normalizedPath.isEmpty else {
            throw BridgeError.agentNotConfigured
        }
        let root = expandedURL(normalizedPath)
        let script = root.appendingPathComponent("scripts/mlx-agent")
        var info = stat()
        guard lstat(script.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              FileManager.default.isReadableFile(atPath: script.path) else {
            throw BridgeError.agentNotFound
        }
        return script
    }

    func agentHealth(agentPath: String) -> (ok: Bool, path: String, cli: String, message: String) {
        let normalizedPath = Self.normalizePath(agentPath)
        guard !normalizedPath.isEmpty else {
            return (false, "", "", "No mlx-agent checkout configured.")
        }
        let root = expandedURL(normalizedPath)
        let script = root.appendingPathComponent("scripts/mlx-agent")
        var info = stat()
        guard lstat(script.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return (false, root.path, script.path, "scripts/mlx-agent is missing (init the vendor submodule?).")
        }
        guard FileManager.default.isReadableFile(atPath: script.path) else {
            return (false, root.path, script.path, "scripts/mlx-agent is not readable.")
        }
        return (true, root.path, script.path, "mlx-agent CLI ready.")
    }

    // MARK: - Execution

    /// Run one mlx-agent subcommand and return its unwrapped `data` payload.
    func run(agentPath: String, argv: [String], isScout: Bool = false,
             timeout: TimeInterval? = nil, cancellation: CLIInvocationCancellation? = nil,
             preserveEnvelope: Bool = false, useWorker: Bool = true,
             onChildLaunched: (() -> Void)? = nil) throws -> [String: Any] {
        if cancellation?.isRequested == true { throw CancellationError() }
        let script = try cliScript(agentPath: agentPath)
        let time = timeout ?? (isScout ? scoutTimeout : defaultTimeout)
        let deadline = ProcessInfo.processInfo.systemUptime + time
        let pythonURL = try pythonExecutable(agentPath: agentPath)

        var command = [pythonURL.path, script.path]
        command.append(contentsOf: argv.map { String($0) })
        if !command.contains("--json") {
            command.append("--json")
        }

        // The agent resolves sibling executables (e.g. mlx_lm.convert) via
        // PATH; put the running interpreter's directory first so a uv-tool
        // or Homebrew install of a different version cannot shadow it.
        // Forward only an explicit allowlist of safe environment variables
        // so PYTHONPATH / VIRTUAL_ENV / parent secrets cannot leak into .venv.
        let pythonDirectory = pythonURL.deletingLastPathComponent().path
        let environment = Self.agentEnvironment(pythonDirectory: pythonDirectory)

        #if DEBUG
        let capturesScan = argv.starts(with: ["convert", "scan"]) && Self.scanCaptureDirectory() != nil
        #else
        let capturesScan = false
        #endif

        let discoveryStart = LibraryRefreshTiming.enabled && argv.starts(with: ["convert", "scan"])
            ? DispatchTime.now().uptimeNanoseconds : nil
        if useWorker, !capturesScan, AgentWorker.handles(argv), onChildLaunched == nil,
           let reply = try worker.run(python: pythonURL, agentRoot: script.deletingLastPathComponent().deletingLastPathComponent(),
                argv: Array(command[2...]), environment: environment, deadline: deadline, cancellation: cancellation, registry: registry) {
            if cancellation?.isRequested == true { throw CancellationError() }
            if reply.stdout.count >= Self.maxOutputBytes { throw BridgeError.skillOutputTooLarge }
            LibraryRefreshTiming.commandFinished(since: discoveryStart)
            let stderrText = String(decoding: reply.stderr, as: UTF8.self)
            return try evaluateResponse(
                exitReason: .exit,
                exitStatus: Int32(reply.exitCode),
                stdoutData: reply.stdout,
                stderrText: stderrText,
                argv: argv,
                preserveEnvelope: preserveEnvelope
            )
        }

        if cancellation?.isRequested == true { throw CancellationError() }
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw BridgeError.skillTimeout }
        let process = Process()
        process.executableURL = pythonURL
        process.arguments = Array(command[1...])
        process.environment = environment

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let exited = DispatchSemaphore(value: 0)
        let drained = DispatchGroup()
        var launchError: Error?
        var stdoutCapture: (data: Data, tooLarge: Bool)?
        var stderrCapture: (data: Data, tooLarge: Bool)?

        // Pipe reads block until output or EOF. Give each stream its own
        // thread so a waiting CLI call cannot starve its readers on the
        // shared dispatch/cooperative pool, especially on small CI hosts.
        drained.enter()
        Thread.detachNewThread {
            stdoutCapture = Self.collect(handle: stdout.fileHandleForReading, cap: Self.maxOutputBytes)
            drained.leave()
        }
        drained.enter()
        Thread.detachNewThread {
            stderrCapture = Self.collect(handle: stderr.fileHandleForReading, cap: Self.maxOutputBytes)
            drained.leave()
        }

        process.terminationHandler = { _ in exited.signal() }

        #if DEBUG
        let captureStart = Date()
        #endif
        do {
            try process.run()
            onChildLaunched?()
        } catch {
            // No child was spawned; close both ends of the pipes so the
            // drain threads observe EOF and exit immediately.
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
            launchError = error
            exited.signal()
        }

        let group = launchError == nil ? AgentProcessGroup(pid: process.processIdentifier) : nil
        if let group, !registry.register(group) {
            AgentProcessGroup.stop([group], grace: terminationGrace)
            _ = exited.wait(timeout: .now() + 5)
            if drained.wait(timeout: .now() + 2) == .timedOut {
                try? stdout.fileHandleForReading.close()
                try? stderr.fileHandleForReading.close()
                _ = drained.wait(timeout: .now() + 3)
            }
            throw CancellationError()
        }
        defer { if let group { registry.unregister(group) } }

        var didExit = false
        func checkAbort() throws {
            let cancelled = cancellation?.isRequested == true
            guard cancelled || ProcessInfo.processInfo.systemUptime >= deadline else { return }
            if let group { AgentProcessGroup.stop([group], grace: terminationGrace) }
            if !didExit { _ = exited.wait(timeout: .now() + 5) }
            if drained.wait(timeout: .now() + 2) == .timedOut {
                try? stdout.fileHandleForReading.close()
                try? stderr.fileHandleForReading.close()
                _ = drained.wait(timeout: .now() + 3)
            }
            if cancelled { throw CancellationError() }
            throw BridgeError.skillTimeout
        }
        while exited.wait(timeout: .now() + 0.05) == .timedOut {
            try checkAbort()
        }
        didExit = true
        while drained.wait(timeout: .now() + 0.05) == .timedOut {
            try checkAbort()
        }
        if cancellation?.isRequested == true { throw CancellationError() }

        guard let stdoutCapture else { throw BridgeError.skillOutputTooLarge }
        guard let stderrCapture else { throw BridgeError.skillOutputTooLarge }
        let stdoutData = stdoutCapture.data
        let outputTooLarge = stdoutCapture.tooLarge
        let stderrData = stderrCapture.data

        #if DEBUG
        if launchError == nil, capturesScan {
            try? Self.captureScan(process: process, agentPath: agentPath, command: command,
                                  start: captureStart, stdout: stdoutCapture, stderr: stderrCapture)
        }
        #endif
        if launchError != nil {
            throw BridgeError.skillUnavailable
        }

        if outputTooLarge {
            throw BridgeError.skillOutputTooLarge
        }

        LibraryRefreshTiming.commandFinished(since: discoveryStart)
        let stderrText = String(decoding: stderrData, as: UTF8.self)
        return try evaluateResponse(
            exitReason: process.terminationReason,
            exitStatus: process.terminationStatus,
            stdoutData: stdoutData,
            stderrText: stderrText,
            argv: argv,
            preserveEnvelope: preserveEnvelope
        )
    }

    #if DEBUG
    private struct ScanCapture: Codable {
        let executable, cwd, agentPath: String
        let argv: [String]
        let pid: Int32
        let startUTC, endUTC: String
        let terminationStatus: Int32
        let terminationReason: String
        let stdoutBase64, stderrBase64: String
        let stdoutTruncated, stderrTruncated: Bool
    }

    private static func scanCaptureDirectory() -> URL? {
        guard let path = ProcessInfo.processInfo.environment["MLX_WORKBENCH_SCAN_CAPTURE_DIR"],
              path.hasPrefix("/") else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(), (info.st_mode & 0o077) == 0 else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private static func captureScan(process: Process, agentPath: String, command: [String], start: Date,
                                    stdout: (data: Data, tooLarge: Bool), stderr: (data: Data, tooLarge: Bool)) throws {
        guard let directory = scanCaptureDirectory() else { return }
        let formatter = ISO8601DateFormatter()
        let record = ScanCapture(executable: command[0], cwd: FileManager.default.currentDirectoryPath,
                                 agentPath: agentPath, argv: Array(command.dropFirst()), pid: process.processIdentifier,
                                 startUTC: formatter.string(from: start), endUTC: formatter.string(from: Date()),
                                 terminationStatus: process.terminationStatus,
                                 terminationReason: process.terminationReason == .exit ? "exit" : "uncaughtSignal",
                                 stdoutBase64: stdout.data.base64EncodedString(), stderrBase64: stderr.data.base64EncodedString(),
                                 stdoutTruncated: stdout.tooLarge, stderrTruncated: stderr.tooLarge)
        let target = directory.appendingPathComponent("scan-\(UUID().uuidString).json")
        try JSONStore<ScanCapture>(fileURL: target).replaceAll([record])
        guard chmod(target.path, 0o600) == 0 else { try? FileManager.default.removeItem(at: target); return }
    }
    #endif

    /// Drain a pipe until EOF with a hard byte cap so oversized output cannot
    /// balloon memory or hang the drain. Once `cap` bytes are buffered, keep
    /// draining into a discarded chunk until EOF so the child cannot deadlock
    /// on macOS's 64 KiB pipe buffer.
    private static func collect(handle: FileHandle, cap: Int) -> (Data, Bool) {
        defer { try? handle.close() }
        var data = Data()
        var tooLarge = false
        while true {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                break
            }
            if tooLarge {
                continue
            }
            let remaining = cap - data.count
            if chunk.count >= remaining {
                if remaining > 0 {
                    data.append(chunk.prefix(remaining))
                }
                tooLarge = true
            } else {
                data.append(chunk)
            }
        }
        return (data, tooLarge)
    }

    private static let allowedEnvKeys: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "SHELL",
        "LANG", "NO_COLOR",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
        "http_proxy", "https_proxy", "no_proxy", "all_proxy",
    ]
    private static let allowedEnvPrefixes: [String] = [
        "LC_", "XDG_", "HF_", "HUGGINGFACE_", "MLX_",
    ]
    private static let scrubbedEnvKeys: Set<String> = [
        "PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV",
    ]

    static func agentEnvironment(
        from source: [String: String] = ProcessInfo.processInfo.environment,
        pythonDirectory: String
    ) -> [String: String] {
        var environment: [String: String] = [:]
        for (key, value) in source {
            guard !scrubbedEnvKeys.contains(key) else { continue }
            if allowedEnvKeys.contains(key) || allowedEnvPrefixes.contains(where: { key.hasPrefix($0) }) {
                environment[key] = value
            }
        }
        let existingPath = environment["PATH"]
        let basePath = (existingPath?.isEmpty == false) ? existingPath! : "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = pythonDirectory + ":" + basePath
        return environment
    }

    private func evaluateResponse(
        exitReason: Process.TerminationReason,
        exitStatus: Int32,
        stdoutData: Data,
        stderrText: String,
        argv: [String],
        preserveEnvelope: Bool
    ) throws -> [String: Any] {
        let parsed = Self.extractEnvelope(from: stdoutData)
        if argv.starts(with: ["task", "list", "--active"]), stdoutData.isEmpty,
           exitReason == .exit, exitStatus == 2,
           stderrText.hasPrefix("usage: "),
           stderrText.split(whereSeparator: \.isNewline).last?.hasSuffix(": error: unrecognized arguments: --active") == true {
            var envelope = Self.unreadableEnvelope(stderr: stderrText, stdout: stdoutData, exitReason: exitReason, exitStatus: exitStatus)
            envelope["__mlx_cli_task_active_list_unsupported"] = true
            if preserveEnvelope { return envelope }
            return try unwrap(envelope)
        }

        if exitReason != .exit || exitStatus != 0 {
            if let parsed, (parsed["status"] as? String) == "error" {
                if preserveEnvelope { return parsed }
                return try unwrap(parsed)
            }
            if exitReason == .exit, exitStatus == 2,
               let parsed, (parsed["status"] as? String) == "ok",
               (parsed["data"] as? [String: Any])?["requires_confirmation"] as? Bool == true {
                if preserveEnvelope { return parsed }
                return try unwrap(parsed)
            }
            if parsed == nil, preserveEnvelope {
                return Self.unreadableEnvelope(stderr: stderrText, stdout: stdoutData, exitReason: exitReason, exitStatus: exitStatus)
            }
            throw Self.nonZeroExitError(
                exitReason: exitReason,
                exitStatus: exitStatus,
                stdoutData: stdoutData,
                stderrText: stderrText,
                parsedEnvelope: parsed
            )
        }

        let envelope = parsed ?? Self.unreadableEnvelope(stderr: stderrText, stdout: stdoutData, exitReason: exitReason, exitStatus: exitStatus)
        if preserveEnvelope { return envelope }
        return try unwrap(envelope)
    }

    static func extractEnvelope(from data: Data) -> [String: Any]? {
        guard !data.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var closingIndices: [Int] = []
        for index in lines.indices.reversed() {
            let trimmed = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("{") && trimmed.hasSuffix("}"),
               let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any],
               isEnvelopeObject(object) {
                return object
            }
            if trimmed.hasSuffix("}") {
                closingIndices.append(index)
            }
            if trimmed.hasPrefix("{"), !closingIndices.isEmpty {
                for end in closingIndices.prefix(8) where end > index {
                    let slice = lines[index...end].joined(separator: "\n")
                    if let object = try? JSONSerialization.jsonObject(with: Data(slice.utf8)) as? [String: Any],
                       isEnvelopeObject(object) {
                        return object
                    }
                }
            }
        }
        return nil
    }

    private static func isEnvelopeObject(_ object: [String: Any]) -> Bool {
        object["status"] is String || object["ok"] != nil || object["error"] != nil
    }

    private static let maxDiagnosticCharacters = 4096

    static func diagnosticDetail(stderr: String, stdout: Data) -> String {
        let trimmedStderr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw: String
        if !trimmedStderr.isEmpty {
            raw = trimmedStderr
        } else {
            raw = String(decoding: stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !raw.isEmpty else { return "" }
        let redacted = SecretRedaction.redact(raw)
        if redacted.count <= maxDiagnosticCharacters {
            return redacted
        }
        return String(redacted.suffix(maxDiagnosticCharacters))
    }

    static func nonZeroExitError(
        exitReason: Process.TerminationReason,
        exitStatus: Int32,
        stdoutData: Data,
        stderrText: String,
        parsedEnvelope: [String: Any]?
    ) -> BridgeError {
        let statusDescription = exitReason == .uncaughtSignal
            ? "terminated with signal \(exitStatus)"
            : "exited with status \(exitStatus)"
        if parsedEnvelope == nil {
            let detail = diagnosticDetail(stderr: stderrText, stdout: stdoutData)
            let message = detail.isEmpty ? "The agent \(statusDescription) without returning JSON." : detail
            return .remote(
                code: "skill_output_unreadable",
                message: message,
                remediation: "Run the same command by hand in the mlx-agent checkout to see the failure."
            )
        }
        let detail = diagnosticDetail(stderr: stderrText, stdout: Data())
        let message = detail.isEmpty ? "The agent \(statusDescription) unexpectedly." : detail
        return .remote(
            code: "skill_failed",
            message: message,
            remediation: "Inspect the agent output and retry."
        )
    }

    private static func unreadableEnvelope(
        stderr: String,
        stdout: Data,
        exitReason: Process.TerminationReason,
        exitStatus: Int32
    ) -> [String: Any] {
        let detail = diagnosticDetail(stderr: stderr, stdout: stdout)
        let message: String
        if !detail.isEmpty {
            message = detail
        } else if exitReason != .exit || exitStatus != 0 {
            let statusDescription = exitReason == .uncaughtSignal
                ? "terminated with signal \(exitStatus)"
                : "exited with status \(exitStatus)"
            message = "The agent \(statusDescription) without returning JSON."
        } else {
            message = "The agent did not return JSON."
        }
        return [
            "__mlx_cli_response_unreadable": true,
            "status": "error",
            "error": [
                "code": "skill_output_unreadable",
                "message": message,
                "remediation": "Run the same command by hand in the mlx-agent checkout to see the failure.",
            ],
        ]
    }

    private func parseEnvelope(_ data: Data, stderr: String) -> [String: Any] {
        Self.extractEnvelope(from: data) ?? Self.unreadableEnvelope(stderr: stderr, stdout: data, exitReason: .exit, exitStatus: 0)
    }

    private func unwrap(_ envelope: [String: Any]) throws -> [String: Any] {
        guard let status = envelope["status"] as? String else {
            throw BridgeError.skillOutputUnreadable
        }
        if status == "ok" {
            return (envelope["data"] as? [String: Any]) ?? [:]
        }
        if let error = envelope["error"] as? [String: Any] {
            let code = error["code"] as? String ?? "skill_failed"
            var message = error["message"] as? String ?? "The agent reported an error."
            if code == "model_already_served",
               let endpoints = Self.existingEndpoints(envelope["data"] as? [String: Any]) {
                message += " " + endpoints
            }
            throw BridgeError.remote(
                code: code,
                message: message,
                remediation: error["remediation"] as? String ?? "Inspect the agent output and retry."
            )
        }
        throw BridgeError.skillFailed
    }

    /// Names the loopback endpoints a duplicate-serving refusal reports. Entries outside the
    /// engine's endpoint contract are skipped, so no other address reaches the message.
    private static func existingEndpoints(_ data: [String: Any]?) -> String? {
        let runtimes: Set<String> = ["tasks", "mlx_lm", "mlx-vlm", "strata", "splash"]
        let states: Set<String> = ["ready", "starting", "unknown"]
        let prefix = "http://127.0.0.1:"
        let names = ((data?["existing_services"] as? [[String: Any]]) ?? []).prefix(4).compactMap { service -> String? in
            guard let origin = service["origin"] as? String, origin.hasPrefix(prefix),
                  let port = Int(origin.dropFirst(prefix.count)), (1...65535).contains(port),
                  origin == prefix + String(port),
                  let base = service["api_base"] as? String, base == origin + "/v1",
                  let runtime = service["runtime"] as? String, runtimes.contains(runtime),
                  let state = service["state"] as? String, states.contains(state),
                  let auth = service["auth_required"] as? Bool else { return nil }
            return "\(base) (\(runtime), \(state), \(auth ? "API key required" : "no API key"))"
        }
        guard !names.isEmpty else { return nil }
        return (names.count == 1 ? "Existing endpoint: " : "Existing endpoints: ") + names.joined(separator: "; ") + "."
    }
}
