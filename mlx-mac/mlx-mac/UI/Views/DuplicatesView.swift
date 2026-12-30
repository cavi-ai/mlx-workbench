import SwiftUI
import AppKit

// MARK: - DuplicatesView
// The Reclaim route. Models: disk per model family and its copies across
// formats and stores. Quarantine & cleanup: suggestions, the quarantine
// shelf, cleanup history and duplicate groups from the convert scan.

enum ReclaimTab: String, CaseIterable, Identifiable {
    case models, cleanup
    var id: String { rawValue }
    var title: String {
        switch self {
        case .models: "Models"
        case .cleanup: "Quarantine & cleanup"
        }
    }
}

struct DuplicatesView: View {
    let appHost: AppHost
    @ObservedObject private var reclaim: ReclaimCoordinator
    @ObservedObject private var usage: UsageTracker
    private let onRouteSelection: (AppRoute) -> Void
    @Environment(\.isRouteActive) private var isRouteActive

    @State private var tab: ReclaimTab = .models
    @State private var keep: [String: String] = [:]
    @State private var selectedOpportunities: Set<String> = []
    @State private var showAllQuarantined = false
    @State private var showsDuplicates = false
    @State private var layout = ReclaimLayout()
    @State private var analyzedGeneration: Date?
    @State private var pendingCacheTrashTargets: [HFCacheFindingDiagnosis]?
    @State private var familyTrashError: String?

    private static let recentQuarantineCount = 8

    init(appHost: AppHost, onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        self.onRouteSelection = onRouteSelection
        _reclaim = ObservedObject(wrappedValue: appHost.reclaim)
        _usage = ObservedObject(wrappedValue: appHost.usage)
    }

    /// Duplicate groups come from the authoritative library scan shared with
    /// Library and Reclaim — this view never runs its own scan.
    private var groups: [DuplicateGroup] {
        appHost.library.scanResult?.duplicates ?? []
    }

    private var libraryGeneration: Date? { appHost.library.snapshot?.generatedAt }
    private var scanRoots: ScanRoots? { appHost.library.scanResult?.roots ?? appHost.library.scannedRoots }
    private var scanCoverage: ReclaimScanCoverage {
        ReclaimScanCoverage(hasScan: appHost.library.scanResult != nil, isScanning: appHost.library.isScanning,
                            error: appHost.library.scanError, roots: scanRoots)
    }

    /// Only opportunities that are still actionable can be part of a selection.
    private var effectiveSelection: Set<String> {
        selectedOpportunities.intersection(Set(reclaim.opportunities.filter(\.actionable).map(\.id)))
    }

    private var presentedSheets: Set<ReclaimSheet> {
        ReclaimSheets.presented(
            hasTrashPlan: reclaim.trashPlan != nil,
            hasFolderPlan: reclaim.folderPlan != nil,
            sourcePlanWorkflowID: nil,
            reviewedSourceID: nil,
            hasRestorePlan: false,
            isRouteActive: isRouteActive
        )
    }

    var body: some View {
        chrome(VStack(spacing: 0) {
            Picker("Disk space", selection: $tab) {
                ForEach(ReclaimTab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .padding(.top, WorkbenchSpacing.sm)
            .accessibilityIdentifier("reclaim-tab")
            switch tab {
            case .models:
                ReclaimDiskPanel(appHost: appHost, reclaim: reclaim, usage: usage,
                                 onOpenQuarantine: { tab = .cleanup }, onOpenServingDoctor: {
                                     appHost.handoffs.send(ServingFocusRequest(showDoctor: true), as: .openServing)
                                     onRouteSelection(.run)
                                 }, keep: $keep)
            case .cleanup:
                cleanup
            }
        })
        .sheet(isPresented: Binding(get: { isRouteActive && pendingCacheTrashTargets != nil }, set: { if !$0 && !reclaim.isApplying { pendingCacheTrashTargets = nil } })) {
            if let targets = pendingCacheTrashTargets {
                cacheTrashConfirmationSheet(targets)
            }
        }
        .sheet(isPresented: Binding(get: { isRouteActive && reclaim.libraryTrashPlan != nil }, set: { if !$0 { reclaim.cancelLibraryTrash() } })) {
            if let plan = reclaim.libraryTrashPlan {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    Text("Delete model?").font(WorkbenchTypography.title)
                    Text(URL(fileURLWithPath: plan.modelPath).lastPathComponent).font(WorkbenchTypography.emphasis)
                    Text(plan.includesCacheRepository
                         ? "This moves the entire cached repository, including all its downloaded revisions and blobs, to macOS Trash."
                         : "This moves the selected model to macOS Trash. You can put it back using Finder.")
                    Text((plan.snapshot.path as NSString).abbreviatingWithTildeInPath)
                        .font(WorkbenchTypography.secondary).textSelection(.enabled)
                    Text("\(LibraryTablePresentation.byteCount(plan.snapshot.bytes)) on disk. Empty Trash in Finder to free the space.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    HStack {
                        Button("Cancel") { reclaim.cancelLibraryTrash() }.keyboardShortcut(.cancelAction)
                        Spacer()
                        if reclaim.isApplying { ProgressView().controlSize(.small) }
                        Button("Move to Trash", role: .destructive) {
                            Task {
                                await reclaim.confirmLibraryTrash()
                                if let error = reclaim.libraryTrashError { familyTrashError = error }
                                else { appHost.library.requestRescan() }
                            }
                        }.buttonStyle(.workbenchPrimary)
                    }.disabled(reclaim.isApplying)
                }
                .padding(WorkbenchSpacing.lg)
                .frame(minWidth: 460, idealWidth: 480)
                .interactiveDismissDisabled(reclaim.isApplying)
            }
        }
        .sheet(isPresented: Binding(get: { isRouteActive && reclaim.copyPlan != nil }, set: { if !$0 { reclaim.cancelCopies() } })) {
            if let plan = reclaim.copyPlan {
                CopyRemovalSheet(plan: plan, reclaim: reclaim, onDone: { appHost.library.requestRescan() })
            }
        }
    }

    @ViewBuilder
    private var cleanup: some View {
        let models = appHost.library.snapshot?.models ?? []
        let ledger = ReclaimLedger(
            opportunities: reclaim.opportunities,
            quarantined: reclaim.quarantined,
            candidates: reclaim.sourceCandidates,
            sourcesChecked: reclaim.sourcesChecked,
            history: reclaim.sourceHistory,
            hasLibrary: appHost.library.snapshot != nil,
            models: models,
            generatedAt: libraryGeneration
        )
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                    ErrorBanner(text: reclaim.lastError)
                    ErrorBanner(text: reclaim.sourceHistoryError)
                    ErrorBanner(text: usage.persistenceError)
                    ErrorBanner(text: familyTrashError) { familyTrashError = nil }
                    ErrorBanner(text: appHost.lastError)
                    ReclaimLedgerView(ledger: ledger, isStacked: layout.stacksStages)
                    scanCoverageSection
                    ModelFamilyReviewView(appHost: appHost, onCompare: { onRouteSelection(.compare) }, onReviewRemoval: { path in
                        Task {
                            familyTrashError = nil
                            appHost.analyzeReclaim()
                            await reclaim.previewLibraryTrash(path)
                            if let error = reclaim.libraryTrashError { familyTrashError = error }
                        }
                    })
                    suggestionsSection(models)
                    Divider()
                    quarantinedSection(models)
                    Divider()
                    SourceHistorySection(reclaim: reclaim, models: models, layout: layout)
                    Divider()
                    duplicatesSection
                }
                .frame(maxWidth: WorkbenchSize.Reclaim.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(WorkbenchSpacing.pageInset)
            }
            .defaultScrollAnchor(.top)
            .onChange(of: viewport.size.width, initial: true) { _, width in
                layout = ReclaimLayout(viewportWidth: width, previous: layout)
            }
        }
    }

    /// Route chrome shared by both tabs: rescan, analysis triggers and review sheets.
    private func chrome(_ content: some View) -> some View {
        content
        .toolbar {
            if isRouteActive {
                ToolbarItem(placement: .primaryAction) {
                    Button { appHost.library.requestRescan() } label: {
                        Label("Rescan library", systemImage: "arrow.clockwise")
                    }
                    .disabled(appHost.library.isScanning)
                    .help("Rescan library")
                }
            }
        }
        .onAppear {
            applyPendingHandoff()
            for trigger in ReclaimTriggers.onMount(hasScan: appHost.library.scanResult != nil, isScanning: appHost.library.isScanning) {
                switch trigger {
                case .analyze: analyze()
                case .refreshQuarantined: Task { await reclaim.refreshQuarantined() }
                case .rescan: appHost.library.requestRescan()
                }
            }
        }
        .onChange(of: appHost.handoffs[.openReclaim]) { _, request in
            if request != nil { applyPendingHandoff() }
        }
        .onChange(of: reclaim.cacheFindings.map { "\($0.kind)|\($0.path)|\($0.model ?? "")" }) { _, _ in
            Task { await inspectCacheFindings() }
        }
        .onChange(of: libraryGeneration) { reanalyzeIfNeeded() }
        .onChange(of: ReclaimFreshness.hasOpenPreview(reclaim)) { _, isOpen in
            if !isOpen { reanalyzeIfNeeded() }
        }
        .sheet(isPresented: Binding(get: { presentedSheets.contains(.moveToTrash) }, set: { if !$0 { reclaim.cancelTrash() } })) {
            if let plan = reclaim.trashPlan {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    Label("Move to Trash", systemImage: "trash").font(WorkbenchTypography.title)
                    Text(URL(fileURLWithPath: plan.record.from).lastPathComponent).font(WorkbenchTypography.emphasis)
                    Text(ByteCountFormatter.string(fromByteCount: plan.snapshot.bytes, countStyle: .file)).font(WorkbenchTypography.value)
                    Text("This item will leave quarantine. You can recover it from Trash in Finder; Put back here will no longer be available. Empty Trash in Finder to free disk space.")
                        .font(WorkbenchTypography.secondary)
                    Text((plan.snapshot.path as NSString).abbreviatingWithTildeInPath)
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).textSelection(.enabled)
                    HStack {
                        Button("Cancel") { reclaim.cancelTrash() }.keyboardShortcut(.cancelAction)
                        Spacer()
                        if reclaim.isApplying { ProgressView().controlSize(.small) }
                        Button("Move to Trash") { Task { await reclaim.confirmTrash() } }.buttonStyle(.workbenchPrimary)
                    }.disabled(reclaim.isApplying)
                }
                .padding(WorkbenchSpacing.lg).frame(width: 460)
                .interactiveDismissDisabled(reclaim.isApplying)
            }
        }
        .sheet(isPresented: Binding(get: { presentedSheets.contains(.quarantineFolder) }, set: { if !$0 { reclaim.cancelFolder() } })) {
            if let plan = reclaim.folderPlan {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    Label("Quarantine model folder", systemImage: "folder.badge.minus").font(WorkbenchTypography.title)
                    Text(URL(fileURLWithPath: plan.snapshot.path).lastPathComponent).font(WorkbenchTypography.emphasis)
                    Text("\(plan.snapshot.fileCount ?? 0) files · \(ByteCountFormatter.string(fromByteCount: plan.snapshot.bytes, countStyle: .file))").font(WorkbenchTypography.value)
                    Text("Review whether other tasks still need this model. The entire folder will move to quarantine; Put back restores it. Quarantine keeps it on disk until you move it to Trash and empty Trash in Finder.").font(WorkbenchTypography.secondary)
                    Text(plan.snapshot.path).font(WorkbenchTypography.value).textSelection(.enabled)
                    Text("Destination: \((plan.quarantineDir as NSString).abbreviatingWithTildeInPath)")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).textSelection(.enabled)
                    HStack {
                        Button("Cancel") { reclaim.cancelFolder() }.keyboardShortcut(.cancelAction)
                        Spacer()
                        if reclaim.isApplying { ProgressView().controlSize(.small) }
                        Button("Quarantine folder") { Task {
                            await reclaim.confirmFolder()
                            if reclaim.lastError == nil { appHost.library.requestRescan() }
                        } }.buttonStyle(.workbenchPrimary)
                    }.disabled(reclaim.isApplying)
                }.padding(WorkbenchSpacing.lg).frame(width: 480).interactiveDismissDisabled(reclaim.isApplying)
            }
        }
    }

    // MARK: - Analysis

    private func analyze() {
        appHost.analyzeReclaim()
        analyzedGeneration = libraryGeneration
    }

    private func reanalyzeIfNeeded() {
        guard ReclaimFreshness.shouldReanalyze(
            analyzed: analyzedGeneration,
            current: libraryGeneration,
            hasOpenPreview: ReclaimFreshness.hasOpenPreview(reclaim),
            hasUnreadMoves: !reclaim.lastMoves.isEmpty
        ) else { return }
        analyze()
    }

    // MARK: - Suggestions (Disk Pressure Advisor)

    private func suggestionsSection(_ models: [LibraryModel]) -> some View {
        let state = ReclaimSuggestionsState(
            opportunityCount: reclaim.opportunities.count,
            candidateCount: reclaim.sourceCandidates.count,
            lastMoveCount: reclaim.lastMoves.count,
            cacheAvailable: reclaim.doctorScan != nil,
            cacheFindingCount: reclaim.cacheFindings.count
        )
        let selection = effectiveSelection
        let primary = ReclaimProminence.primary(
            hasPlan: reclaim.plan != nil,
            hasSelection: !selection.isEmpty,
            hasPrunePreview: reclaim.cachePruneHash != nil
        )
        return WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                suggestionsHeader(state)
                Text("Review replacements by task. Preview GGUF files or local MLX folders before quarantining them, then use Trash when you are ready to remove them.")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if state.showsEmpty {
                    ReclaimDesignedState(symbol: "square.on.square", text: appHost.library.scanResult == nil || appHost.library.isScanning || appHost.library.scanError != nil
                        ? scanCoverage.emptyMessage : "No suggestions from this scan. Review Scan coverage for the checked folders and supported formats.")
                }
                ForEach(ReclaimSuggestionGroup.groups(reclaim.opportunities)) { group in
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        Text(group.kind.title)
                            .font(WorkbenchTypography.label)
                            .foregroundStyle(WorkbenchColor.muted)
                        ForEach(group.opportunities) { opportunity in
                            if let chain = opportunity.replacement {
                                ModelReplacementChainCard(chain: chain, onReviewFolder: { path in Task { await reclaim.previewFolder(path) } })
                            } else {
                                ReclaimSuggestionRowView(
                                    row: ReclaimSuggestionRow(opportunity, models: models),
                                    isCompact: layout.compactSuggestions,
                                    isSelected: opportunityBinding(opportunity.id)
                                )
                                if opportunity.kind == .crossRootDuplicate && !opportunity.actionable {
                                    duplicateFolderActions(opportunity.paths)
                                }
                            }
                        }
                    }
                }
                SourceCleanupSection(reclaim: reclaim, modelWorkflow: appHost.modelWorkflow, models: models, layout: layout, rescan: { appHost.library.requestRescan() })
                if !reclaim.cacheFindings.isEmpty { cacheFindingsView(models, primary: primary) }
                if !reclaim.opportunities.isEmpty { actionBar(primary: primary, selection: selection) }
                if state.showsMoveResults { moveResults }
                if let note = reclaim.cachePruneNote {
                    Text(note).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.accent)
                }
            }
        }
    }

    private func suggestionsHeader(_ state: ReclaimSuggestionsState) -> some View {
        Group {
            if layout.wrapsHeader {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    SectionTitle(text: "Suggestions")
                    ReclaimFlowLayout() { suggestionControls(state) }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                    SectionTitle(text: "Suggestions")
                    Spacer()
                    ReclaimFlowLayout() { suggestionControls(state) }
                }
            }
        }
    }

    @ViewBuilder
    private func suggestionControls(_ state: ReclaimSuggestionsState) -> some View {
        Button("Analyze") { analyze() }
            .buttonStyle(.bordered)
            .controlSize(.small)
        Button("Review model folder…") {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Review folder"
            panel.message = "Choose a local MLX model folder inside your configured scan roots. Shared Hugging Face cache snapshots are protected."
            panel.begin { response in
                guard response == .OK, let path = panel.url?.path else { return }
                Task { await reclaim.previewFolder(path) }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(WorkbenchColor.ink)
        .disabled(reclaim.isApplying)
        if state.showsCacheControls {
            Button("Check HF cache") { Task { await reclaim.checkCache() } }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(WorkbenchColor.ink)
        }
    }

    private func actionBar(primary: ReclaimAction?, selection: Set<String>) -> some View {
        Group {
            if layout.compactSuggestions {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    planSummary
                    HStack(spacing: WorkbenchSpacing.xs) { reclaimActions(primary: primary, selection: selection) }
                }
            } else {
                HStack(spacing: WorkbenchSpacing.xs) {
                    planSummary
                    Spacer()
                    reclaimActions(primary: primary, selection: selection)
                }
            }
        }
    }

    @ViewBuilder
    private var planSummary: some View {
        if let plan = reclaim.plan {
            Text("Quarantine \(plan.items.count) file(s) · \(ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file))")
                .font(WorkbenchTypography.tabular)
        }
    }

    @ViewBuilder
    private func reclaimActions(primary: ReclaimAction?, selection: Set<String>) -> some View {
        let actionableIDs = Set(reclaim.opportunities.filter(\.actionable).map(\.id))
        if !actionableIDs.isEmpty {
            Button(selection == actionableIDs ? "Clear selection" : "Select all actionable (\(actionableIDs.count))") {
                selectedOpportunities = selection == actionableIDs ? [] : actionableIDs
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        Button("Preview reclaim") { reclaim.preview(selected: selection) }
            .reclaimButtonStyle(.previewReclaim, primary: primary)
            .disabled(selection.isEmpty)
        if let plan = reclaim.plan {
            Button("Confirm quarantine") {
                Task {
                    await reclaim.confirm(previewHash: plan.previewHash)
                    selectedOpportunities = []
                }
            }
            .reclaimButtonStyle(.confirmQuarantine, primary: primary)
            .disabled(reclaim.isApplying)
            if let progress = reclaim.progressMessage { ProgressView(progress) }
        }
    }

    private var moveResults: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            ForEach(reclaim.lastMoves, id: \.path) { move in
                if let destination = move.destination {
                    Text("Moved \(URL(fileURLWithPath: move.path).lastPathComponent) → \((destination as NSString).abbreviatingWithTildeInPath)")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.success)
                } else {
                    Text("\(URL(fileURLWithPath: move.path).lastPathComponent): \(move.error ?? "failed")")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
                }
            }
        }
    }

    private func opportunityBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { selectedOpportunities.contains(id) },
            set: { isOn in
                if isOn { selectedOpportunities.insert(id) } else { selectedOpportunities.remove(id) }
            }
        )
    }

    // MARK: - HF-cache cleanup (diagnosed & Trash-backed)

    private func applyPendingHandoff() {
        guard let request = appHost.handoffs.take(.openReclaim) else { return }
        tab = request.tab
        if let findings = request.doctorFindings {
            reclaim.setCacheFindings(findings, diagnoses: request.diagnoses ?? [:])
            if (request.diagnoses ?? [:]).isEmpty {
                Task { await inspectCacheFindings() }
            }
        }
    }

    private func inspectCacheFindings() async {
        let findings = reclaim.cacheFindings
        guard !findings.isEmpty else {
            reclaim.setCacheFindings([], diagnoses: [:])
            return
        }
        let cacheRoot = appHost.selectedHFCache
        let models = appHost.library.snapshot?.models ?? []
        let installs = (try? await appHost.managedModels.records()) ?? []
        let protected = appHost.reclaimOwnership().paths
        let diagnoses = await WorkbenchIO.perform {
            HFCacheFindingInspector.inspect(
                findings: findings,
                hfCacheRoot: cacheRoot,
                models: models,
                managedInstalls: installs,
                protectedPaths: protected
            )
        }
        reclaim.setCacheFindings(findings, diagnoses: diagnoses)
    }

    private func cacheFindingsView(_ models: [LibraryModel], primary: ReclaimAction?) -> some View {
        let summary = ReclaimCacheSummary(findings: reclaim.cacheFindings)
        let diagnoses = reclaim.cacheDiagnoses
        let safeTrashCandidates = reclaim.cacheFindings.compactMap { finding -> HFCacheFindingDiagnosis? in
            let key = (finding.model ?? HFRepoID.forPath(finding.path) ?? finding.path).lowercased()
            guard let diag = diagnoses[key], diag.isSafeBatchTrashCandidate else { return nil }
            return diag
        }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text("Incomplete Hugging Face cache items")
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.muted)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: WorkbenchSpacing.sm) { cacheSummaryText(summary, safeTrashCandidates: safeTrashCandidates); Spacer(); pruneButton(primary: primary, safeTrashCandidates: safeTrashCandidates) }
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { cacheSummaryText(summary, safeTrashCandidates: safeTrashCandidates); pruneButton(primary: primary, safeTrashCandidates: safeTrashCandidates) }
            }
            DisclosureGroup("Incomplete cache items (\(summary.count))") {
                ForEach(reclaim.cacheFindings) { finding in
                    let name = ReclaimNames.resolve(paths: [finding.path], models: models)
                    let key = (finding.model ?? HFRepoID.forPath(finding.path) ?? finding.path).lowercased()
                    let diag = diagnoses[key]
                    let displaySize = finding.size ?? (diag.map { $0.totalBytes > 0 ? $0.totalBytes : nil } ?? nil)
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        HStack(spacing: WorkbenchSpacing.xs) {
                            Text(name.title).font(WorkbenchTypography.label).help(name.detail ?? finding.path)
                            if let diag {
                                Text(diag.badgeTitle)
                                    .font(WorkbenchTypography.metadata)
                                    .foregroundStyle(WorkbenchColor.accent)
                                    .padding(.horizontal, WorkbenchSpacing.xs)
                                    .padding(.vertical, WorkbenchSpacing.hairline)
                                    .background(WorkbenchColor.accent.opacity(WorkbenchTint.fill), in: Capsule())
                            }
                            Spacer()
                            Text(displaySize.map { ReclaimFormat.byteCount($0) } ?? "size not recorded")
                                .font(WorkbenchTypography.secondaryTabular).foregroundStyle(WorkbenchColor.muted)
                        }
                        if let diag {
                            Text(diag.explanation)
                                .font(WorkbenchTypography.secondary)
                                .foregroundStyle(WorkbenchColor.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(((diag?.cachePath ?? finding.path) as NSString).abbreviatingWithTildeInPath)
                            .font(WorkbenchTypography.compactValue).foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(diag?.cachePath ?? finding.path)
                    }.padding(.vertical, WorkbenchSpacing.xxxs)
                }
            }.font(WorkbenchTypography.secondary)
        }
    }

    private func cacheSummaryText(_ summary: ReclaimCacheSummary, safeTrashCandidates: [HFCacheFindingDiagnosis]) -> some View {
        let totalSafeBytes = safeTrashCandidates.reduce(Int64(0)) { $0 + $1.totalBytes }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
            Text(safeTrashCandidates.isEmpty ? summary.text : "\(summary.count) flagged · \(safeTrashCandidates.count) safe to Trash (\(ReclaimFormat.byteCount(totalSafeBytes)))")
                .font(WorkbenchTypography.secondaryTabular)
            Text(safeTrashCandidates.isEmpty ? "Moves safe items to macOS Trash after review" : "Intact revision-pinned and protected items are excluded.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
        }
    }

    @ViewBuilder
    private func pruneButton(primary: ReclaimAction?, safeTrashCandidates: [HFCacheFindingDiagnosis]) -> some View {
        if !safeTrashCandidates.isEmpty {
            Button("Move safe items to Trash…") {
                pendingCacheTrashTargets = safeTrashCandidates
            }
            .buttonStyle(.borderedProminent)
            .disabled(reclaim.isApplying)
        } else if reclaim.cachePruneHash == nil {
            Button("Preview prune") { Task { await reclaim.previewCachePrune() } }
                .buttonStyle(.bordered)
        } else {
            Button("Confirm prune") { Task { await reclaim.confirmCachePrune() } }
                .reclaimButtonStyle(.confirmPrune, primary: primary)
        }
    }

    private func cacheTrashConfirmationSheet(_ targets: [HFCacheFindingDiagnosis]) -> some View {
        let totalBytes = targets.reduce(Int64(0)) { $0 + $1.totalBytes }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Label("Move incomplete caches to Trash?", systemImage: "trash").font(WorkbenchTypography.title)
            Text("Moves \(ReclaimFormat.count(targets.count, "cache folder")) (\(ReclaimFormat.byteCount(totalBytes))) to the macOS Trash. Intact pinned-revision downloads and protected models are untouched.")
                .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    ForEach(targets, id: \.repo) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                                Text(item.repo).font(WorkbenchTypography.emphasis)
                                if let path = item.cachePath {
                                    Text((path as NSString).abbreviatingWithTildeInPath)
                                        .font(WorkbenchTypography.compactValue).foregroundStyle(WorkbenchColor.muted).textSelection(.enabled)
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
                Button("Cancel") { pendingCacheTrashTargets = nil }.keyboardShortcut(.cancelAction).disabled(reclaim.isApplying)
                Spacer()
                Button("Move to Trash", role: .destructive) {
                    Task {
                        guard let cacheRoot = appHost.selectedHFCache else {
                            reclaim.reportError("No Hugging Face cache folder is selected.")
                            pendingCacheTrashTargets = nil
                            return
                        }
                        _ = await reclaim.trashCacheRepositories(targets, hfCacheRoot: cacheRoot)
                        pendingCacheTrashTargets = nil
                        appHost.library.requestRescan()
                    }
                }
                .buttonStyle(.workbenchPrimary)
                .disabled(reclaim.isApplying)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(width: 520)
        .interactiveDismissDisabled(reclaim.isApplying)
    }

    // MARK: - Quarantine ledger (review + put back)

    private func quarantinedSection(_ models: [LibraryModel]) -> some View {
        let total = reclaim.quarantined.count
        let visible = reclaim.quarantined.prefix(showAllQuarantined ? total : Self.recentQuarantineCount)
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack(spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Quarantine")
                Spacer()
                if !reclaim.quarantined.isEmpty {
                    Button("Reveal folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appHost.config.quarantineDir)])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Put all back") {
                        let items = reclaim.quarantined
                        Task {
                            for item in items {
                                await reclaim.restore(item)
                                if reclaim.lastError != nil { break }
                            }
                            appHost.library.requestRescan()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(reclaim.isApplying)
                }
                Text(ReclaimFormat.count(total, "file")).font(WorkbenchTypography.secondaryTabular).foregroundStyle(WorkbenchColor.muted)
            }
            Text("Put files back, or move them to macOS Trash after review. Quarantine keeps the files on disk; empty Trash in Finder to free space.")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            ErrorBanner(text: reclaim.quarantineHistoryProblem)
            if reclaim.quarantined.isEmpty {
                ReclaimDesignedState(symbol: "tray", text: "Nothing is currently in quarantine.")
            } else {
                ForEach(visible, id: \.to) { record in
                    ReclaimQuarantineRowView(
                        row: ReclaimQuarantineRow(record, models: models),
                        isCompact: layout.compactQuarantine,
                        isBusy: reclaim.isApplying,
                        onReveal: {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.to)])
                        },
                        onPutBack: { Task { await reclaim.restore(record); if reclaim.lastError == nil { appHost.library.requestRescan() } } },
                        onTrash: { Task { await reclaim.previewTrash(record) } }
                    )
                }
                if total > Self.recentQuarantineCount {
                    Button(showAllQuarantined ? "Show recent files" : "Show all \(total) files") { showAllQuarantined.toggle() }
                }
            }
            if let note = reclaim.trashNote { Text(note).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.success) }
        }
    }

    // MARK: - Duplicate groups

    private var scanCoverageSection: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Label(scanCoverage.heading, systemImage: "folder.badge.questionmark")
                .font(WorkbenchTypography.label)
                .accessibilityIdentifier("reclaim-scan-status")
            if let generatedAt = libraryGeneration {
                Text(generatedAt, format: .dateTime.year().month().day().hour().minute())
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            DisclosureGroup("Scan coverage") {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    if let roots = scanRoots {
                        scanRootList("GGUF folders", paths: roots.gguf)
                        scanRootList("MLX folders", paths: roots.mlx)
                    } else {
                        Text("Scanned folders are not available.")
                    }
                    Text(ReclaimScanCoverage.limitations)
                        .fixedSize(horizontal: false, vertical: true)
                }.font(WorkbenchTypography.secondary).padding(.top, WorkbenchSpacing.xs)
            }
            Button("Review scan folders…") { onRouteSelection(.settings) }
                .buttonStyle(.bordered).tint(WorkbenchColor.ink)
                .controlSize(.small).accessibilityIdentifier("reclaim-review-scan-folders")
        }
    }

    private func scanRootList(_ title: String, paths: [String]) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
            Text(title).font(WorkbenchTypography.label)
            if paths.isEmpty { Text("No folders recorded") }
            ForEach(Array(paths.enumerated()), id: \.offset) { _, path in
                Text(path).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func duplicateFolderActions(_ paths: [String]) -> some View {
        let localFolders = paths.filter { path in
            HFRepoID.forPath(path) == nil && appHost.library.scanResult?.outputs.contains(where: { $0.path == path }) == true
        }
        return ForEach(localFolders, id: \.self) { path in
            HStack {
                if localFolders.count > 1 {
                    Text(URL(fileURLWithPath: path).lastPathComponent)
                        .font(WorkbenchTypography.secondary).lineLimit(1).truncationMode(.middle)
                }
                Button("Review folder…") { Task { await reclaim.previewFolder(path) } }
                    .controlSize(.small).disabled(reclaim.isApplying)
                    .help("Review \(path) before moving it to quarantine.")
                    .accessibilityIdentifier("review-duplicate-folder")
            }
        }
    }

    private var duplicatesSection: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if appHost.library.isScanning {
                ProgressView("Scanning…")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            if groups.isEmpty {
                SectionTitle(text: "Duplicate groups")
                if !appHost.library.isScanning {
                    ReclaimDesignedState(symbol: "square.on.square", text: scanCoverage.emptyMessage)
                }
            } else {
                DisclosureGroup("Duplicate groups (\(groups.count))", isExpanded: $showsDuplicates) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                        ForEach(groups) { group in groupRow(group) }
                    }.padding(.top, WorkbenchSpacing.xs)
                }.font(WorkbenchTypography.emphasis)
            }
        }
    }

    private func groupRow(_ group: DuplicateGroup) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(group.modelKey ?? group.id).font(WorkbenchTypography.label)
                Spacer()
                if let reclaimable = group.reclaimableBytes {
                    Text(group.kind == "variant" ? "Different variants" : "Copy size: \(ByteCountFormatter.string(fromByteCount: reclaimable, countStyle: .file))")
                        .font(WorkbenchTypography.secondaryTabular)
                }
            }
            Text(group.kind == "variant"
                 ? "Different quantizations or variants; no removal recommendation."
                 : "Matching model weights reported by the scan. Copy size is a logical file size; disk savings depend on shared storage and the folder review.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(group.sources, id: \.self) { path in
                HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
                    Image(systemName: "doc")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                    Text(path)
                        .font(WorkbenchTypography.compactValue)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(path)
                    Spacer()
                    if group.keep == path {
                        Text("keep").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.accent)
                    }
                }
            }
            if let redundant = group.redundant, !redundant.isEmpty {
                Text("\(redundant.count) redundant")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
            }
        }
    }
}
