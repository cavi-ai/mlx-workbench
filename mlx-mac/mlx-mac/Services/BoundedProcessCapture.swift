import Foundation

/// Structured command output. Call only from a blocking I/O worker.
/// `ChildProcess` owns the child through process exit and EOF.
enum BoundedProcessCapture {
    struct Output: Sendable {
        let stdout: String
        let stderr: String
        let status: Int32
    }

    enum Failure: LocalizedError {
        case timedOut, outputTooLarge, shutdownIncomplete
        var errorDescription: String? {
            switch self {
            case .timedOut: return "The command exceeded its time limit."
            case .outputTooLarge: return "The command returned too much output."
            case .shutdownIncomplete: return "Command shutdown did not finish."
            }
        }
    }

    static func runAsync(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> Output {
        let cancellation = CLIInvocationCancellation()
        return try await withTaskCancellationHandler {
            try await WorkbenchIO.perform { Result {
                try run(executable: executable, arguments: arguments, timeout: timeout, cancellation: cancellation)
            } }.get()
        } onCancel: { cancellation.cancel() }
    }

    static func run(executable: URL, arguments: [String], environment: [String: String]? = nil,
                    timeout: TimeInterval, outputLimit: Int = 8 * 1024 * 1024,
                    cancellation: CLIInvocationCancellation = CLIInvocationCancellation(),
                    registry: CLIProcessRegistry = .shared) throws -> Output {
        if cancellation.isRequested { throw CancellationError() }
        let command = ChildProcess.Command(executable: executable, arguments: arguments, environment: environment,
                                           currentDirectory: nil, input: .null)
        let result: ChildProcess.Result
        do {
            result = try ChildProcess.run(
                command,
                output: .capture(limit: max(0, outputLimit), stopsAtLimit: true, standardError: .tail(64 * 1024)),
                deadline: ProcessInfo.processInfo.systemUptime + timeout,
                shutdown: .init(grace: 0.2, waitsForGroup: true, stopsWhenSignalled: false),
                cancellation: cancellation, registry: registry)
        } catch let interruption as ChildProcess.Interruption {
            if interruption.reasons.contains(.refused) { cancellation.cancel() }
            if interruption.incomplete { throw Failure.shutdownIncomplete }
            if cancellation.isRequested { throw CancellationError() }
            throw interruption.reasons.contains(.outputLimit) ? Failure.outputTooLarge : Failure.timedOut
        }
        if cancellation.isRequested { throw CancellationError() }
        if result.stdoutTruncated { throw Failure.outputTooLarge }
        return Output(stdout: String(decoding: result.stdout, as: UTF8.self),
                      stderr: String(decoding: result.stderr, as: UTF8.self), status: result.status)
    }
}
