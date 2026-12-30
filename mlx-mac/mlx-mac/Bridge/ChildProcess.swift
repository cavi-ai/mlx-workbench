import Darwin
import Foundation
import os

/// Launches one child in its own process group, drains its pipes and stops it.
/// Call `run` only from a blocking I/O worker.
enum ChildProcess {
    struct Command {
        enum Input { case inherit, null, pipe }

        let executable: URL
        let arguments: [String]
        let environment: [String: String]?
        let currentDirectory: URL?
        let input: Input
    }

    struct Spawned {
        let process: Process
        let group: AgentProcessGroup
        /// False when the registry is terminating; the caller then stops the group.
        let registered: Bool
        let stdout: FileHandle
        /// Nil when standard error is merged or discarded.
        let stderr: FileHandle?
        /// Nil unless the command asks for a piped input.
        let input: FileHandle?
        fileprivate let exited: DispatchSemaphore
    }

    enum Output {
        enum StandardError { case head(Int), tail(Int) }

        /// Keeps the first `limit` bytes of stdout and reads on to EOF.
        case capture(limit: Int, stopsAtLimit: Bool, standardError: StandardError)
        case lines(includeStandardError: Bool, onLine: @Sendable (String) -> Void)
    }

    struct Shutdown {
        /// Wait between SIGTERM and SIGKILL.
        let grace: TimeInterval
        /// The run ends only when the whole group is gone, not just the child.
        let waitsForGroup: Bool
        let stopsWhenSignalled: Bool
    }

    struct Result {
        let status: Int32
        let reason: Process.TerminationReason
        let pid: pid_t
        let stdout: Data
        let stderr: Data
        let stdoutTruncated: Bool
    }

    struct Interruption: Error {
        enum Reason { case cancelled, refused, signalled, timedOut, outputLimit }

        let reasons: Set<Reason>
        /// True when the child, its pipes or its group outlasted the shutdown wait.
        let incomplete: Bool
    }

    /// `mergesStandardError` nil discards standard error; false gives it its own pipe.
    static func spawn(_ command: Command, mergesStandardError: Bool?, registry: CLIProcessRegistry) throws -> Spawned {
        let process = Process()
        process.executableURL = command.executable
        process.arguments = command.arguments
        process.environment = command.environment
        if let directory = command.currentDirectory { process.currentDirectoryURL = directory }

        let stdout = Pipe()
        process.standardOutput = stdout
        var stderr: Pipe?
        switch mergesStandardError {
        case true?: process.standardError = stdout
        case false?:
            let pipe = Pipe()
            process.standardError = pipe
            stderr = pipe
        case nil: process.standardError = FileHandle.nullDevice
        }
        var input: Pipe?
        switch command.input {
        case .inherit: break
        case .null: process.standardInput = FileHandle.nullDevice
        case .pipe:
            let pipe = Pipe()
            process.standardInput = pipe
            input = pipe
        }

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            for pipe in [stdout, stderr, input].compactMap({ $0 }) {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
            throw error
        }
        let group = AgentProcessGroup(pid: process.processIdentifier)
        let registered = registry.register(group)
        // EOF arrives only once the parent's write ends are closed.
        try? stdout.fileHandleForWriting.close()
        try? stderr?.fileHandleForWriting.close()
        return Spawned(process: process, group: group, registered: registered, stdout: stdout.fileHandleForReading,
                       stderr: stderr?.fileHandleForReading, input: input?.fileHandleForWriting, exited: exited)
    }

    static func stop(_ group: AgentProcessGroup, grace: TimeInterval, registry: CLIProcessRegistry) {
        AgentProcessGroup.stop([group], grace: grace)
        registry.unregister(group)
    }

    /// `deadline` is a `ProcessInfo.systemUptime` value. The caller's token is read, never changed.
    static func run(_ command: Command, output: Output, deadline: TimeInterval?, shutdown: Shutdown,
                    cancellation: CLIInvocationCancellation?, registry: CLIProcessRegistry,
                    onLaunch: (() -> Void)? = nil) throws -> Result {
        let mergesStandardError: Bool? = switch output {
        case .capture: false
        case .lines(let includeStandardError, _): includeStandardError ? true : nil
        }
        let child = try spawn(command, mergesStandardError: mergesStandardError, registry: registry)
        let group = child.group
        defer { if !shutdown.waitsForGroup || !group.isAlive { registry.unregister(group) } }
        onLaunch?()

        let drained = DispatchGroup()
        var captured: Capture?
        var stopsAtLimit = false
        switch output {
        case .capture(let limit, let stops, let standardError):
            let capture = Capture(limit: limit, standardError: standardError)
            captured = capture
            stopsAtLimit = stops
            drain(child.stdout, in: drained, into: capture.appendOutput)
            if let stderr = child.stderr { drain(stderr, in: drained, into: capture.appendError) }
        case .lines(_, let onLine):
            drainLines(child.stdout, in: drained, onLine: onLine)
        }

        var didExit = false
        /// Waits at most one polling interval for the next condition still outstanding.
        func finished() -> Bool {
            if !didExit { didExit = child.exited.wait(timeout: .now() + pollInterval) == .success }
            guard didExit, drained.wait(timeout: .now() + pollInterval) == .success else { return false }
            guard shutdown.waitsForGroup, group.isAlive else { return true }
            Thread.sleep(forTimeInterval: pollInterval)
            return false
        }
        func wasSignalled() -> Bool {
            shutdown.stopsWhenSignalled && didExit && child.process.terminationReason == .uncaughtSignal
        }
        func interruption(_ reasons: Set<Interruption.Reason>, incomplete: Bool) -> Interruption {
            Interruption(reasons: captured?.isTruncated == true ? reasons.union([.outputLimit]) : reasons,
                         incomplete: incomplete)
        }

        while true {
            var reasons: Set<Interruption.Reason> = []
            if cancellation?.isRequested == true { reasons.insert(.cancelled) }
            if !child.registered { reasons.insert(.refused) }
            if wasSignalled() { reasons.insert(.signalled) }
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { reasons.insert(.timedOut) }
            if stopsAtLimit, captured?.isTruncated == true { reasons.insert(.outputLimit) }

            if !reasons.isEmpty {
                AgentProcessGroup.stop([group], grace: shutdown.grace)
                guard shutdown.waitsForGroup else {
                    if !didExit { _ = child.exited.wait(timeout: .now() + 5) }
                    if drained.wait(timeout: .now() + 2) == .timedOut {
                        try? child.stdout.close()
                        try? child.stderr?.close()
                        _ = drained.wait(timeout: .now() + 3)
                    }
                    throw interruption(reasons, incomplete: false)
                }
                let limit = ProcessInfo.processInfo.systemUptime + 5
                repeat {
                    if finished() { throw interruption(reasons, incomplete: false) }
                } while ProcessInfo.processInfo.systemUptime < limit
                throw interruption(reasons, incomplete: true)
            }
            if finished() { break }
        }
        if wasSignalled() { throw interruption([.signalled], incomplete: false) }

        let streams = captured?.streams
        return Result(status: child.process.terminationStatus, reason: child.process.terminationReason, pid: group.pid,
                      stdout: streams?.stdout ?? Data(), stderr: streams?.stderr ?? Data(),
                      stdoutTruncated: streams?.truncated ?? false)
    }

    private static let pollInterval: TimeInterval = 0.02

    /// Pipe reads block, so each stream has its own thread and cannot starve the shared pools.
    private static func drain(_ handle: FileHandle, in drained: DispatchGroup, into append: @escaping @Sendable (Data) -> Void) {
        drained.enter()
        Thread.detachNewThread {
            defer { try? handle.close(); drained.leave() }
            while let data = try? handle.read(upToCount: 64 * 1024), !data.isEmpty { append(data) }
        }
    }

    private static func drainLines(_ handle: FileHandle, in drained: DispatchGroup, onLine: @escaping @Sendable (String) -> Void) {
        drained.enter()
        Thread.detachNewThread {
            let buffer = LineBuffer(onLine: onLine)
            let descriptor = handle.fileDescriptor
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                if count > 0 {
                    buffer.append(Data(chunk[..<count]))
                } else if count == 0 || errno != EINTR {
                    break
                }
            }
            try? handle.close()
            buffer.finish()
            drained.leave()
        }
    }

    private final class Capture: Sendable {
        struct Streams {
            var stdout = Data(), stderr = Data()
            var truncated = false
        }
        private let state = OSAllocatedUnfairLock(initialState: Streams())
        private let limit: Int
        private let standardError: Output.StandardError

        init(limit: Int, standardError: Output.StandardError) {
            self.limit = limit
            self.standardError = standardError
        }

        var streams: Streams { state.withLock { $0 } }
        var isTruncated: Bool { state.withLock { $0.truncated } }

        @Sendable func appendOutput(_ data: Data) {
            state.withLock { [limit] state in
                let remaining = limit - state.stdout.count
                if data.count > remaining { state.truncated = true }
                state.stdout.append(data.prefix(remaining))
            }
        }

        @Sendable func appendError(_ data: Data) {
            state.withLock { [standardError] state in
                switch standardError {
                case .head(let limit):
                    state.stderr.append(data.prefix(max(0, limit - state.stderr.count)))
                case .tail(let limit):
                    state.stderr.append(data)
                    if state.stderr.count > limit { state.stderr.removeFirst(state.stderr.count - limit) }
                }
            }
        }
    }

    /// Used only by the reader. Bound partial lines as well as the UI log.
    private final class LineBuffer {
        private var pending = Data()
        private let onLine: @Sendable (String) -> Void

        init(onLine: @escaping @Sendable (String) -> Void) {
            self.onLine = onLine
        }

        func append(_ data: Data) {
            pending.append(data)
            while !pending.isEmpty {
                if let newline = pending.prefix(16 * 1024).firstIndex(of: 0x0A) {
                    emit(pending[..<newline])
                    pending.removeSubrange(...newline)
                } else if pending.count >= 16 * 1024 {
                    emit(pending.prefix(16 * 1024))
                    pending.removeFirst(16 * 1024)
                } else { break }
            }
        }

        func finish() {
            if !pending.isEmpty {
                emit(pending)
            }
            pending.removeAll()
        }

        private func emit(_ data: Data.SubSequence) {
            let line = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            onLine(line)
        }
    }
}
