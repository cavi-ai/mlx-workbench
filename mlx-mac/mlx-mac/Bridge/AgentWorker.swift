import Darwin
import Foundation
import os

final class AgentWorker: Sendable {
    static let shared = AgentWorker()

    struct Reply: Sendable {
        let exitCode: Int
        let stdout: Data
        let stderr: Data
    }

    private static let handledCommands: Set<[String]> = [
        ["serve", "status"],
        ["serve", "discover"],
        ["serve", "duplication-policy"],
        ["convert", "status"],
    ]

    private static let mutatingFlags: Set<String> = [
        "--confirm",
        "--clear",
        "--allow-model",
    ]

    static func handles(_ argv: [String]) -> Bool {
        guard argv.count >= 2 else { return false }
        let pair = Array(argv.prefix(2))
        guard handledCommands.contains(pair) else { return false }
        let trailing = argv.dropFirst(2)
        if trailing.contains(where: { arg in
            mutatingFlags.contains(arg) || mutatingFlags.contains(where: { arg.hasPrefix($0 + "=") })
        }) {
            return false
        }
        return true
    }

    /// Non-blocking bounded drain for worker stderr so noisy warnings can never
    /// fill macOS's 64 KiB pipe buffer, while retaining up to 4 KiB for diagnostics.
    private final class BoundedStderrDrain: Sendable {
        static let maxBytes = 4 * 1024

        private let storage = OSAllocatedUnfairLock(initialState: Data())
        private let done = DispatchGroup()

        init(handle: FileHandle) {
            let fd = handle.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
            done.enter()
            Thread.detachNewThread { [storage, done] in
                defer {
                    try? handle.close()
                    done.leave()
                }
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    var request = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&request, 1, 50)
                    if ready < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if ready == 0 { continue }
                    let count = Darwin.read(fd, &chunk, chunk.count)
                    if count < 0 {
                        if errno == EINTR || errno == EAGAIN { continue }
                        break
                    }
                    if count == 0 { break }
                    let bytes = Array(chunk[0..<count])
                    storage.withLock { data in
                        let remaining = Self.maxBytes - data.count
                        if remaining > 0 {
                            data.append(contentsOf: bytes[0..<min(bytes.count, remaining)])
                        }
                    }
                }
            }
        }

        func redactedSnapshot(waitTimeout: TimeInterval = 0.2) -> String {
            _ = done.wait(timeout: .now() + waitTimeout)
            let raw = storage.withLock { $0 }
            guard !raw.isEmpty else { return "" }
            return SecretRedaction.redact(String(decoding: raw, as: UTF8.self))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private struct Running: Sendable {
        let key: String
        let process: Process
        let input: FileHandle
        let output: FileHandle
        let stderrDrain: BoundedStderrDrain
        let group: AgentProcessGroup
        let registry: CLIProcessRegistry
        var buffer = Data()
    }

    private enum StartOutcome {
        case started(Running)
        case failed(stderr: String)
    }

    private struct State: Sendable {
        var running: Running?
        var unavailableUntil: [String: TimeInterval] = [:]
        var failureCounts: [String: Int] = [:]
        var lastStartupStderr: String?
    }

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.mlx.workbench", category: "AgentWorker")
    private static let replyTimeout: TimeInterval = 30
    private static let readyTimeout: TimeInterval = 15
    static let defaultInitialCooldown: TimeInterval = 15
    static let defaultMaxCooldown: TimeInterval = 60

    private let script: URL?
    private let initialCooldown: TimeInterval
    private let maxCooldown: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let invocation = DispatchSemaphore(value: 1)

    init(
        script: URL? = Bundle.main.url(forResource: "agent-worker", withExtension: "py"),
        initialCooldown: TimeInterval = AgentWorker.defaultInitialCooldown,
        maxCooldown: TimeInterval = AgentWorker.defaultMaxCooldown,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.script = script
        self.initialCooldown = initialCooldown
        self.maxCooldown = maxCooldown
        self.now = now
    }

    var processIdentifier: pid_t? {
        state.withLock { $0.running?.process.processIdentifier }
    }

    /// Bounded, redacted stderr captured from the most recent failed worker startup.
    var lastStartupStderr: String? {
        state.withLock { $0.lastStartupStderr }
    }

    private static func fileStamp(_ url: URL) -> String {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return "missing" }
        return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
    }

    private static func engineRevisionStamp(agentRoot: URL) -> String {
        let root = agentRoot.standardizedFileURL
        let cliScript = root.appendingPathComponent("scripts/mlx-agent")
        let cliPy = root.appendingPathComponent("src/mlx_agent/cli.py")
        let gitHead = root.appendingPathComponent(".git/HEAD")
        var parts = [fileStamp(cliScript), fileStamp(cliPy)]
        if let head = try? String(contentsOf: gitHead, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !head.isEmpty {
            parts.append(head)
        }
        return parts.joined(separator: "|")
    }

    func run(python: URL, agentRoot: URL, argv: [String], environment: [String: String],
             deadline: TimeInterval, cancellation: CLIInvocationCancellation?, registry: CLIProcessRegistry) throws -> Reply? {
        guard let script else { return nil }
        let cooldownKey = python.path + "\n" + agentRoot.standardizedFileURL.path
        let workerKey = cooldownKey + "\n" + Self.engineRevisionStamp(agentRoot: agentRoot)
        try acquire(deadline: deadline, cancellation: cancellation)
        defer { invocation.signal() }
        let currentTime = now()
        let coolingDown = state.withLock { state -> Bool in
            guard let retryAfter = state.unavailableUntil[cooldownKey] else { return false }
            return currentTime < retryAfter
        }
        guard !coolingDown else { return nil }
        if state.withLock({ $0.running?.key }) != workerKey { stopRunning() }
        if state.withLock({ $0.running == nil }) {
            switch try Self.start(script: script, python: python, agentRoot: agentRoot, key: workerKey,
                                  environment: environment, deadline: deadline, cancellation: cancellation, registry: registry) {
            case .started(let started):
                state.withLock { state in
                    state.running = started
                    state.unavailableUntil.removeValue(forKey: cooldownKey)
                    state.failureCounts.removeValue(forKey: cooldownKey)
                }
            case .failed(let startupStderr):
                let retryTime = now()
                state.withLock { state in
                    let failures = (state.failureCounts[cooldownKey] ?? 0) + 1
                    state.failureCounts[cooldownKey] = failures
                    let exponent = min(failures - 1, 10)
                    let delay = min(maxCooldown, initialCooldown * pow(2.0, Double(exponent)))
                    state.unavailableUntil[cooldownKey] = retryTime + delay
                    if !startupStderr.isEmpty {
                        state.lastStartupStderr = startupStderr
                    }
                }
                if !startupStderr.isEmpty {
                    Self.logger.warning("AgentWorker startup failed: \(startupStderr, privacy: .public)")
                }
                return nil
            }
        }
        do {
            guard var current = state.withLock({ $0.running }),
                  let request = try? JSONSerialization.data(withJSONObject: ["argv": argv]),
                  try Self.write(request + Data([0x0A]), to: current.input, deadline: deadline, cancellation: cancellation),
                  let line = try Self.readLine(current.output, buffer: &current.buffer,
                      deadline: min(deadline, ProcessInfo.processInfo.systemUptime + Self.replyTimeout), cancellation: cancellation),
                  let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let exitCode = reply["exit"] as? Int,
                  let stdout = reply["stdout"] as? String, let stderr = reply["stderr"] as? String else {
                stopRunning()
                return nil
            }
            try Self.check(deadline: deadline, cancellation: cancellation)
            let stdoutData = Data(stdout.utf8)
            if exitCode != 0 {
                let envelope = CLIProcess.extractEnvelope(from: stdoutData)
                let hasErrorEnvelope = (envelope?["status"] as? String) == "error" && (envelope?["error"] as? [String: Any]) != nil
                if !hasErrorEnvelope {
                    stopRunning()
                    throw CLIProcess.nonZeroExitError(
                        exitReason: .exit,
                        exitStatus: Int32(exitCode),
                        stdoutData: stdoutData,
                        stderrText: stderr,
                        parsedEnvelope: envelope
                    )
                }
            }
            state.withLock { $0.running = current }
            return Reply(exitCode: exitCode, stdout: stdoutData, stderr: Data(stderr.utf8))
        } catch {
            stopRunning()
            throw error
        }
    }

    func stop() {
        invocation.wait()
        defer { invocation.signal() }
        stopRunning()
    }

    private func acquire(deadline: TimeInterval, cancellation: CLIInvocationCancellation?) throws {
        while true {
            try Self.check(deadline: deadline, cancellation: cancellation)
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if invocation.wait(timeout: .now() + min(remaining, 0.05)) == .success {
                do { try Self.check(deadline: deadline, cancellation: cancellation) }
                catch { invocation.signal(); throw error }
                return
            }
        }
    }

    private static func check(deadline: TimeInterval, cancellation: CLIInvocationCancellation?) throws {
        if cancellation?.isRequested == true { throw CancellationError() }
        guard ProcessInfo.processInfo.systemUptime < deadline else { throw BridgeError.skillTimeout }
    }

    /// The invocation lease owns pipe I/O; the state lock only protects short snapshots.
    private func stopRunning() {
        let current = state.withLock { state -> Running? in
            defer { state.running = nil }
            return state.running
        }
        guard let current else { return }
        try? current.input.close()
        AgentProcessGroup.stop([current.group], grace: CLIProcess.terminationGrace)
        current.registry.unregister(current.group)
        try? current.output.close()
    }

    private static func start(script: URL, python: URL, agentRoot: URL, key: String,
                              environment: [String: String], deadline: TimeInterval,
                              cancellation: CLIInvocationCancellation?, registry: CLIProcessRegistry) throws -> StartOutcome {
        try check(deadline: deadline, cancellation: cancellation)
        var scriptInfo = stat()
        guard lstat(script.path, &scriptInfo) == 0, (scriptInfo.st_mode & S_IFMT) == S_IFREG else {
            return .failed(stderr: "Agent worker script is missing or not a regular file.")
        }
        let process = Process()
        process.executableURL = python
        process.arguments = [script.path, agentRoot.path]
        process.environment = environment
        let input = Pipe(), output = Pipe(), stderr = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = stderr
        do { try process.run() } catch { return .failed(stderr: "") }
        let stderrDrain = BoundedStderrDrain(handle: stderr.fileHandleForReading)
        let group = AgentProcessGroup(pid: process.processIdentifier)
        guard registry.register(group) else {
            try? input.fileHandleForWriting.close()
            AgentProcessGroup.stop([group], grace: CLIProcess.terminationGrace)
            try? output.fileHandleForReading.close()
            return .failed(stderr: "")
        }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let flags = fcntl(input.fileHandleForWriting.fileDescriptor, F_GETFL)
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        var started = Running(key: key, process: process, input: input.fileHandleForWriting,
                              output: output.fileHandleForReading, stderrDrain: stderrDrain,
                              group: group, registry: registry)
        var accepted = false
        var cleanedUp = false
        func cleanup() {
            guard !cleanedUp else { return }
            cleanedUp = true
            try? started.input.close()
            AgentProcessGroup.stop([group], grace: CLIProcess.terminationGrace)
            registry.unregister(group)
            try? started.output.close()
        }
        defer {
            if !accepted { cleanup() }
        }
        guard let line = try readLine(started.output, buffer: &started.buffer,
            deadline: min(deadline, ProcessInfo.processInfo.systemUptime + readyTimeout), cancellation: cancellation),
            (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["ready"] as? Bool == true else {
            cleanup()
            return .failed(stderr: stderrDrain.redactedSnapshot())
        }
        accepted = true
        return .started(started)
    }

    private static func write(_ data: Data, to handle: FileHandle, deadline: TimeInterval,
                              cancellation: CLIInvocationCancellation?) throws -> Bool {
        let descriptor = handle.fileDescriptor
        return try data.withUnsafeBytes { raw -> Bool in
            guard var pointer = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                try check(deadline: deadline, cancellation: cancellation)
                var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&request, 1, 50)
                if ready == 0 { continue }
                if ready < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                let written = Darwin.write(descriptor, pointer, remaining)
                if written < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    return false
                }
                if written == 0 { return false }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
            return true
        }
    }

    private static func readLine(_ handle: FileHandle, buffer: inout Data, deadline: TimeInterval,
                                 cancellation: CLIInvocationCancellation?) throws -> Data? {
        let descriptor = handle.fileDescriptor
        let limit = CLIProcess.maxOutputBytes * 4
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try check(deadline: deadline, cancellation: cancellation)
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                return line
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard buffer.count < limit else { return nil }
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&request, 1, Int32(max(0, min(remaining, 0.05)) * 1000))
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if ready == 0 { continue }
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}
