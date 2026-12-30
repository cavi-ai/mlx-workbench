import CryptoKit
import Darwin
import Foundation
import XCTest

@testable import mlx_workbench

/// Installed-build updates from GitHub releases: feed decoding, channel
/// decisions, digest and signature verification, and the coordinator flow
/// through an injected installer (no network, disk images or bundle swaps).
final class ReleaseUpdaterTests: XCTestCase {
    private let release040 = InstalledBuild(version: "0.4.0", commit: "63a02a61d1e7", channel: "release")

    // MARK: - Feed

    func testDecodesGitHubReleaseJSON() throws {
        let entry = try JSONDecoder().decode(ReleaseEntry.self, from: Data(Self.releaseJSON.utf8))
        XCTAssertEqual(entry.tagName, "v0.5.0")
        XCTAssertFalse(entry.prerelease)
        XCTAssertEqual(entry.assets.first?.name, "mlx-workbench-0.5.0.dmg")
        XCTAssertEqual(entry.assets.first?.digest, "sha256:" + String(repeating: "a", count: 64))
        XCTAssertEqual(
            entry.assets.first?.downloadURL.absoluteString,
            "https://github.com/cavi-ai/mlx-workbench/releases/download/v0.5.0/mlx-workbench-0.5.0.dmg"
        )
    }

    func testEndpointsPerChannel() {
        XCTAssertEqual(
            ReleaseFeed.endpoint(for: .official).absoluteString,
            "https://api.github.com/repos/cavi-ai/mlx-workbench/releases/latest"
        )
        XCTAssertEqual(
            ReleaseFeed.endpoint(for: .beta).absoluteString,
            "https://api.github.com/repos/cavi-ai/mlx-workbench/releases/tags/nightly"
        )
    }

    func testVersionOrdering() {
        XCTAssertTrue(ReleaseFeed.isNewer("v0.5.0", than: "0.4.0"))
        XCTAssertTrue(ReleaseFeed.isNewer("v0.4.10", than: "0.4.9"))
        XCTAssertTrue(ReleaseFeed.isNewer("v1.0", than: "0.9.9"))
        XCTAssertFalse(ReleaseFeed.isNewer("v0.4.0", than: "0.4.0"))
        XCTAssertFalse(ReleaseFeed.isNewer("v0.3.9", than: "0.4.0"))
        XCTAssertFalse(ReleaseFeed.isNewer("nightly", than: "0.4.0"))
        XCTAssertFalse(ReleaseFeed.isNewer("v0.5.0", than: ""))
    }

    func testNightlyCommitComesFromTheAssetName() {
        XCTAssertEqual(ReleaseFeed.nightlyCommit(assetName: "mlx-workbench-nightly-abc123def456.dmg"), "abc123def456")
        XCTAssertNil(ReleaseFeed.nightlyCommit(assetName: "mlx-workbench-nightly-.dmg"))
        XCTAssertNil(ReleaseFeed.nightlyCommit(assetName: "mlx-workbench-0.4.0.dmg"))
    }

    // MARK: - Decisions

    func testOfficialOffersANewerReleaseOnly() {
        XCTAssertEqual(
            ReleaseFeed.decide(channel: .official, release: release("v0.5.0", "mlx-workbench-0.5.0.dmg"), installed: release040),
            .available(ReleaseOffer(target: "v0.5.0", asset: asset("mlx-workbench-0.5.0.dmg")))
        )
        XCTAssertEqual(
            ReleaseFeed.decide(channel: .official, release: release("v0.4.0", "mlx-workbench-0.4.0.dmg"), installed: release040),
            .current
        )
    }

    func testOfficialReturnsANightlyToItsRelease() {
        let nightly = InstalledBuild(version: "0.4.0", commit: "abc123def456", channel: "nightly")
        XCTAssertEqual(
            ReleaseFeed.decide(channel: .official, release: release("v0.4.0", "mlx-workbench-0.4.0.dmg"), installed: nightly),
            .available(ReleaseOffer(target: "v0.4.0", asset: asset("mlx-workbench-0.4.0.dmg")))
        )
        let ahead = InstalledBuild(version: "0.5.0", commit: "abc123def456", channel: "nightly")
        XCTAssertEqual(
            ReleaseFeed.decide(channel: .official, release: release("v0.4.0", "mlx-workbench-0.4.0.dmg"), installed: ahead),
            .current
        )
    }

    func testOfficialWithoutTheDiskImageIsPending() {
        XCTAssertEqual(
            ReleaseFeed.decide(
                channel: .official, release: release("v0.5.0", "mlx-workbench-docs-v0.5.0.tar.gz"), installed: release040
            ),
            .pending("v0.5.0 is published without its disk image. Check again in a few minutes.")
        )
    }

    func testDraftsAndOfficialPrereleasesStayUnavailable() {
        for assetName in ["mlx-workbench-0.5.0.dmg", "notes.txt"] {
            XCTAssertEqual(
                ReleaseFeed.decide(channel: .official, release: release("v0.5.0", assetName, draft: true), installed: release040),
                .unavailable("The release is still a draft.")
            )
            XCTAssertEqual(
                ReleaseFeed.decide(channel: .official, release: release("v0.5.0", assetName, prerelease: true), installed: release040),
                .unavailable("v0.5.0 has no MLX Workbench disk image.")
            )
        }
    }

    func testNightlyWithoutTheDiskImageIsPending() {
        XCTAssertEqual(
            ReleaseFeed.decide(channel: .beta, release: release("nightly", "notes.txt", prerelease: true), installed: release040),
            .pending("The nightly build has no disk image yet. Check again in a few minutes.")
        )
        XCTAssertEqual(
            ReleaseFeed.decide(channel: .beta, release: release("v0.5.0", "notes.txt"), installed: release040),
            .unavailable("The nightly release has no MLX Workbench disk image.")
        )
    }

    func testNightlyOffersADifferentCommit() {
        let nightlyRelease = release("nightly", "mlx-workbench-nightly-fedcba987654.dmg", prerelease: true)
        XCTAssertEqual(
            ReleaseFeed.decide(channel: .beta, release: nightlyRelease, installed: release040),
            .available(ReleaseOffer(target: "nightly fedcba987654", asset: asset("mlx-workbench-nightly-fedcba987654.dmg")))
        )
        let same = InstalledBuild(version: "0.4.0", commit: "fedcba987654", channel: "nightly")
        XCTAssertEqual(ReleaseFeed.decide(channel: .beta, release: nightlyRelease, installed: same), .current)
    }

    func testInstalledLabels() {
        XCTAssertEqual(release040.label, "v0.4.0")
        XCTAssertEqual(InstalledBuild(version: "0.4.0", commit: "abc", channel: "nightly").label, "nightly abc")
        XCTAssertEqual(
            InstalledBuild.from(infoDictionary: [
                "CFBundleShortVersionString": "0.4.0", "MLXWorkbenchCommit": "abc", "MLXWorkbenchChannel": "nightly",
            ]),
            InstalledBuild(version: "0.4.0", commit: "abc", channel: "nightly")
        )
    }

    // MARK: - Verification

    func testDigestMustMatchThePublishedSHA256() throws {
        let file = try makeRoot().appendingPathComponent("payload.dmg")
        try Data("mlx".utf8).write(to: file)
        let hex = SHA256.hash(data: Data("mlx".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertNoThrow(try ReleaseFeed.verifyDigest(of: file, expected: "sha256:\(hex)"))
        XCTAssertThrowsError(try ReleaseFeed.verifyDigest(of: file, expected: "sha256:" + String(repeating: "0", count: 64))) {
            XCTAssertEqual($0 as? ReleaseUpdateError, .digestMismatch("payload.dmg"))
        }
        XCTAssertThrowsError(try ReleaseFeed.verifyDigest(of: file, expected: hex))
    }

    func testRequirementPinsBundleTeamAndNotarization() {
        XCTAssertTrue(ReleaseFeed.requirement.contains("identifier \"com.cavi.mlxworkbench\""))
        XCTAssertTrue(ReleaseFeed.requirement.contains("certificate leaf[subject.OU] = \"\(ReleaseFeed.teamIdentifier)\""))
        XCTAssertTrue(ReleaseFeed.requirement.contains("anchor apple generic"))
        XCTAssertTrue(ReleaseFeed.requirement.hasSuffix("and notarized"))
    }

    func testSignatureCheckRejectsCodeFromAnyoneElse() {
        // Apple-signed system code is valid, but not this team's app.
        XCTAssertThrowsError(try ReleaseFeed.verifySignature(of: URL(fileURLWithPath: "/System/Applications/Calculator.app")))
        XCTAssertThrowsError(try ReleaseFeed.verifySignature(of: URL(fileURLWithPath: "/usr/bin/true")))
    }

    func testInstallRefusesTranslocatedAndUnwritableLocations() throws {
        let translocated = URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/ABC/d/MLX Workbench.app")
        XCTAssertNotNil(ReleaseFeed.installRefusal(bundle: translocated))
        XCTAssertNotNil(ReleaseFeed.installRefusal(bundle: URL(fileURLWithPath: "/System/Applications/Calculator.app")))
        let writable = try makeRoot().appendingPathComponent("MLX Workbench.app")
        XCTAssertNil(ReleaseFeed.installRefusal(bundle: writable))
    }

    func testBuiltAppIncludesMacPrivacyDisclosures() throws {
        try checkPrivacyDisclosures(in: Bundle.main.bundleURL)
    }

    private func checkPrivacyDisclosures(in app: URL) throws {
        let contents = app.appendingPathComponent("Contents")
        let info = try XCTUnwrap(NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")))
        for location in ["DesktopFolder", "DocumentsFolder", "DownloadsFolder", "NetworkVolumes", "RemovableVolumes"] {
            let key = "NS\(location)UsageDescription"
            let description = try XCTUnwrap(info[key] as? String, key)
            XCTAssertFalse(description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key)
        }

        let data = try Data(contentsOf: contents.appendingPathComponent("Resources/PrivacyInfo.xcprivacy"))
        let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        let declarations = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        for category in ["UserDefaults", "SystemBootTime", "FileTimestamp", "DiskSpace"] {
            let entries = declarations.filter { $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategory\(category)" }
            XCTAssertEqual(entries.count, 1, category)
            let reasons = try XCTUnwrap(entries.first?["NSPrivacyAccessedAPITypeReasons"] as? [String], category)
            XCTAssertFalse(reasons.isEmpty, category)
        }
    }

    // MARK: - Live install (opt-in)

    /// Set TEST_RUNNER_MLX_WORKBENCH_RELEASE_DMG to a notarized release DMG.
    /// Installs it over a stand-in bundle in a temp folder through the real
    /// loopback download, digest, mount, signature and swap path using the
    /// accept-release-candidate runner.
    func testLiveInstallFromANotarizedReleaseDiskImage() async throws {
        guard let path = ProcessInfo.processInfo.environment["MLX_WORKBENCH_RELEASE_DMG"] else {
            throw XCTSkip("set TEST_RUNNER_MLX_WORKBENCH_RELEASE_DMG to a notarized release DMG")
        }
        let dmg = URL(fileURLWithPath: path)
        let hex = SHA256.hash(data: try Data(contentsOf: dmg)).map { String(format: "%02x", $0) }.joined()
        let root = try makeRoot()
        let bundle = root.appendingPathComponent("MLX Workbench.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let discarded = root.appendingPathComponent("discarded", isDirectory: true)
        try FileManager.default.createDirectory(at: discarded, withIntermediateDirectories: true)
        let installer = DMGReleaseInstaller(
            workRoot: root.appendingPathComponent("work", isDirectory: true),
            discard: { try FileManager.default.moveItem(at: $0, to: discarded.appendingPathComponent($0.lastPathComponent)) }
        )
        let download = ProcessInfo.processInfo.environment["MLX_WORKBENCH_RELEASE_DMG_URL"].flatMap(URL.init(string:)) ?? dmg
        let asset = ReleaseAsset(name: dmg.lastPathComponent, downloadURL: download, size: 0, digest: "sha256:\(hex)")

        let tampered = ReleaseAsset(name: dmg.lastPathComponent, downloadURL: download, size: 0, digest: "sha256:" + String(repeating: "0", count: 64))
        do {
            _ = try await installer.install(ReleaseOffer(target: "tampered", asset: tampered), replacing: bundle, log: { _ in })
            XCTFail("a digest mismatch must refuse the install")
        } catch {
            XCTAssertEqual(error as? ReleaseUpdateError, .digestMismatch(dmg.lastPathComponent))
        }
        // Bundle(url:) caches per path, so read the plist file itself.
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path))

        let build = try await installer.install(ReleaseOffer(target: "release", asset: asset), replacing: bundle, log: { _ in })
        XCTAssertFalse(build.version.isEmpty)
        XCTAssertNoThrow(try ReleaseFeed.verifySignature(of: bundle))
        try checkPrivacyDisclosures(in: bundle)
        let installedInfo = NSDictionary(contentsOf: plist) as? [String: Any] ?? [:]
        XCTAssertEqual(InstalledBuild.from(infoDictionary: installedInfo).version, build.version)
        XCTAssertTrue(FileManager.default.fileExists(atPath: discarded.appendingPathComponent("MLX Workbench (previous).app").path))
        if let expected = ProcessInfo.processInfo.environment["MLX_WORKBENCH_RELEASE_EXPECTED_COMMIT"] {
            XCTAssertEqual(build.commit, expected)
        }
        if let expected = ProcessInfo.processInfo.environment["MLX_WORKBENCH_RELEASE_EXPECTED_VERSION"] {
            XCTAssertEqual(build.version, expected)
        }
        let preparedRoot = root.appendingPathComponent("clean-runtime", isDirectory: true)
        let runtime = try BundledRuntime(source: bundle.appendingPathComponent("Contents/Resources/Runtime"), parent: preparedRoot)
        XCTAssertEqual(runtime.manifest.workbenchVersion, build.version)
        if let expected = ProcessInfo.processInfo.environment["MLX_WORKBENCH_RELEASE_EXPECTED_ENGINE"] {
            XCTAssertEqual(runtime.manifest.engineRevision, expected)
        }
        let prepared = try runtime.prepare()
        let retained = prepared.appendingPathComponent("retained-setting")
        try Data("preserve".utf8).write(to: retained)
        XCTAssertEqual(try runtime.prepare(), prepared)
        XCTAssertEqual(try Data(contentsOf: retained), Data("preserve".utf8))
    }

    // MARK: - Coordinator

    @MainActor
    func testCoordinatorOffersInstallsAndRelaunchesARelease() async throws {
        let bundle = try makeRoot().appendingPathComponent("MLX Workbench.app")
        let installer = FakeInstaller(release: release("v0.5.0", "mlx-workbench-0.5.0.dmg"))
        let coordinator = UpdateCoordinator(
            repoRoot: nil,
            installed: .init(bundle: bundle, build: release040, installer: installer),
            defaults: try makeDefaults(), runGit: { _ in "" }
        )
        XCTAssertTrue(coordinator.installsReleases)
        XCTAssertTrue(coordinator.canUpdate)

        await coordinator.check()
        guard case .available(let offer) = coordinator.phase else {
            return XCTFail("expected available, got \(coordinator.phase)")
        }
        XCTAssertEqual(offer, .init(target: "v0.5.0", current: "v0.4.0", dirtyFiles: 0))
        XCTAssertEqual(installer.fetched, [ReleaseFeed.endpoint(for: .official)])

        await coordinator.apply(offer: offer)
        XCTAssertEqual(coordinator.phase, .updated(target: "v0.5.0"))
        XCTAssertEqual(installer.installed, ["mlx-workbench-0.5.0.dmg"])
        XCTAssertTrue(coordinator.summary.contains("Relaunch"))

        await coordinator.rebuildAndRelaunch()
        XCTAssertEqual(installer.relaunched, [bundle])
    }

    @MainActor
    func testCoordinatorReportsCurrentAndInstallFailures() async throws {
        let bundle = try makeRoot().appendingPathComponent("MLX Workbench.app")
        let current = FakeInstaller(release: release("v0.4.0", "mlx-workbench-0.4.0.dmg"))
        let coordinator = UpdateCoordinator(
            repoRoot: nil, installed: .init(bundle: bundle, build: release040, installer: current),
            defaults: try makeDefaults(), runGit: { _ in "" }
        )
        await coordinator.check()
        XCTAssertEqual(coordinator.phase, .upToDate(current: "v0.4.0"))

        let failing = FakeInstaller(release: release("v0.5.0", "mlx-workbench-0.5.0.dmg"), failure: .digestMismatch("x.dmg"))
        let rejecting = UpdateCoordinator(
            repoRoot: nil, installed: .init(bundle: bundle, build: release040, installer: failing),
            defaults: try makeDefaults(), runGit: { _ in "" }
        )
        await rejecting.check()
        guard case .available(let offer) = rejecting.phase else { return XCTFail("expected available") }
        await rejecting.apply(offer: offer)
        guard case .failed(let reason) = rejecting.phase else { return XCTFail("expected failed") }
        XCTAssertTrue(reason.contains("sha256"), reason)
        XCTAssertTrue(failing.relaunched.isEmpty)
    }

    @MainActor
    func testCoordinatorReportsAReleaseThatIsNotReadyAsPending() async throws {
        let bundle = try makeRoot().appendingPathComponent("MLX Workbench.app")
        let withoutImage = "v0.5.0 is published without its disk image. Check again in a few minutes."
        let noRelease = "No release is published on this channel yet. Check again in a few minutes."
        let imageless = release("v0.5.0", "notes.txt")
        for (installer, reason) in [
            (FakeInstaller(release: imageless), withoutImage),
            (FakeInstaller(release: imageless, fetchFailure: .noRelease), noRelease),
        ] {
            let coordinator = UpdateCoordinator(
                repoRoot: nil, installed: .init(bundle: bundle, build: release040, installer: installer),
                defaults: try makeDefaults(), runGit: { _ in "" }
            )
            await coordinator.check()
            XCTAssertEqual(coordinator.phase, .pending(reason))
            XCTAssertEqual(coordinator.summary, reason)
            XCTAssertTrue(coordinator.canUpdate)
        }
    }

    @MainActor
    func testAPendingReleaseIsCheckedOnceMoreAndAnnouncedWhenReady() async throws {
        let installer = FakeInstaller(
            release: release("v0.5.0", "notes.txt"),
            laterRelease: release("v0.5.0", "mlx-workbench-0.5.0.dmg")
        )
        let waits = SleepRecorder()
        let notices = NoticeRecorder()
        let coordinator = try makeCoordinator(installer, sleep: { waits.record($0) }, notices: notices)

        await coordinator.check()
        try await waitUntil { !notices.posted.isEmpty }
        try await settle()

        XCTAssertEqual(coordinator.phase, .available(.init(target: "v0.5.0", current: "v0.4.0", dirtyFiles: 0)))
        XCTAssertEqual(waits.durations, [.seconds(900)])
        XCTAssertEqual(installer.fetched.count, 2)
        XCTAssertEqual(notices.posted, [.init(
            title: "MLX Workbench update ready",
            body: "v0.5.0 can be installed from Settings → Updates.",
            identifier: "update-ready-v0.5.0"
        )])
        XCTAssertTrue(installer.installed.isEmpty)
    }

    @MainActor
    func testAReleaseStillPendingAfterTheRecheckIsNotCheckedAgain() async throws {
        let installer = FakeInstaller(release: release("v0.5.0", "notes.txt"))
        let waits = SleepRecorder()
        let notices = NoticeRecorder()
        let coordinator = try makeCoordinator(installer, sleep: { waits.record($0) }, notices: notices)

        await coordinator.check()
        try await waitUntil { installer.fetched.count == 2 }
        try await settle()

        guard case .pending = coordinator.phase else {
            return XCTFail("expected pending, got \(coordinator.phase)")
        }
        XCTAssertEqual(installer.fetched.count, 2)
        XCTAssertEqual(waits.durations.count, 1)
        XCTAssertTrue(notices.posted.isEmpty)
    }

    @MainActor
    func testChangingTheChannelCancelsTheWaitingRecheck() async throws {
        let installer = FakeInstaller(
            release: release("v0.5.0", "notes.txt"),
            laterRelease: release("v0.5.0", "mlx-workbench-0.5.0.dmg")
        )
        let gate = SleepGate()
        let notices = NoticeRecorder()
        let coordinator = try makeCoordinator(installer, sleep: { _ in await gate.wait() }, notices: notices)

        await coordinator.check()
        try await waitUntil { gate.waiting == 1 }
        coordinator.channel = .beta
        gate.open()
        try await settle()

        XCTAssertEqual(coordinator.phase, .idle)
        XCTAssertEqual(installer.fetched.count, 1)
        XCTAssertTrue(notices.posted.isEmpty)
    }

    @MainActor
    func testCheckingAgainReplacesTheWaitingRecheck() async throws {
        let installer = FakeInstaller(release: release("v0.5.0", "notes.txt"))
        let gate = SleepGate()
        let notices = NoticeRecorder()
        let coordinator = try makeCoordinator(installer, sleep: { _ in await gate.wait() }, notices: notices)

        await coordinator.check()
        try await waitUntil { gate.waiting == 1 }
        await coordinator.check()
        try await waitUntil { gate.waiting == 2 }
        gate.open()
        try await waitUntil { installer.fetched.count >= 3 }
        try await settle()

        XCTAssertEqual(installer.fetched.count, 3)
        XCTAssertTrue(notices.posted.isEmpty)
    }

    @MainActor
    func testAUserCheckThatFindsAnUpdateDoesNotNotify() async throws {
        let installer = FakeInstaller(release: release("v0.5.0", "mlx-workbench-0.5.0.dmg"))
        let waits = SleepRecorder()
        let notices = NoticeRecorder()
        let coordinator = try makeCoordinator(installer, sleep: { waits.record($0) }, notices: notices)

        await coordinator.check()
        try await settle()

        guard case .available = coordinator.phase else {
            return XCTFail("expected available, got \(coordinator.phase)")
        }
        XCTAssertEqual(installer.fetched.count, 1)
        XCTAssertTrue(waits.durations.isEmpty)
        XCTAssertTrue(notices.posted.isEmpty)
    }

    @MainActor
    func testCoordinatorReportsOtherFetchErrorsAsFailed() async throws {
        let bundle = try makeRoot().appendingPathComponent("MLX Workbench.app")
        let installer = FakeInstaller(release: release("v0.5.0", "notes.txt"), fetchFailure: .http(500))
        let coordinator = UpdateCoordinator(
            repoRoot: nil, installed: .init(bundle: bundle, build: release040, installer: installer),
            defaults: try makeDefaults(), runGit: { _ in "" }
        )
        await coordinator.check()
        guard case .failed(let reason) = coordinator.phase else {
            return XCTFail("expected failed, got \(coordinator.phase)")
        }
        XCTAssertTrue(reason.contains("500"), reason)
    }

    @MainActor
    func testNightlyChannelChecksTheNightlyRelease() async throws {
        let bundle = try makeRoot().appendingPathComponent("MLX Workbench.app")
        let installer = FakeInstaller(release: release("nightly", "mlx-workbench-nightly-fedcba987654.dmg", prerelease: true))
        let defaults = try makeDefaults()
        defaults.set(UpdateCoordinator.Channel.beta.rawValue, forKey: UpdateCoordinator.channelKey)
        let coordinator = UpdateCoordinator(
            repoRoot: nil, installed: .init(bundle: bundle, build: release040, installer: installer),
            defaults: defaults, runGit: { _ in "" }
        )
        await coordinator.check()
        XCTAssertEqual(installer.fetched, [ReleaseFeed.endpoint(for: .beta)])
        guard case .available(let offer) = coordinator.phase else { return XCTFail("expected available") }
        XCTAssertEqual(offer.target, "nightly fedcba987654")
    }

    @MainActor
    func testACheckoutIgnoresTheInstalledBundle() throws {
        let root = try makeRoot()
        let installer = FakeInstaller(release: release("v0.5.0", "mlx-workbench-0.5.0.dmg"))
        let coordinator = UpdateCoordinator(
            repoRoot: root, installed: .init(bundle: root, build: release040, installer: installer),
            defaults: try makeDefaults(), runGit: { _ in "" }
        )
        XCTAssertFalse(coordinator.installsReleases)
        XCTAssertNil(coordinator.installed)
    }

    // MARK: - Helpers

    @MainActor
    private func makeCoordinator(
        _ installer: FakeInstaller,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        notices: NoticeRecorder
    ) throws -> UpdateCoordinator {
        UpdateCoordinator(
            repoRoot: nil,
            installed: .init(
                bundle: try makeRoot().appendingPathComponent("MLX Workbench.app"),
                build: release040, installer: installer
            ),
            defaults: try makeDefaults(), runGit: { _ in "" },
            sleep: sleep,
            notify: { notices.posted.append(.init(title: $0, body: $1, identifier: $2)) }
        )
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("condition not reached in 5 seconds") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Gives any unexpected follow-up work time to run before the assertions.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    private func asset(_ name: String) -> ReleaseAsset {
        ReleaseAsset(
            name: name,
            downloadURL: URL(string: "https://github.com/cavi-ai/mlx-workbench/releases/download/x/\(name)")!,
            size: 1, digest: "sha256:" + String(repeating: "a", count: 64)
        )
    }

    private func release(_ tag: String, _ assetName: String, prerelease: Bool = false, draft: Bool = false) -> ReleaseEntry {
        ReleaseEntry(tagName: tag, draft: draft, prerelease: prerelease, assets: [asset(assetName)])
    }

    private func makeRoot() throws -> URL {
        let canonical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(canonical) }
        let url = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            .appendingPathComponent("mlx-workbench-release-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "mlx-workbench-release-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private static let releaseJSON = """
        {
          "tag_name": "v0.5.0", "draft": false, "prerelease": false,
          "assets": [{
            "name": "mlx-workbench-0.5.0.dmg", "size": 2727273,
            "digest": "sha256:\(String(repeating: "a", count: 64))",
            "browser_download_url": "https://github.com/cavi-ai/mlx-workbench/releases/download/v0.5.0/mlx-workbench-0.5.0.dmg"
          }]
        }
        """
}

@MainActor
private final class NoticeRecorder {
    struct Notice: Equatable {
        let title: String
        let body: String
        let identifier: String
    }

    var posted: [Notice] = []
}

private final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _durations: [Duration] = []

    var durations: [Duration] { lock.withLock { _durations } }

    func record(_ duration: Duration) { lock.withLock { _durations.append(duration) } }
}

/// Holds every wait until it is opened, whether or not its task was cancelled.
private final class SleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var waiting: Int { lock.withLock { waiters.count } }

    func wait() async {
        await withCheckedContinuation { waiter in lock.withLock { waiters.append(waiter) } }
    }

    func open() {
        let held = lock.withLock { defer { waiters = [] }; return waiters }
        held.forEach { $0.resume() }
    }
}

private final class FakeInstaller: ReleaseInstalling, @unchecked Sendable {
    private let release: ReleaseEntry
    /// Returned from the second fetch on, when set.
    private let laterRelease: ReleaseEntry?
    private let failure: ReleaseUpdateError?
    private let fetchFailure: ReleaseUpdateError?
    private let lock = NSLock()
    private var _fetched: [URL] = []
    private var _installed: [String] = []
    private var _relaunched: [URL] = []

    init(
        release: ReleaseEntry, laterRelease: ReleaseEntry? = nil,
        failure: ReleaseUpdateError? = nil, fetchFailure: ReleaseUpdateError? = nil
    ) {
        self.release = release
        self.laterRelease = laterRelease
        self.failure = failure
        self.fetchFailure = fetchFailure
    }

    var fetched: [URL] { lock.withLock { _fetched } }
    var installed: [String] { lock.withLock { _installed } }
    var relaunched: [URL] { lock.withLock { _relaunched } }

    func fetchRelease(_ url: URL) async throws -> ReleaseEntry {
        let count = lock.withLock { _fetched.append(url); return _fetched.count }
        if let fetchFailure { throw fetchFailure }
        return count > 1 ? laterRelease ?? release : release
    }

    func install(
        _ offer: ReleaseOffer, replacing bundle: URL, log: @escaping @Sendable (String) -> Void
    ) async throws -> InstalledBuild {
        if let failure { throw failure }
        lock.withLock { _installed.append(offer.asset.name) }
        log("installed \(offer.target)")
        let version = offer.target.hasPrefix("v") ? String(offer.target.dropFirst()) : "0.4.0"
        return InstalledBuild(version: version, commit: "", channel: "release")
    }

    func relaunch(_ bundle: URL) {
        lock.withLock { _relaunched.append(bundle) }
    }
}
