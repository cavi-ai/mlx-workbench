import Foundation
import XCTest

@testable import mlx_workbench

@MainActor
final class WatchCoordinatorTests: XCTestCase {
    func testWatchPersistsAnAlertBatchWithOneBackgroundWrite() async throws {
        let alertURL = temporaryURL("alerts.json"), stateURL = temporaryURL("state.json")
        try JSONStore<WatchAlert>(fileURL: alertURL).replaceAll([])
        try JSONStore<WatchState>(fileURL: stateURL).replaceAll([])
        let writes = ProbeCalls()
        let coordinator = WatchCoordinator(watchDiff: {
            ["a", "b", "c"].map { ["repo": "org/" + $0, "detail": "changed", "code": "files_changed"] }
        }, watchSnapshot: {}, fingerprint: { self.fingerprintA }, verifiedReports: { [] },
        alertStore: JSONStore(fileURL: alertURL, replaceItem: { old, new in
            XCTAssertFalse(Thread.isMainThread)
            _ = writes.next()
            _ = try FileManager.default.replaceItemAt(old, withItemAt: new)
        }), stateStore: JSONStore(fileURL: stateURL, replaceItem: { old, new in
            XCTAssertFalse(Thread.isMainThread)
            _ = try FileManager.default.replaceItemAt(old, withItemAt: new)
        }))
        await coordinator.checkNow()
        await coordinator.checkNow()
        XCTAssertEqual(writes.total, 1)
        XCTAssertEqual(Set(coordinator.alerts.map(\.modelKey)), ["org/a", "org/b", "org/c"])
        XCTAssertEqual(try JSONStore<WatchAlert>(fileURL: alertURL).load().count, 3)
    }

    private final class ProbeCalls: @unchecked Sendable {
        let lock = NSLock()
        var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
        var total: Int { lock.withLock { count } }
    }

    func testFailedAlertBatchIsRetriedWithoutPublishingOrNotifyingUnsavedAlerts() async throws {
        let url = temporaryURL("alerts.json")
        try JSONStore<WatchAlert>(fileURL: url).replaceAll([])
        let writes = ProbeCalls(), notifications = Notifier()
        let coordinator = WatchCoordinator(watchDiff: { [["repo": "org/a", "detail": "changed"]] },
            watchSnapshot: {}, fingerprint: { self.fingerprintA }, verifiedReports: { [] },
            alertStore: JSONStore(fileURL: url, replaceItem: { old, new in
                if writes.next() == 1 { throw NSError(domain: "WatchWrite", code: 1) }
                _ = try FileManager.default.replaceItemAt(old, withItemAt: new)
            }), stateStore: JSONStore(fileURL: temporaryURL("state.json")), notify: { notifications.record($0) })
        await coordinator.checkNow()
        await coordinator.checkNow()
        XCTAssertTrue(coordinator.alerts.isEmpty)
        XCTAssertTrue(notifications.alerts.isEmpty)
        XCTAssertNotNil(coordinator.persistenceError)
        XCTAssertTrue(try JSONStore<WatchAlert>(fileURL: url).load().isEmpty)
        await coordinator.checkNow()
        await coordinator.checkNow()
        XCTAssertEqual(coordinator.alerts.count, 1)
        XCTAssertEqual(notifications.alerts.count, 1)
        XCTAssertEqual(writes.total, 2)
        XCTAssertNil(coordinator.persistenceError)
    }

    func testQueuedSnoozeAndMutePreserveBothSavedChanges() async throws {
        let url = temporaryURL("alerts.json")
        let coordinator = makeCoordinator(alertStoreURL: url, snapshot: {}, diff: { [["repo": "org/a", "detail": "changed"]] })
        await coordinator.checkNow()
        await coordinator.checkNow()
        let id = try XCTUnwrap(coordinator.alerts.first?.id)
        let snooze = coordinator.snooze(id), mute = coordinator.mute(id)
        let snoozed = await snooze.value, muted = await mute.value
        XCTAssertTrue(snoozed)
        XCTAssertTrue(muted)
        let saved = try XCTUnwrap(JSONStore<WatchAlert>(fileURL: url).load().first)
        XCTAssertTrue(saved.muted)
        XCTAssertNotNil(saved.snoozedUntil)
        XCTAssertEqual(coordinator.alerts.first, saved)
    }

    func testConcurrentVersionRequestsShareOneProbeIncludingUnavailableResults() async {
        let calls = ProbeCalls()
        let probe = EnvironmentVersionProbe { _ in
            XCTAssertFalse(Thread.isMainThread)
            _ = calls.next()
            usleep(100_000)
            return nil
        }
        await withTaskGroup(of: String?.self) { group in
            for _ in 0..<20 { group.addTask { await probe.value() } }
            for await value in group { XCTAssertNil(value) }
        }
        let cached = await probe.value()
        XCTAssertNil(cached)
        XCTAssertEqual(calls.total, 1)
    }

    func testInvalidatedVersionProbeCannotReplaceTheNewRuntimeVersion() async {
        let entered = expectation(description: "Old probe started")
        let release = DispatchSemaphore(value: 0), calls = ProbeCalls()
        let probe = EnvironmentVersionProbe { _ in
            if calls.next() == 1 {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return "old"
            }
            return "new"
        }
        let old = Task { await probe.value() }
        await fulfillment(of: [entered], timeout: 5)
        probe.invalidate()
        let fresh = await probe.value()
        XCTAssertEqual(fresh, "new")
        release.signal()
        let late = await old.value
        XCTAssertEqual(late, "new")
        XCTAssertEqual(probe.valueIfProbed ?? nil, "new")
        XCTAssertEqual(calls.total, 2)
    }

    func testSeededVersionProbeReusesRuntimeVersionWithoutSpawningProbe() async throws {
        let calls = ProbeCalls()
        let probe = EnvironmentVersionProbe { _ in
            _ = calls.next()
            return "0.99.9"
        }
        probe.seed("0.25.1")
        XCTAssertTrue(probe.isProbed)
        XCTAssertEqual(probe.valueIfProbed ?? nil, "0.25.1")
        let seededValue = await probe.value()
        XCTAssertEqual(seededValue, "0.25.1")
        XCTAssertEqual(calls.total, 0, "Seeded version must avoid running a second probe")

        probe.invalidate()
        let freshValue = await probe.value()
        XCTAssertEqual(freshValue, "0.99.9")
        XCTAssertEqual(calls.total, 1)

        WatchCoordinator.invalidateEnvironmentProbe(prewarm: false)
        defer { WatchCoordinator.invalidateEnvironmentProbe(prewarm: false) }

        let payload = Data(#"""
        {
          "modules": {"torch": true, "transformers": true, "gguf": true, "accelerate": true},
          "executables": {"mlx_lm.convert": true, "mlx_lm.server": true},
          "mlx_lm_version": "0.26.0"
        }
        """#.utf8)
        let parsed = try XCTUnwrap(AppHost.parseCoalescedRuntimeProbe(payload, python: URL(fileURLWithPath: "/usr/bin/python3")))
        XCTAssertTrue(parsed.report.ok)
        XCTAssertEqual(parsed.mlxLMVersion, "0.26.0")

        WatchCoordinator.seedEnvironmentProbe(parsed.mlxLMVersion)
        XCTAssertTrue(WatchCoordinator.hasProbedEnvironmentVersion)
        XCTAssertEqual(WatchCoordinator.probeMLXLVersion(), "0.26.0")
        WatchCoordinator.prewarmEnvironmentProbe()
        XCTAssertEqual(WatchCoordinator.probeMLXLVersion(), "0.26.0")
    }

    private let now = Date(timeIntervalSinceReferenceDate: 1_000_000_000)
    private let fingerprintA = EnvironmentFingerprint(macOSVersion: "26.5", chip: "M4", mlxLMVersion: "0.24.0")
    private let fingerprintB = EnvironmentFingerprint(macOSVersion: "26.6", chip: "M4", mlxLMVersion: "0.24.0")

    // MARK: - Alert lifecycle

    func testAlertActiveRespectsSnoozeMuteDismiss() {
        var alert = makeAlert()
        XCTAssertTrue(alert.isActive(at: now))

        alert.snoozedUntil = now.addingTimeInterval(3600)
        XCTAssertFalse(alert.isActive(at: now))
        XCTAssertTrue(alert.isActive(at: now.addingTimeInterval(7200)))

        alert.snoozedUntil = nil
        alert.muted = true
        XCTAssertFalse(alert.isActive(at: now.addingTimeInterval(7200)))

        alert.muted = false
        alert.dismissedAt = now
        XCTAssertFalse(alert.isActive(at: now.addingTimeInterval(7200)))
    }

    // MARK: - Upstream watch

    func testFirstCheckEstablishesBaselineWithoutAlerting() async {
        let calls = CallRecorder()
        let coordinator = makeCoordinator(
            snapshot: { await calls.record("snapshot") },
            diff: { await calls.record("diff"); return [] }
        )

        await coordinator.checkNow()

        XCTAssertEqual(calls.values, ["snapshot"])
        XCTAssertTrue(coordinator.alerts.isEmpty)

        await coordinator.checkNow()
        XCTAssertEqual(calls.values, ["snapshot", "diff"])
    }

    func testUpstreamFindingsBecomeAlerts() async {
        let coordinator = makeCoordinator(
            snapshot: {},
            diff: { [["repo": "mlx-community/qwen3-8b", "detail": "3 files changed", "code": "files_changed"]] }
        )
        await coordinator.checkNow()  // baseline
        await coordinator.checkNow()  // diff

        XCTAssertEqual(coordinator.alerts.count, 1)
        XCTAssertEqual(coordinator.alerts.first?.kind, .upstreamChange)
        XCTAssertEqual(coordinator.alerts.first?.route, "convert")
        XCTAssertTrue(coordinator.alerts.first?.title.contains("qwen3-8b") == true)
    }

    func testUpstreamAlertsKeepTheFindingCodeAndDropUnknownAccessChanges() async {
        let coordinator = makeCoordinator(
            snapshot: {},
            diff: { [
                ["repo": "mlx-community/qwen3-8b-4bit", "detail": "new tracked repository matching an owned model", "code": "new_quant_of_owned"],
                ["repo": "mlx-community/tts", "detail": "gated changed from public to unknown", "code": "gated_changed"],
            ] }
        )
        await coordinator.checkNow()
        await coordinator.checkNow()
        XCTAssertEqual(coordinator.alerts.map(\.code), ["new_quant_of_owned"])
        XCTAssertEqual(coordinator.alerts.first?.detail, "new tracked repository matching an owned model")
        XCTAssertFalse(coordinator.alerts.first?.body.contains("Re-sync") ?? true)
    }

    /// Every upstream alert carries the action that resolves it; raw finding codes never reach the user.
    func testAlertPresentationOffersAnActionPerFinding() {
        func alert(_ code: String?, _ detail: String?, body: String = "b", repo: String = "org/model") -> WatchAlert {
            var value = WatchAlert(id: UUID(), kind: .upstreamChange, fingerprint: "f", modelKey: repo, title: "t", body: body,
                                   route: "convert", createdAt: now, snoozedUntil: nil, muted: false, dismissedAt: nil)
            value.code = code
            value.detail = detail
            return value
        }
        let fresh = WatchAlertPresentation(alert: alert("new_quant_of_owned", "new tracked repository matching an owned model"))
        XCTAssertEqual(fresh.title, "New related upload: org/model")
        XCTAssertEqual(fresh.primary, WatchAlertPresentation.Action(title: "Add from Hugging Face", kind: .addFromHuggingFace(repo: "org/model")))

        let updated = WatchAlertPresentation(alert: alert("updated_tracked_repo", "weight bytes changed from 1000 to 2000"))
        XCTAssertEqual(updated.primary?.kind, .reviewModelUpdate(repo: "org/model"))
        XCTAssertEqual(updated.primary?.title, "Review update")

        let missing = WatchAlertPresentation(alert: alert("owned_missing", "previously owned via lmstudio; no longer present"))
        XCTAssertEqual(missing.title, "org/model is no longer on this Mac")
        XCTAssertTrue(missing.message.contains("LM Studio"))
        XCTAssertEqual(missing.primary?.title, "Download again")
        XCTAssertEqual(missing.muteTitle, "Stop watching")

        let gated = WatchAlertPresentation(alert: alert("gated_changed", "gated changed from False to manual"))
        XCTAssertEqual(gated.primary?.kind, .openOnHuggingFace(repo: "org/model"))

        let legacy = WatchAlertPresentation(alert: alert(nil, nil, body: "[owned_missing] previously owned via lmstudio; no longer present. Re-sync via Prepare when ready."))
        XCTAssertEqual(legacy.primary?.title, "Download again")
        XCTAssertFalse(legacy.message.contains("["))

        let drift = WatchAlert(id: UUID(), kind: .environmentDrift, fingerprint: "e", modelKey: "environment", title: "Runtime environment changed",
                               body: "2 verified model(s) were verified under a previous macOS/MLX.", route: "models", createdAt: now,
                               snoozedUntil: nil, muted: false, dismissedAt: nil)
        XCTAssertEqual(WatchAlertPresentation(alert: drift).primary?.kind, .reverify)
    }

    func testLegacyUnknownAccessAlertsAreNotActive() {
        var legacy = makeAlert()
        legacy = WatchAlert(id: legacy.id, kind: .upstreamChange, fingerprint: "g", modelKey: "org/tts", title: "t",
                            body: "[gated_changed] gated changed from public to unknown. Re-sync via Prepare when ready.",
                            route: "convert", createdAt: now, snoozedUntil: nil, muted: false, dismissedAt: nil)
        XCTAssertFalse(legacy.isActive(at: now))
    }

    func testUpstreamAlertsDedupeByFingerprint() async {
        let finding = ["repo": "mlx-community/qwen3-8b", "detail": "3 files changed"]
        let coordinator = makeCoordinator(snapshot: {}, diff: { [finding] })
        await coordinator.checkNow()
        await coordinator.checkNow()
        await coordinator.checkNow()

        XCTAssertEqual(coordinator.alerts.count, 1)
    }

    func testUnavailableScopedWatchIsVisibleAndDoesNotEstablishBaseline() async {
        let coordinator = makeCoordinator(snapshot: {
            throw BridgeError.remote(code: "engine_update_required", message: "Update the engine for contained Watch checks.", remediation: "Open Health.")
        }, diff: { [] })
        await coordinator.checkNow()
        XCTAssertTrue(coordinator.alerts.isEmpty)
        XCTAssertTrue(coordinator.upstreamIssue?.contains("contained Watch") == true)
        coordinator.configureUpstream(watchDiff: { [] }, watchSnapshot: {})
        await coordinator.checkNow()
        XCTAssertNil(coordinator.upstreamIssue)
    }

    func testFailedInitialSnapshotDoesNotRecordSuccessfulCheck() async {
        struct Offline: Error {}
        let coordinator = makeCoordinator(snapshot: { throw Offline() }, diff: { [] })
        await coordinator.checkNow()
        XCTAssertNil(coordinator.lastUpstreamSuccessAt)
        XCTAssertTrue(coordinator.upstreamCheckFailed)
        XCTAssertTrue(coordinator.alerts.isEmpty)
    }

    func testFailedDiffPreservesLastSuccessAndAlertsAcrossRestart() async throws {
        struct Offline: Error {}
        let alerts = temporaryURL("alerts.json"), state = temporaryURL("state.json")
        let coordinator = WatchCoordinator(watchDiff: { [["repo": "org/model", "detail": "changed"]] },
            watchSnapshot: {}, fingerprint: { self.fingerprintA }, verifiedReports: { [] },
            alertStore: JSONStore(fileURL: alerts), stateStore: JSONStore(fileURL: state), now: { self.now })
        await coordinator.checkNow()
        await coordinator.checkNow()
        XCTAssertEqual(coordinator.alerts.count, 1)
        coordinator.configureUpstream(watchDiff: { throw Offline() }, watchSnapshot: {})
        await coordinator.checkNow()
        XCTAssertEqual(coordinator.lastUpstreamSuccessAt, now)
        XCTAssertTrue(coordinator.upstreamCheckFailed)
        let restarted = WatchCoordinator(watchDiff: { [] }, watchSnapshot: {}, fingerprint: { self.fingerprintA },
            verifiedReports: { [] }, alertStore: JSONStore(fileURL: alerts), stateStore: JSONStore(fileURL: state), now: { self.now })
        await restarted.waitForHistory()
        XCTAssertEqual(restarted.lastUpstreamSuccessAt, now)
        XCTAssertTrue(restarted.upstreamCheckFailed)
        XCTAssertEqual(restarted.alerts.count, 1)
        await restarted.checkNow()
        XCTAssertFalse(restarted.upstreamCheckFailed)
        XCTAssertEqual(restarted.lastUpstreamSuccessAt, now)
    }

    func testLegacyWatchStateDoesNotImplyUpstreamSuccess() throws {
        let data = Data("{\"lastCheckedAt\":1000,\"baselineEstablished\":true}".utf8)
        let state = try JSONDecoder().decode(WatchState.self, from: data)
        XCTAssertNotNil(state.lastCheckedAt)
        XCTAssertNil(state.lastUpstreamSuccessAt)
        XCTAssertNil(state.lastUpstreamAttemptFailed)
    }

    func testMonitoringRetriesFailedSnapshotAndRecovers() async throws {
        struct Offline: Error {}
        let calls = ProbeCalls()
        let coordinator = WatchCoordinator(watchDiff: { [] }, watchSnapshot: {
            if calls.next() == 1 { throw Offline() }
        }, fingerprint: { self.fingerprintA }, verifiedReports: { [] },
            alertStore: JSONStore(fileURL: temporaryURL("alerts.json")),
            stateStore: JSONStore(fileURL: temporaryURL("state.json")))
        coordinator.startMonitoring(intervalNanoseconds: 100_000_000)
        defer { coordinator.stopMonitoring() }
        for _ in 0..<40 where coordinator.lastUpstreamSuccessAt == nil {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertNotNil(coordinator.lastUpstreamSuccessAt)
        XCTAssertFalse(coordinator.upstreamCheckFailed)
        XCTAssertGreaterThanOrEqual(calls.total, 2)
    }

    func testReconfiguredUpstreamDiscardsInFlightResult() async {
        let entered = expectation(description: "old check started")
        let release = AsyncWatchGate()
        let coordinator = makeCoordinator(snapshot: {
            entered.fulfill()
            await release.wait()
        }, diff: { [] })
        let check = Task { await coordinator.checkNow() }
        await fulfillment(of: [entered], timeout: 5)
        coordinator.configureUpstream(watchDiff: { [] }, watchSnapshot: {})
        await release.open()
        await check.value
        XCTAssertNil(coordinator.lastUpstreamSuccessAt)
        await coordinator.checkNow()
        XCTAssertNotNil(coordinator.lastUpstreamSuccessAt)
    }

    func testOfflineDiffStaysSilent() async {
        struct Offline: Error {}
        let coordinator = makeCoordinator(
            snapshot: {},
            diff: { throw Offline() }
        )
        await coordinator.checkNow()
        await coordinator.checkNow()  // diff throws

        XCTAssertTrue(coordinator.alerts.isEmpty)
        XCTAssertNil(coordinator.lastError)
        XCTAssertNotNil(coordinator.lastCheckedAt)
    }

    // MARK: - Environment drift

    func testEnvironmentChangeAlertsWhenVerifiedEvidenceIsStale() async {
        let notifier = Notifier()
        var current = fingerprintA
        let coordinator = makeCoordinator(
            snapshot: {},
            diff: { [] },
            fingerprint: { current },
            reports: [self.makeReport(path: "/Models/q4", fingerprint: self.fingerprintA.description)],
            notify: { notifier.record($0) }
        )
        await coordinator.checkNow()  // records fingerprintA
        XCTAssertTrue(coordinator.alerts.isEmpty)

        current = fingerprintB
        await coordinator.checkNow()

        XCTAssertEqual(coordinator.alerts.count, 1)
        XCTAssertEqual(coordinator.alerts.first?.kind, .environmentDrift)
        XCTAssertTrue(coordinator.alerts.first?.body.contains("1 verified model") == true)
        XCTAssertEqual(notifier.alerts.count, 1)
    }

    func testEnvironmentChangeWithoutStaleEvidenceStaysQuiet() async {
        var current = fingerprintA
        let coordinator = makeCoordinator(
            snapshot: {},
            diff: { [] },
            fingerprint: { current },
            reports: [self.makeReport(path: "/Models/q4", fingerprint: nil)]  // pre-fingerprint evidence
        )
        await coordinator.checkNow()
        current = fingerprintB
        await coordinator.checkNow()

        XCTAssertTrue(coordinator.alerts.isEmpty)
    }

    func testDriftActionReverifiesStaleModelsAndDismisses() async throws {
        let reverified = PathRecorder()
        var current = fingerprintA
        let coordinator = makeCoordinator(
            snapshot: {},
            diff: { [] },
            fingerprint: { current },
            reports: [
                self.makeReport(path: "/Models/stale", fingerprint: self.fingerprintA.description),
                self.makeReport(path: "/Models/current", fingerprint: self.fingerprintB.description),
            ]
        )
        coordinator.reverify = { reverified.record($0) }
        await coordinator.checkNow()
        current = fingerprintB
        await coordinator.checkNow()
        let alert = try XCTUnwrap(coordinator.alerts.first)

        await coordinator.act(on: alert.id).value

        XCTAssertEqual(reverified.paths, [["/Models/stale"]])
        XCTAssertTrue(coordinator.activeAlerts.isEmpty)
    }

    func testSnoozeAndMutePersist() async throws {
        let alertStoreURL = temporaryURL("alerts.json")
        let coordinator = makeCoordinator(
            alertStoreURL: alertStoreURL,
            snapshot: {},
            diff: { [["repo": "mlx-community/qwen3-8b", "detail": "changed"]] }
        )
        await coordinator.checkNow()
        await coordinator.checkNow()
        let alert = try XCTUnwrap(coordinator.alerts.first)

        await coordinator.snooze(alert.id).value
        XCTAssertTrue(coordinator.activeAlerts.isEmpty)

        let reloaded = makeCoordinator(alertStoreURL: alertStoreURL, snapshot: {}, diff: { [] })
        await reloaded.waitForHistory()
        XCTAssertEqual(reloaded.alerts.count, 1)
        XCTAssertTrue(reloaded.activeAlerts.isEmpty)
    }

    // MARK: - Helpers

    private func makeCoordinator(
        alertStoreURL: URL? = nil,
        snapshot: @escaping @Sendable () async throws -> Void,
        diff: @escaping @Sendable () async throws -> [[String: Any]],
        fingerprint: @escaping () -> EnvironmentFingerprint? = { nil },
        reports: [VerificationReport] = [],
        notify: @escaping (WatchAlert) -> Void = { _ in }
    ) -> WatchCoordinator {
        WatchCoordinator(
            watchDiff: diff,
            watchSnapshot: snapshot,
            fingerprint: { fingerprint() ?? self.fingerprintA },
            verifiedReports: { reports },
            alertStore: JSONStore<WatchAlert>(fileURL: alertStoreURL ?? temporaryURL("alerts.json")),
            stateStore: JSONStore<WatchState>(fileURL: temporaryURL("state.json")),
            notify: notify,
            now: { self.now }
        )
    }

    private func makeAlert() -> WatchAlert {
        WatchAlert(
            id: UUID(), kind: .upstreamChange, fingerprint: "f",
            modelKey: "m", title: "t", body: "b", route: "convert",
            createdAt: now, snoozedUntil: nil, muted: false, dismissedAt: nil
        )
    }

    private func makeReport(path: String, fingerprint: String?) -> VerificationReport {
        VerificationReport(
            id: UUID(), modelPath: path, modelSignature: "sig", workflowRecordID: nil,
            suiteVersion: 1, canaries: [], tokensPerSecond: nil, timeToFirstTokenSeconds: nil,
            metricsEstimated: false, startedAt: now, finishedAt: now,
            outcome: .passed, environmentFingerprint: fingerprint
        )
    }

    private nonisolated func temporaryURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mlx-workbench-watch-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }
}

private final class CallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
    func record(_ value: String) {
        lock.lock()
        recorded.append(value)
        lock.unlock()
    }
}

private final class Notifier: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [WatchAlert] = []
    var alerts: [WatchAlert] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
    func record(_ alert: WatchAlert) {
        lock.lock()
        recorded.append(alert)
        lock.unlock()
    }
}

private final class PathRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[String]] = []
    var paths: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
    func record(_ value: [String]) {
        lock.lock()
        recorded.append(value)
        lock.unlock()
    }
}

private actor AsyncWatchGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func open() { continuation?.resume(); continuation = nil }
}
