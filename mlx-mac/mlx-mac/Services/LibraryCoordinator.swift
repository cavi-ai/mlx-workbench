import Foundation
import Observation

/// Owns the Library snapshot, its index, scan state and rescans.
@MainActor
@Observable
final class LibraryCoordinator {
    var isScanning = false
    @ObservationIgnored private var rescanRequested = false
    var scanResult: ScanResult?
    private(set) var scanError: String?
    var snapshot: LibrarySnapshot? {
        get { publishedSnapshot }
        set {
            HFRepoID.forgetResolvedPaths()
            publish(newValue, index: LibraryModelIndex(models: newValue?.models ?? []))
        }
    }
    private var publishedSnapshot: LibrarySnapshot?
    private(set) var snapshotVersion: UInt64 = 0
    private(set) var index = LibraryModelIndex(models: [])
    /// The effective roots `snapshot` was scanned from; nil until a scan succeeds.
    var scannedRoots: ScanRoots?
    @ObservationIgnored private(set) var refreshTiming: LibraryRefreshTiming?

    /// Set once by the owner; scans read current settings and report through these.
    @ObservationIgnored var config: () -> Config = { Config.defaults(ggufRoots: []) }
    @ObservationIgnored var hardware: () -> HardwareProfile = { HardwareProfile.current() }
    @ObservationIgnored var lastError: () -> String? = { nil }
    @ObservationIgnored var setLastError: (String?) -> Void = { _ in }
    @ObservationIgnored var willRescan: () async -> Void = {}
    @ObservationIgnored var didScan: () async -> Void = {}

    private let scanOperation: @Sendable ([String], [String], Bool, Int?, Bool, [String]) async throws -> ScanResult
    private let libraryBuildOperation: @Sendable (ScanResult, HardwareProfile, Date) -> LibrarySnapshot
    private let now: @Sendable () -> Date

    init(
        scanOperation: @escaping @Sendable ([String], [String], Bool, Int?, Bool, [String]) async throws -> ScanResult,
        libraryBuildOperation: @escaping @Sendable (ScanResult, HardwareProfile, Date) -> LibrarySnapshot,
        now: @escaping @Sendable () -> Date
    ) {
        self.scanOperation = scanOperation
        self.libraryBuildOperation = libraryBuildOperation
        self.now = now
    }

    func recordDraw(version: UInt64) {
        guard version == snapshotVersion, let timing = refreshTiming else { return }
        timing.mark(.drawn)
        refreshTiming = nil
    }

    func beginRefreshTimingForTesting() {
        refreshTiming = LibraryRefreshTiming.testing()
    }

    private func publish(_ snapshot: LibrarySnapshot?, index: LibraryModelIndex,
                         timing: LibraryRefreshTiming? = nil) {
        refreshTiming?.mark(.cancelled)
        refreshTiming = timing
        self.index = index
        snapshotVersion &+= 1
        publishedSnapshot = snapshot
        timing?.mark(.published)
    }

    /// Window appearance and live service startup can race. Check inside the
    /// scheduled task so neither queues another discovery behind the first.
    @discardableResult
    func loadIfNeeded() -> Task<Void, Never> {
        Task {
            guard snapshot == nil, !isScanning else { return }
            await rescan()
        }
    }

    func requestRescan() {
        if isScanning { rescanRequested = true; return }
        Task { await self.rescan() }
    }

    func rescan(limit: Int? = nil) async {
        if isScanning { rescanRequested = true; return }
        await willRescan()
        guard await scan(limit: limit) != nil else { return }
        await didScan()
    }

    // A foreground refresh should not queue behind utility work such as history reads.
    private static let rootsQueue = DispatchQueue(label: "workbench.library.roots", qos: .userInitiated)

    func scan(limit: Int?, compareAssets: Bool = false) async -> LibrarySnapshot? {
        guard !isScanning else { return nil }
        if let scanError, lastError() == scanError { setLastError(nil) }
        scanError = nil
        isScanning = true
        var superseded = false
        let timing = LibraryRefreshTiming.begin()
        defer {
            if !superseded {
                isScanning = false
                if rescanRequested {
                    rescanRequested = false
                    requestRescan()
                }
            }
        }
        let scanConfig = config()

        do {
            let (roots, mlxRoots) = await WorkbenchIO.perform(on: Self.rootsQueue) {
                timing?.mark(.resolvingRoots)
                var roots = scanConfig.ggufRoots
                let managed = scanConfig.outputDir.trimmingCharacters(in: .whitespacesAndNewlines)
                if !managed.isEmpty, !roots.contains(where: { AppHost.isPath(managed, within: $0, fileIdentity: AppHost.fileIdentity) }) {
                    roots.append(managed)
                }
                let mlxRoots = AppHost.scanMLXRoots(scanConfig, ggufRoots: roots)
                timing?.mark(.resolvedRoots)
                return (roots, mlxRoots)
            }
            let exclusions = [scanConfig.quarantineDir].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            timing?.mark(.discovery)
            let scan = try await scanOperation(roots, mlxRoots, scanConfig.signatures, limit, compareAssets, exclusions)
            try Task.checkCancellation()
            timing?.mark(.received)
            let builder = libraryBuildOperation, hardware = self.hardware(), capturedAt = now()
            let (snapshot, index) = try await WorkbenchIO.perform { Result {
                let reported = Set((scan.assetScan?.excludedRoots ?? []).map(Quarantine.resolve))
                guard exclusions.allSatisfy({ reported.contains(Quarantine.resolve($0)) }) else {
                    throw BridgeError.remote(code: "engine_update_required", message: "This engine did not confirm the quarantine exclusion.",
                                             remediation: "Update the engine in Health, then scan again.")
                }
                HFRepoID.forgetResolvedPaths()
                let snapshot = builder(scan, hardware, capturedAt)
                timing?.mark(.snapshot)
                let index = LibraryModelIndex(models: snapshot.models)
                timing?.mark(.indexed)
                return (snapshot, index)
            } }.get()
            try Task.checkCancellation()
            guard config() == scanConfig else {
                timing?.mark(.cancelled)
                if compareAssets {
                    scanError = "Model folders changed. Compare files again using the current folders."
                    return nil
                }
                superseded = true
                isScanning = false
                rescanRequested = false
                return await self.scan(limit: limit)
            }
            scanResult = scan
            scanError = nil
            scannedRoots = ScanRoots(gguf: roots, mlx: mlxRoots)
            publish(snapshot, index: index, timing: timing)
            setLastError(nil)
            return snapshot
        } catch {
            timing?.mark(.cancelled)
            if !(error is CancellationError) && !Task.isCancelled {
                scanError = AppHost.render(error)
                setLastError(AppHost.render(error))
            }
            return nil
        }
    }
}
