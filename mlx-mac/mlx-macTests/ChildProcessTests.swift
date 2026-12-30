import Darwin
import os
import XCTest
@testable import mlx_workbench

final class ChildProcessTests: XCTestCase {
    private let registry = CLIProcessRegistry(notificationCenter: NotificationCenter())
    private let shutdown = ChildProcess.Shutdown(grace: 0.2, waitsForGroup: true, stopsWhenSignalled: false)
    private let twoMiB = "head -c 2097152 /dev/zero"

    func testDeadlineStopsTheGroup() throws {
        let token = CLIInvocationCancellation()
        let started = Date()
        let (outcome, group) = try launch("sleep 30", deadline: 0.2, cancellation: token)

        let stopped = try XCTUnwrap(interruption(outcome))
        XCTAssertEqual(stopped.reasons, [.timedOut])
        XCTAssertFalse(stopped.incomplete)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertFalse(group.isAlive)
        XCTAssertFalse(token.isRequested)
    }

    func testOutputPastTheLimitStopsTheChild() throws {
        let (outcome, group) = try launch(twoMiB + "; sleep 30", output: .capture(limit: 64 * 1024, stopsAtLimit: true, standardError: .tail(1024)))

        XCTAssertEqual(try XCTUnwrap(interruption(outcome)).reasons, [.outputLimit])
        XCTAssertFalse(group.isAlive)
    }

    func testOutputPastTheLimitIsDrainedWhenTheChildMayFinish() throws {
        let (outcome, group) = try launch(twoMiB, output: .capture(limit: 64 * 1024, stopsAtLimit: false, standardError: .head(1024)))

        let result = try outcome.get()
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.stdoutTruncated)
        XCTAssertEqual(result.stdout.count, 64 * 1024)
        XCTAssertFalse(group.isAlive)
    }

    func testOutputOfExactlyTheLimitIsNotTruncated() throws {
        let (outcome, _) = try launch("printf 12345678", output: .capture(limit: 8, stopsAtLimit: true, standardError: .head(8)))

        let result = try outcome.get()
        XCTAssertEqual(result.stdout, Data("12345678".utf8))
        XCTAssertFalse(result.stdoutTruncated)
    }

    func testStandardErrorKeepsItsHeadOrItsTail() throws {
        let command = "printf 'first-last' >&2"
        let (head, _) = try launch(command, output: .capture(limit: 8, stopsAtLimit: true, standardError: .head(5)))
        let (tail, _) = try launch(command, output: .capture(limit: 8, stopsAtLimit: true, standardError: .tail(4)))

        XCTAssertEqual(try head.get().stderr, Data("first".utf8))
        XCTAssertEqual(try tail.get().stderr, Data("last".utf8))
    }

    func testCancellationStopsOnlyItsOwnRun() throws {
        let token = CLIInvocationCancellation(), other = CLIInvocationCancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { token.cancel() }
        let started = Date()
        let (outcome, group) = try launch("sleep 30", cancellation: token)

        XCTAssertEqual(try XCTUnwrap(interruption(outcome)).reasons, [.cancelled])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertFalse(group.isAlive)
        XCTAssertTrue(token.isRequested)

        let (next, _) = try launch("exit 0", cancellation: other)
        XCTAssertEqual(try next.get().status, 0)
        XCTAssertFalse(other.isRequested)
    }

    func testTerminatingRegistryRefusesTheChild() throws {
        registry.terminateAll(grace: 0)
        let token = CLIInvocationCancellation()
        let (outcome, group) = try launch("sleep 30", cancellation: token)

        XCTAssertEqual(try XCTUnwrap(interruption(outcome)).reasons, [.refused])
        XCTAssertFalse(group.isAlive)
        XCTAssertFalse(token.isRequested)
    }

    func testLinesPolicyDeliversEachLine() throws {
        let command = "printf 'a\\nb\\n'; printf 'c\\n' >&2"
        for (includeStandardError, expected) in [(true, ["a", "b", "c"]), (false, ["a", "b"])] {
            let lines = OSAllocatedUnfairLock(initialState: [String]())
            let (outcome, group) = try launch(command, output: .lines(includeStandardError: includeStandardError) { line in
                lines.withLock { $0.append(line) }
            })
            XCTAssertEqual(try outcome.get().status, 0)
            XCTAssertEqual(lines.withLock { $0 }, expected)
            XCTAssertFalse(group.isAlive)
        }
    }

    func testBackgroundGrandchildIsStoppedWithTheGroup() throws {
        let (outcome, group) = try launch("sleep 30 & echo done", deadline: 0.5)

        let stopped = try XCTUnwrap(interruption(outcome))
        XCTAssertEqual(stopped.reasons, [.timedOut])
        XCTAssertFalse(stopped.incomplete)
        XCTAssertFalse(group.isAlive)
    }

    func testSignalledChildInterruptsOnlyWhenAsked() throws {
        let stopping = ChildProcess.Shutdown(grace: 0.2, waitsForGroup: true, stopsWhenSignalled: true)
        let (stopped, _) = try launch("kill -KILL $$", shutdown: stopping)
        XCTAssertEqual(try XCTUnwrap(interruption(stopped)).reasons, [.signalled])

        let (finished, _) = try launch("kill -KILL $$")
        let result = try finished.get()
        XCTAssertEqual(result.reason, .uncaughtSignal)
        XCTAssertEqual(result.status, SIGKILL)
    }

    /// Runs a shell command and returns its outcome with the group the child led while it was alive.
    private func launch(_ script: String,
                        output: ChildProcess.Output = .capture(limit: 1024, stopsAtLimit: true, standardError: .head(1024)),
                        deadline: TimeInterval = 20, shutdown: ChildProcess.Shutdown? = nil,
                        cancellation: CLIInvocationCancellation? = nil) throws
        -> (Swift.Result<ChildProcess.Result, Error>, AgentProcessGroup) {
        let command = ChildProcess.Command(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                           environment: nil, currentDirectory: nil, input: .null)
        let earlier = childIdentifiers()
        var group: AgentProcessGroup?
        let outcome = Swift.Result {
            try ChildProcess.run(command, output: output, deadline: ProcessInfo.processInfo.systemUptime + deadline,
                                 shutdown: shutdown ?? self.shutdown, cancellation: cancellation, registry: registry,
                                 onLaunch: { group = self.childIdentifiers().subtracting(earlier).first.map(AgentProcessGroup.init(pid:)) })
        }
        let launched = try XCTUnwrap(group)
        addTeardownBlock { if launched.isAlive { launched.signal(SIGKILL) } }
        return (outcome, launched)
    }

    private func interruption(_ outcome: Swift.Result<ChildProcess.Result, Error>) -> ChildProcess.Interruption? {
        guard case .failure(let error) = outcome else { return nil }
        return error as? ChildProcess.Interruption
    }

    private func childIdentifiers() -> Set<pid_t> {
        var identifiers = [pid_t](repeating: 0, count: 1024)
        let count = proc_listchildpids(getpid(), &identifiers, Int32(identifiers.count * MemoryLayout<pid_t>.size))
        return Set(identifiers.prefix(max(0, Int(count))).filter { $0 > 0 })
    }
}
