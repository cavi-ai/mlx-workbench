import SwiftUI

// MARK: - DoctorView
// Health: the readiness chain plus the doctor findings inventory.
// Prune actions live in Reclaim, which owns the authoritative prune flow.

enum DoctorCheckState: Equatable {
    case notRun
    case running
    case completed(DoctorResult)
    case failed(String)

    var isRunning: Bool { if case .running = self { return true }; return false }
    var isFailed: Bool { if case .failed = self { return true }; return false }
    var findings: [DoctorFinding] {
        if case .completed(let result) = self { return result.findings ?? [] }
        return []
    }
    var pruneCount: Int {
        if case .completed(let result) = self { return result.prune_count ?? 0 }
        return 0
    }
    var isClean: Bool {
        if case .completed = self { return findings.isEmpty && pruneCount == 0 }
        return false
    }
    var symbol: String {
        switch self {
        case .notRun: return "stethoscope"
        case .running: return "magnifyingglass"
        case .completed: return isClean ? "checkmark.circle" : "exclamationmark.triangle"
        case .failed: return "exclamationmark.triangle"
        }
    }
    var message: String {
        switch self {
        case .notRun: return "Inventory has not been checked. Run doctor to check local model files."
        case .running: return "Checking local model files for inventory issues…"
        case .completed:
            return isClean ? "No inventory issues found in the latest doctor run."
                : "The latest doctor run found inventory issues. Review the findings below."
        case .failed(let message): return "Inventory check failed. \(message) Retry Run doctor after resolving the issue."
        }
    }
}

struct DoctorView: View {
    let appHost: AppHost
    @Environment(\.isRouteActive) private var isRouteActive
    @Environment(\.scenePhase) private var scenePhase
    private let onRouteSelection: (AppRoute) -> Void

    @State private var checkState: DoctorCheckState = .notRun
    @State private var lastCheckedAt: Date?
    @State private var diagnoses: [String: HFCacheFindingDiagnosis] = [:]
    @State private var pendingTrashTargets: [HFCacheFindingDiagnosis]?
    @State private var isTrashing = false
    @State private var trashError: String?
    @State private var layout = HealthLayout()
    @StateObject private var backends: HealthBackendSession
    @StateObject private var recovery: ModelRuntimeRecoverySession
    @Environment(\.openWindow) private var openWindow

    private var isRunning: Bool { checkState.isRunning }

    init(appHost: AppHost, onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        self.onRouteSelection = onRouteSelection
        _backends = StateObject(wrappedValue: HealthBackendSession(fetch: { try await appHost.api.backendList() }))
        _recovery = StateObject(wrappedValue: ModelRuntimeRecoverySession(
            fetch: { try await appHost.api.backendList() },
            preview: { try await appHost.api.backendInstallPreview(id: $0) },
            start: { _ = try await appHost.api.backendInstallStart(id: $0, previewHash: $1) }
        ))
    }

    var body: some View {
        let fingerprint = appHost.watch.currentFingerprint
        let chain = HealthPresentation.chain(
            agent: appHost.agentHealth,
            report: appHost.runtimeReport,
            fingerprint: fingerprint,
            installAvailable: appHost.runtimeInstaller.repoRoot != nil
        )
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                    if let request = appHost.handoffs[.recoverModelRuntime] {
                        ModelRuntimeRecoveryView(appHost: appHost, session: recovery, request: request,
                                                 onInstalled: { await backends.refresh(source: appHost.config.mlxAgentPath) },
                                                 onReturn: { onRouteSelection(.library) })
                    }
                    if appHost.isCheckingRuntime {
                        RuntimeCheckStatusView().padding(WorkbenchSpacing.md)
                    } else {
                        HealthHeroView(
                            chain: chain,
                            fingerprint: fingerprint,
                            forkMode: layout.forkMode,
                            isRouteActive: isRouteActive,
                            installCommand: appHost.runtimeReport.install,
                            installer: appHost.runtimeInstaller,
                            verification: appHost.verification,
                            onRuntimeInstalled: { appHost.refreshRuntimeReport(appHost.runtimeInstaller.runtimeReport) },
                            onOpenSettings: { onRouteSelection(.settings) },
                            onReviewOnOverview: { onRouteSelection(.overview) }
                        )
                    }
                    HealthRuntimeScopeView(
                        backends: backends,
                        intake: appHost.intake,
                        source: appHost.config.mlxAgentPath,
                        onRefresh: { Task { await backends.refresh(source: appHost.config.mlxAgentPath) } },
                        onAddModel: {
                            guard !appHost.intake.isBusy else { return }
                            appHost.intake.open(with: "")
                            openWindow(id: IntakeWindow.id)
                        },
                        onOpenRun: { onRouteSelection(.run) }
                    )
                    findingsSection
                    WorkbenchSurface {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                            SectionTitle(text: "Client and host setup")
                            Text("Check coding-client configs and local host connections, add missing connections, and review config repairs.")
                                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                            Button("Open setup doctor…") {
                                appHost.handoffs.send(ClientSetupRequest(), as: .clientSetup)
                                onRouteSelection(.clientSetup)
                            }.accessibilityIdentifier("health-client-setup-doctor")
                        }
                    }
                }
                .frame(maxWidth: WorkbenchSize.Health.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(WorkbenchSpacing.pageInset)
            }
            .defaultScrollAnchor(.top)
            .onChange(of: viewport.size.width, initial: true) { _, width in
                layout = HealthLayout(viewportWidth: width, previous: layout)
            }
        }
        .toolbar {
            if isRouteActive {
                ToolbarItem(placement: .primaryAction) {
                    Button { appHost.setup.presentAgain() } label: {
                        Label("Setup Assistant…", systemImage: "wand.and.stars")
                    }
                    .help("Setup Assistant…")
                }
            }
        }
    }

    // MARK: - Findings

    private var findingsSection: some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                findingsHeader
                stateBlock
                ForEach(
                    HealthDoctor.groups(
                        findings: checkState.findings,
                        prunableCount: checkState.pruneCount,
                        models: appHost.librarySnapshot?.models ?? [],
                        diagnoses: diagnoses
                    )
                ) { group in
                    HealthFindingGroupView(
                        group: group,
                        isCompact: layout.compactFindings,
                        wrapsHeader: layout.wrapsHeader,
                        onOpenReclaim: {
                            appHost.handoffs.send(
                                ReclaimFocusRequest(tab: .cleanup, doctorFindings: checkState.findings, diagnoses: diagnoses),
                                as: .openReclaim
                            )
                            onRouteSelection(.reclaim)
                        },
                        onReveal: { HFCacheFindingInspector.revealInFinder($0) },
                        onShowInLibrary: { modelPath in
                            appHost.handoffs.send(LibraryRevealRequest(modelPath: modelPath), as: .revealModel)
                            onRouteSelection(.library)
                        },
                        onRedownload: { repo in
                            guard !appHost.intake.isBusy else { return }
                            appHost.intake.open(with: repo)
                            openWindow(id: IntakeWindow.id)
                        },
                        onTrashItem: { diagnosis in
                            trashError = nil
                            pendingTrashTargets = [diagnosis]
                        },
                        onTrashSafeBatch: { items in
                            trashError = nil
                            pendingTrashTargets = items
                        }
                    )
                }
                if let trashError {
                    InlineMessage(kind: .warning, text: trashError)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { isRouteActive && pendingTrashTargets != nil },
            set: { if !$0 && !isTrashing { pendingTrashTargets = nil } }
        )) {
            if let targets = pendingTrashTargets {
                trashConfirmationSheet(targets)
            }
        }
    }

    @ViewBuilder
    private var findingsHeader: some View {
        if layout.wrapsHeader {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                SectionTitle(text: "Model inventory findings")
                HStack(spacing: WorkbenchSpacing.sm) { findingsControls }
            }
        } else {
            HStack(spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Model inventory findings")
                Spacer()
                findingsControls
            }
        }
    }

    @ViewBuilder
    private var findingsControls: some View {
        if checkState != .notRun, !isRunning {
            Button("Clear") {
                checkState = .notRun
                lastCheckedAt = nil
                diagnoses = [:]
                trashError = nil
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        Button(isRunning ? "Checking…" : "Run doctor") { runDoctor() }
            .buttonStyle(.workbenchPrimary)
            .disabled(isRunning)
    }

    private var stateBlock: some View {
        let tone = HealthDoctor.tone(checkState).color
        return HStack(alignment: .top, spacing: WorkbenchSpacing.xs) {
            Image(systemName: checkState.symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tone)
                .contentTransition(isRouteActive ? .symbolEffect(.replace) : .identity)
                .workbenchAnimation(value: checkState.symbol)
                .livePulse(isRouteActive && isRunning)
                .accessibilityLabel("Checking inventory")
                .accessibilityHidden(!isRunning)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                Text(checkState.message)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(tone)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if case .completed(let result) = checkState {
                    if checkState.isClean {
                        ForEach(HealthDoctor.cleanLines(result.summary), id: \.self) { line in
                            Text(line)
                                .font(WorkbenchTypography.secondary)
                                .foregroundStyle(WorkbenchColor.muted)
                        }
                    }
                    if let checkedAt = lastCheckedAt {
                        if isRouteActive && scenePhase == .active {
                            TimelineView(.everyMinute) { context in
                                Text(HealthDoctor.checkedText(checkedAt, now: context.date))
                                    .font(WorkbenchTypography.secondary)
                                    .foregroundStyle(WorkbenchColor.muted)
                            }
                        } else {
                            Text(HealthDoctor.checkedText(checkedAt, now: .now))
                                .font(WorkbenchTypography.secondary)
                                .foregroundStyle(WorkbenchColor.muted)
                        }
                    }
                }
            }
        }
    }

    private func runDoctor() {
        guard !isRunning else { return }
        checkState = .running
        trashError = nil
        Task {
            do {
                let result = try await appHost.runDoctor()
                lastCheckedAt = Date()
                checkState = .completed(result)
                await inspectFindings(result.findings ?? [])
            } catch let error as BridgeError {
                checkState = .failed(error.errorDescription ?? error.localizedDescription)
            } catch {
                checkState = .failed(error.localizedDescription)
            }
        }
    }

    private func inspectFindings(_ findings: [DoctorFinding]) async {
        let cacheRoot = appHost.selectedHFCache
        let models = appHost.librarySnapshot?.models ?? []
        let installs = (try? await appHost.managedModels.records()) ?? []
        let protected = appHost.reclaimOwnership().paths
        let inspected = await WorkbenchIO.perform {
            HFCacheFindingInspector.inspect(
                findings: findings,
                hfCacheRoot: cacheRoot,
                models: models,
                managedInstalls: installs,
                protectedPaths: protected
            )
        }
        diagnoses = inspected
    }

    private func trashConfirmationSheet(_ targets: [HFCacheFindingDiagnosis]) -> some View {
        let totalBytes = targets.reduce(Int64(0)) { $0 + $1.totalBytes }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text(targets.count == 1 ? "Move incomplete cache to Trash?" : "Move \(targets.count) cache folders to Trash?")
                .font(WorkbenchTypography.cardTitle)
            Text("These Hugging Face cache folders move to the macOS Trash (recoverable in Finder). Intact Library models elsewhere are not touched.")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    ForEach(targets, id: \.repo) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text(item.repo).font(WorkbenchTypography.emphasis)
                                if let path = item.cachePath {
                                    Text(path).font(WorkbenchTypography.compactValue).foregroundStyle(WorkbenchColor.muted).textSelection(.enabled)
                                }
                            }
                            Spacer()
                            Text(ReclaimFormat.byteCount(item.totalBytes)).font(WorkbenchTypography.tabular)
                        }
                        .padding(WorkbenchSpacing.xs)
                        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                    }
                }
            }
            .frame(maxHeight: 240)
            HStack {
                Text("Total: \(ReclaimFormat.byteCount(totalBytes))")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                Spacer()
                Button("Cancel") { pendingTrashTargets = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isTrashing)
                Button("Move to Trash", role: .destructive) {
                    Task { await confirmTrash(targets) }
                }
                .buttonStyle(.workbenchPrimary)
                .disabled(isTrashing)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(width: 520)
        .interactiveDismissDisabled(isTrashing)
    }

    private func confirmTrash(_ targets: [HFCacheFindingDiagnosis]) async {
        guard let cacheRoot = appHost.selectedHFCache else {
            trashError = "Hugging Face cache root is not configured."
            pendingTrashTargets = nil
            return
        }
        let ownership = appHost.reclaimOwnership()
        if let refusal = ownership.refusal {
            trashError = refusal
            pendingTrashTargets = nil
            return
        }
        isTrashing = true
        defer { isTrashing = false }
        let protected = Array(ownership.paths)
        var errors: [String] = []
        var removedRepos = Set<String>()
        for target in targets {
            guard let cachePath = target.cachePath else { continue }
            do {
                _ = try await WorkbenchIO.perform {
                    Result { try Quarantine.trashCacheRepository(at: cachePath, hfCacheRoot: cacheRoot, protected: protected) }
                }.get()
                removedRepos.insert(target.repo.lowercased())
            } catch {
                errors.append("\(target.repo): \(AppHost.render(error))")
            }
        }
        pendingTrashTargets = nil
        if !errors.isEmpty {
            trashError = errors.joined(separator: "\n")
        }
        if !removedRepos.isEmpty {
            if case .completed(let previous) = checkState {
                let remaining = (previous.findings ?? []).filter { finding in
                    let key = (finding.model ?? HFRepoID.forPath(finding.path) ?? finding.path).lowercased()
                    return !removedRepos.contains(key)
                }
                let updated = DoctorResult(
                    findings: remaining,
                    prune_count: remaining.filter { $0.kind == DoctorFinding.incompleteDownloadCode }.count,
                    preview_hash: previous.preview_hash,
                    reclaimedBytes: previous.reclaimedBytes,
                    removed: previous.removed,
                    summary: previous.summary
                )
                checkState = .completed(updated)
                await inspectFindings(remaining)
            }
            appHost.requestRescan()
        }
    }
}
