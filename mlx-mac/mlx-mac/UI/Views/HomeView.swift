import AppKit
import SwiftUI

enum HomeNextActionKind: Equatable { case configure, scan, activity, prepare(String), run(String), openModel(String), library }

struct HomeNextAction: Equatable {
    let kind: HomeNextActionKind
    let title: String
    let reason: String
    let route: String

    /// The verb phrase for the one button; mirrors what `HomeView.perform` does.
    var buttonTitle: String {
        switch kind {
        case .configure: return route == AppRoute.health.rawValue ? "Open Health" : "Open Settings"
        case .scan: return "Open Library"
        case .activity: return "Open Activity"
        case .prepare: return "Convert"
        case .run: return "Serving"
        case .openModel: return "Open Library"
        case .library: return route == AppRoute.reclaim.rawValue ? "Open Disk space" : "Open Library"
        }
    }

    static func derive(workflow: ConversionWorkflow, snapshot: LibrarySnapshot?, rootsConfigured: Bool, isScanning: Bool, lastError: String?, agentReady: Bool, convertRuntimeReady: Bool, serveRuntimeReady: Bool, reclaimableBytes: Int64 = 0, diskFreeFraction: Double? = nil, selectedModelPath: String? = nil) -> HomeNextAction {
        if workflow.state == .queued || workflow.state == .running { return .init(kind: .activity, title: "Monitor conversion", reason: "A conversion is \(workflow.state.rawValue); Activity has the authoritative receipt and live status.", route: AppRoute.activity.rawValue) }
        if workflow.state == .verifying { return .init(kind: .activity, title: "Verify conversion output", reason: "The canary suite is checking the MLX output before it is marked verified.", route: AppRoute.activity.rawValue) }
        if workflow.state == .verificationFailed { return .init(kind: .activity, title: "Resolve verification failure", reason: workflow.errorMessage ?? "The converted output failed the canary suite; Activity has the failing evidence.", route: AppRoute.activity.rawValue) }
        if workflow.state == .failed { return .init(kind: .activity, title: "Resolve conversion failure", reason: workflow.errorMessage ?? workflow.message ?? "The current conversion needs attention in Activity.", route: AppRoute.activity.rawValue) }
        if let selectedModelPath, !selectedModelPath.isEmpty {
            guard agentReady else {
                return .init(kind: .configure, title: "Configure mlx-agent", reason: "The local agent is unavailable; Settings contains the path needed for scan, convert, and serving.", route: AppRoute.settings.rawValue)
            }
            if let error = lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
                return .init(kind: .scan, title: "Resolve the library scan", reason: error, route: AppRoute.library.rawValue)
            }
            guard !isScanning, let snapshot else {
                return .init(kind: .scan, title: isScanning ? "View library scan" : "Scan the model library",
                             reason: "Refresh the Library before choosing the selected model's next action.", route: AppRoute.library.rawValue)
            }
            guard let selected = snapshot.models.first(where: { $0.item.path == selectedModelPath || $0.outputPaths.contains(selectedModelPath) }) else {
                return .init(kind: .library, title: "Review model selection", reason: "The selected model is no longer in the latest Library snapshot. Choose an available model in Library.", route: AppRoute.library.rawValue)
            }
            return selectedAction(for: selected, convertRuntimeReady: convertRuntimeReady, serveRuntimeReady: serveRuntimeReady)
        }
        if let snapshot, let path = workflow.completedModelPath, !path.isEmpty {
            let completed = snapshot.models.first(where: { $0.item.path == path || $0.outputPaths.contains(path) })
            guard workflow.state == .completed || workflow.state == .verified, let completed, completed.readiness == .ready else { return .init(kind: .activity, title: "Reconcile completed output", reason: "The completed workflow no longer matches a ready model in the current Library snapshot.", route: AppRoute.activity.rawValue) }
            if !ModelTaskPresentation.supportsEndpoint(completed) {
                let type = completed.item.task?.type ?? .other
                let reason = type == .imageGeneration
                    ? "Conversion completed; generate images from the model's Library inspector."
                    : "Conversion completed; \(type.title.lowercased()) models are used from the Library inspector, not served."
                return .init(kind: .openModel(completed.item.path), title: "Open the completed model", reason: reason, route: AppRoute.library.rawValue)
            }
            // Declared backends and Strata have their own execution environment.
            // The serving preview still checks that environment before confirmation.
            let canPreviewRuntime = completed.item.backend?.installed
                ?? (completed.item.servingRuntime == "strata" || serveRuntimeReady)
            guard agentReady && canPreviewRuntime else {
                let reason: String
                if let backend = completed.item.backend, !backend.installed {
                    reason = "The model's \(backend.id) backend is not installed. Review optional backends in Health."
                } else {
                    reason = "The model is complete, but the agent or serving runtime is unavailable. Health shows which link is broken."
                }
                return .init(kind: .configure, title: "Repair the Serving runtime", reason: reason, route: AppRoute.health.rawValue)
            }
            return .init(kind: .run(path), title: "Serve completed model", reason: "Conversion completed and the selected MLX output is ready for a serve preview.", route: AppRoute.run.rawValue)
        }
        guard rootsConfigured else { return .init(kind: .configure, title: "Configure model roots", reason: "No GGUF or MLX roots are configured, so the library has nowhere to scan.", route: AppRoute.settings.rawValue) }
        guard agentReady else { return .init(kind: .configure, title: "Configure mlx-agent", reason: "The local agent is unavailable; Settings contains the path needed for scan, convert, and serving.", route: AppRoute.settings.rawValue) }
        if let error = lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty { return .init(kind: .scan, title: "Resolve the library scan", reason: error, route: AppRoute.library.rawValue) }
        guard let snapshot else { return .init(kind: .scan, title: isScanning ? "View library scan" : "Scan the model library", reason: isScanning ? "The first authoritative library scan is in progress." : "No successful library snapshot exists yet.", route: AppRoute.library.rawValue) }
        if let source = snapshot.models.first(where: { $0.readiness == .needsConversion }) {
            guard convertRuntimeReady else { return .init(kind: .configure, title: "Repair the Convert runtime", reason: "A GGUF source needs conversion, but the conversion runtime is unavailable. Health shows which link is broken.", route: AppRoute.health.rawValue) }
            return .init(kind: .prepare(source.item.path), title: "Convert a GGUF model", reason: "The latest Library snapshot contains a GGUF source that needs MLX conversion.", route: AppRoute.prepare.rawValue)
        }
        if reclaimableBytes >= ReclaimAdvisor.badgeThresholdBytes, let free = diskFreeFraction, free < 0.15 { let amount = ByteCountFormatter.string(fromByteCount: reclaimableBytes, countStyle: .file); return .init(kind: .library, title: "Reclaim " + amount + " of disk", reason: "Reclaimable storage exceeds the threshold and the disk is under 15% free. Disk space ranks evidence; quarantine moves, never deletes.", route: AppRoute.reclaim.rawValue) }
        let reason: String
        if snapshot.models.isEmpty { reason = "The latest scan found no local models." }
        else if snapshot.models.contains(where: { $0.readiness == .ready }) {
            reason = "The latest scan found ready models. Choose one in Library to see its available actions."
        } else { reason = "The latest scan found models, but none are currently ready to serve or convert." }
        return .init(kind: .library, title: "Review the model library", reason: reason, route: AppRoute.library.rawValue)
    }
    private static func selectedAction(for model: LibraryModel, convertRuntimeReady: Bool, serveRuntimeReady: Bool) -> HomeNextAction {
        let path = model.item.path
        let name = model.displayName
        switch model.readiness {
        case .needsConversion:
            guard convertRuntimeReady else {
                return .init(kind: .configure, title: "Repair the Convert runtime", reason: "\(name) needs conversion, but the conversion runtime is unavailable. Review its setup in Health.", route: AppRoute.health.rawValue)
            }
            return .init(kind: .prepare(path), title: "Convert selected model", reason: "\(name) needs MLX conversion. Review its conversion plan in Convert.", route: AppRoute.prepare.rawValue)
        case .ready:
            if model.item.backend?.installed == false {
                return .init(kind: .openModel(path), title: "Repair the selected model's runtime", reason: "\(name) needs its declared backend. Open the model in Library to review runtime repair.", route: AppRoute.library.rawValue)
            }
            guard ModelTaskPresentation.supportsEndpoint(model) else {
                let reason = model.item.task?.type == .speculativeDraft
                    ? "\(name) is a speculative drafter that runs alongside its target model. Review its target in Library."
                    : "\(name) is ready. Open its Library inspector for its available tasks and comparison actions."
                return .init(kind: .openModel(path), title: "Open selected model", reason: reason, route: AppRoute.library.rawValue)
            }
            let canPreviewRuntime = model.item.backend?.installed ?? (model.item.servingRuntime == "strata" || serveRuntimeReady)
            guard canPreviewRuntime else {
                return .init(kind: .configure, title: "Repair the Serving runtime", reason: "\(name) needs the serving runtime. Review its setup in Health before previewing Serving.", route: AppRoute.health.rawValue)
            }
            return .init(kind: .run(path), title: "Serve selected model", reason: "\(name) is ready for a serve preview. Review the runtime, memory fit and port in Serving.", route: AppRoute.run.rawValue)
        case .needsRuntime:
            return .init(kind: .openModel(path), title: "Repair the selected model's runtime", reason: "\(name) is marked \(model.readiness.title). Open the model in Library to review runtime repair.", route: AppRoute.library.rawValue)
        case .companion:
            return .init(kind: .openModel(path), title: "Open selected model", reason: "\(name) runs beside its base model. Its Library inspector offers the base model action.", route: AppRoute.library.rawValue)
        case .incompleteCache, .unsupported, .duplicate, .quarantined:
            return .init(kind: .openModel(path), title: "Review selected model", reason: "\(name) is marked \(model.readiness.title). Review its details in Library before choosing another action.", route: AppRoute.library.rawValue)
        }
    }
}

enum ModelFlightStage: String, CaseIterable, Identifiable {
    case discovered, prepared, verified, measured, serving
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbolName: String { switch self { case .discovered: return "scope"; case .prepared: return "shippingbox"; case .verified: return "checkmark.shield"; case .measured: return "chart.bar"; case .serving: return "antenna.radiowaves.left.and.right" } }
}

enum ModelFlightStageState: Equatable {
    case pending, active, complete, attention, failed

    var label: String {
        switch self {
        case .pending: return "Pending"
        case .active: return "In progress"
        case .complete: return "Complete"
        case .attention: return "Attention"
        case .failed: return "Failed"
        }
    }
}

struct ModelFlightStagePresentation: Equatable, Identifiable {
    let stage: ModelFlightStage
    let state: ModelFlightStageState
    let detail: String
    var id: ModelFlightStage { stage }
}

/// Pure Overview presentation state. Success is only derived from current
/// snapshot/readiness, exact verification evidence, completed measured results,
/// and endpoint state plus authoritative running server receipts.
struct ModelFlightPathPresentation: Equatable {
    let modelPath: String?
    let stages: [ModelFlightStagePresentation]

    static func selectedModel(in snapshot: LibrarySnapshot?, selectedModelPath: String?) -> LibraryModel? {
        guard let selectedModelPath, !selectedModelPath.isEmpty else { return nil }
        return snapshot?.models.first {
            $0.item.path == selectedModelPath || $0.outputPaths.contains(selectedModelPath)
        }
    }

    static func derive(model: LibraryModel?, verification: VerificationStatus, completedRuns: [ComparisonRun], endpointState: EndpointState, servers: [ServerInfo]) -> Self {
        guard let model else { return .init(modelPath: nil, stages: ModelFlightStage.allCases.map { .init(stage: $0, state: .pending, detail: "Awaiting a model in the current Library snapshot.") }) }
        let path = model.item.path
        let signature = model.item.signature
        let prepared = model.readiness == .ready
        let verificationState: ModelFlightStageState
        let verificationDetail: String
        switch verification {
        case .verified:
            verificationState = .complete
            verificationDetail = "Canary report matches this model signature."
        case .failed(let report):
            verificationState = .failed
            verificationDetail = report.outcome.summary
        case .keptAnyway:
            verificationState = .attention
            verificationDetail = "The model was kept despite failed verification."
        case .stale:
            verificationState = .attention
            verificationDetail = "Verification evidence is stale for this model or environment."
        case .unverified:
            verificationState = .pending
            verificationDetail = "No matching successful canary report yet."
        case .inProgress:
            verificationState = .active
            verificationDetail = "The canary suite is running."
        }
        let hasSignature = signature.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let measured = hasSignature && completedRuns.contains { run in
            run.state == .completed && run.effectiveMode.supports(model.item) && run.results.contains { result in
                result.modelPath == path && result.modelSignature == signature && result.error == nil
                    && run.metricValue(of: result) != nil && result.samples.contains { $0.error == nil }
            }
        }
        let serverConfirms = servers.contains { $0.state?.lowercased() == "running" && $0.matchesUnadaptedModel(path) }
        let stateConfirms: Bool
        if case .running(let servedPath, _) = endpointState { stateConfirms = HFRepoID.matches(servedPath, path) } else { stateConfirms = false }
        let serving = serverConfirms && stateConfirms
        var stages: [ModelFlightStagePresentation] = [
            .init(stage: .discovered, state: .complete, detail: "Present in the latest Library snapshot."),
            .init(stage: .prepared, state: prepared ? .complete : .pending, detail: prepared ? "Library readiness is Ready." : "Library readiness is \(model.readiness.title).")
        ]
        if model.item.task?.type.hasCanary ?? true {
            stages.append(.init(stage: .verified, state: verificationState, detail: verificationDetail))
        }
        if ComparisonMode.preferred(for: model.item) != nil {
            stages.append(.init(stage: .measured, state: measured ? .complete : .pending,
                detail: measured ? "Measured in a completed comparison matching this model."
                    : "Open Compare to run and measure this model."))
        }
        if ModelTaskPresentation.supportsEndpoint(model) {
            stages.append(.init(stage: .serving, state: serving ? .complete : .pending,
                detail: serving ? "Endpoint is running and confirmed for this model."
                    : "Not serving yet. Open Serving to configure or start an endpoint."))
        }
        return .init(modelPath: path, stages: stages)
    }
}

struct HomeView: View {
    let appHost: AppHost
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator
    @ObservedObject private var watch: WatchCoordinator
    @ObservedObject private var modelUpdates: ModelUpdateCoordinator
    @ObservedObject private var usage: UsageTracker
    @ObservedObject private var reclaim: ReclaimCoordinator
    @ObservedObject private var verification: VerificationCoordinator
    @ObservedObject private var comparison: ComparisonCoordinator
    @ObservedObject private var endpoint: EndpointSupervisor
    private let onRouteSelection: (AppRoute) -> Void
    @Environment(\.openWindow) private var openWindow
    @State private var contentWidth = WorkbenchSize.assumedContentWidth
    @State private var diskFreeFraction: Double?
    @State private var recommendationRows: [OverviewRecommendationRow] = []

    init(appHost: AppHost, onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _watch = ObservedObject(wrappedValue: appHost.watch)
        _modelUpdates = ObservedObject(wrappedValue: appHost.modelUpdates)
        _usage = ObservedObject(wrappedValue: appHost.usage)
        _reclaim = ObservedObject(wrappedValue: appHost.reclaim)
        _verification = ObservedObject(wrappedValue: appHost.verification)
        _comparison = ObservedObject(wrappedValue: appHost.comparison)
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        self.onRouteSelection = onRouteSelection
    }

    private var ggufRoots: [String] {
        if let roots = appHost.library.scanResult?.roots?.gguf, !roots.isEmpty { return roots }
        return appHost.config.ggufRoots
    }

    private var mlxRoots: [String] {
        appHost.library.scanResult?.roots?.mlx ?? appHost.config.mlxRoots
    }

    private var agentReady: Bool {
        if case .ready = appHost.agentHealth { return true }
        return false
    }

    private var nextAction: HomeNextAction {
        HomeNextAction.derive(
            workflow: modelWorkflow.workflow,
            snapshot: appHost.library.snapshot,
            rootsConfigured: !ggufRoots.isEmpty || !mlxRoots.isEmpty || !appHost.config.outputDir.isEmpty,
            isScanning: appHost.library.isScanning,
            lastError: appHost.lastError,
            agentReady: agentReady,
            convertRuntimeReady: appHost.runtimeReport.convert.ok,
            serveRuntimeReady: appHost.runtimeReport.serve.ok,
            reclaimableBytes: appHost.reclaim.totalReclaimableBytes,
            diskFreeFraction: diskFreeFraction,
            selectedModelPath: appHost.selectedModelPath
        )
    }

    private var selectedModel: LibraryModel? {
        ModelFlightPathPresentation.selectedModel(
            in: appHost.library.snapshot,
            selectedModelPath: appHost.selectedModelPath
        )
    }

    private var flightPath: ModelFlightPathPresentation {
        let model = selectedModel
        let verification = model.map {
            appHost.verification.status(for: $0.item.path, signature: $0.item.signature)
        } ?? .unverified
        return .derive(
            model: model,
            verification: verification,
            completedRuns: appHost.comparison.runs,
            endpointState: appHost.endpoint.state,
            servers: modelWorkflow.servers
        )
    }

    private var layoutMode: OverviewLayoutMode {
        OverviewLayoutMode(contentWidth: contentWidth)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = min(WorkbenchSize.contentMaxWidth, max(0, proxy.size.width - WorkbenchSpacing.pageInset * 2))
            ScrollView {
                regions
                    .frame(width: width, alignment: .leading)
                    .padding(WorkbenchSpacing.pageInset)
                    .frame(maxWidth: .infinity)
            }
            .preference(key: OverviewContentWidthKey.self, value: width)
        }
        .onPreferenceChange(OverviewContentWidthKey.self) {
            if contentWidth != $0 { contentWidth = $0 }
        }
        .task {
            let fraction = await Task.detached(priority: .utility) { DiskProbe.freeFraction() }.value
            if !Task.isCancelled { diskFreeFraction = fraction }
        }
        .task(id: appHost.recommendationsKey) { await refreshRecommendations() }
        .onAppear { appHost.analyzeReclaim() }
    }

    private var regions: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
            hero
            if let free = diskFreeFraction, free < 0.15, appHost.reclaim.totalReclaimableBytes >= ReclaimAdvisor.badgeThresholdBytes {
                let amount = ByteCountFormatter.string(fromByteCount: appHost.reclaim.totalReclaimableBytes, countStyle: .file)
                InlineMessage(
                    kind: .warning,
                    text: "Free disk space is below 15%. Reclaim \(amount) safely via Quarantine.",
                    action: (title: "Open Disk space", perform: { onRouteSelection(.reclaim) })
                )
            }
            ErrorBanner(text: watch.persistenceError)
            ErrorBanner(text: watch.upstreamIssue)
            if appHost.config.watchEnabled {
                WorkbenchSurface {
                    HStack {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                            Text("Model update checks").font(WorkbenchTypography.section).foregroundStyle(WorkbenchColor.ink)
                            Group {
                                if watch.isChecking {
                                    Text("Checking for updates…")
                                } else if watch.upstreamCheckFailed {
                                    if let checked = watch.lastUpstreamSuccessAt {
                                        Text("Check unavailable · Last successful check \(checked.formatted(date: .abbreviated, time: .shortened))")
                                    } else {
                                        Text("Check unavailable · No successful check recorded")
                                    }
                                } else if let checked = watch.lastUpstreamSuccessAt {
                                    Text("Last successful check \(checked.formatted(date: .abbreviated, time: .shortened))")
                                } else {
                                    Text("No successful check recorded")
                                }
                            }
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                        }
                        Spacer()
                        Button("Check now") { Task { await watch.checkNow() } }
                            .disabled(watch.isChecking || watch.isLoadingHistory)
                            .accessibilityIdentifier("watch-check-now")
                    }
                }
            }
            ErrorBanner(text: usage.persistenceError)
            FlightPathPanel(
                model: selectedModel,
                models: appHost.library.snapshot?.models ?? [],
                flightPath: flightPath,
                showsStateText: OverviewLayoutMode.showsStageState(contentWidth: contentWidth),
                chooseModel: { onRouteSelection(.library) },
                onSelectModel: { appHost.selectedModelPath = $0 },
                onSelectStage: { stage in
                    switch stage {
                    case .discovered: onRouteSelection(.library)
                    case .prepared:
                        onRouteSelection(selectedModel?.readiness == .ready ? .library : .prepare)
                    case .verified:
                        if let model = selectedModel, model.readiness == .ready,
                           VerificationCoordinator.supportsVerification(for: model.item.task?.type),
                           verification.activeModelPath == nil {
                            verification.enqueue(modelPath: model.item.path, signature: model.item.signature)
                        } else {
                            onRouteSelection(.library)
                        }
                    case .measured:
                        if let model = selectedModel, let request = ComparisonModelRequest(model: model, promptSetID: nil) {
                            appHost.handoffs.send(request, as: .compareModel)
                        }
                        onRouteSelection(.compare)
                    case .serving:
                        if let model = selectedModel, model.readiness == .ready {
                            appHost.modelWorkflow.prepareServe(model: model)
                        }
                        onRouteSelection(.run)
                    }
                }
            )
            LibraryStrip(
                presentation: LibraryStripPresentation(
                    snapshot: appHost.library.snapshot,
                    rootCount: ggufRoots.count + mlxRoots.count,
                    reclaimableBytes: appHost.reclaim.totalReclaimableBytes,
                    runs: appHost.comparison.runs
                ),
                showsCaptions: OverviewLayoutMode.showsTileCaptions(contentWidth: contentWidth),
                open: openStripDestination
            )
            if !appHost.runtimeReport.ok {
                runtimeWarning
            }
            lowerRow
        }
    }

    @ViewBuilder
    private var hero: some View {
        let action = nextAction
        let nextStepWidth = min(WorkbenchSize.nextStepMaximum, max(WorkbenchSize.nextStepMinimum, contentWidth * 0.4))
        let instrumentWidth = layoutMode.heroIsSideBySide
            ? contentWidth - nextStepWidth - WorkbenchSpacing.md : contentWidth
        let instrument = ModelBudgetInstrument(
            resources: appHost.resources,
            reserveGB: appHost.config.fitReserveGB,
            model: selectedModel,
            hardware: appHost.hardwareProfile,
            availableWidth: instrumentWidth
        )
        let nextStep = NextStepPanel(action: action) { perform(action) }
        if layoutMode.heroIsSideBySide {
            HStack(alignment: .top, spacing: WorkbenchSpacing.md) {
                instrument
                    .frame(width: instrumentWidth)
                nextStep
                    .frame(width: nextStepWidth)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                instrument
                nextStep
            }
        }
    }

    private var runtimeWarning: some View {
        let broken = [
            appHost.runtimeReport.convert.ok ? nil : "Convert",
            appHost.runtimeReport.serve.ok ? nil : "Serving",
        ].compactMap { $0 }
        let detail = broken.isEmpty
            ? "Base runtime setup needs attention."
            : "Base runtime setup needs attention for " + broken.joined(separator: " and ") + "."
        return InlineMessage(
            kind: .warning,
            text: detail,
            action: (title: "Open Health", perform: { onRouteSelection(.health) })
        )
    }

    @ViewBuilder
    private var lowerRow: some View {
        let alerts = watch.activeAlerts
        let rows = recommendationRows
        if layoutMode.usesTwoColumnLowerRow && !alerts.isEmpty && !rows.isEmpty {
            HStack(alignment: .top, spacing: WorkbenchSpacing.lg) {
                alertsPanel(alerts)
                RecommendationsPanel(rows: rows) { path in
                    appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
                    onRouteSelection(.library)
                }
            }
        } else if !alerts.isEmpty || !rows.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                if !alerts.isEmpty { alertsPanel(alerts) }
                if !rows.isEmpty {
                    RecommendationsPanel(rows: rows) { path in
                        appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
                        onRouteSelection(.library)
                    }
                }
            }
        }
    }

    private func alertsPanel(_ alerts: [WatchAlert]) -> some View {
        WatchAlertsPanel(
            alerts: alerts,
            onAction: { kind, alert in perform(kind, on: alert) },
            onSnooze: { watch.snooze($0.id) },
            onMute: { watch.mute($0.id) }
        )
    }

    private func refreshRecommendations() async {
        var rows: [OverviewRecommendationRow] = []
        for useCase in UseCase.allCases {
            guard !Task.isCancelled else { return }
            guard let recommendation = await appHost.recommendations(for: useCase).first,
                  let model = appHost.model(for: recommendation) else { continue }
            rows.append(OverviewRecommendationRow(
                useCase: useCase.title,
                modelName: model.displayName,
                confidence: recommendation.confidence.title,
                reason: recommendation.reasons.first?.message ?? "Ranked from the current local snapshot.",
                modelPath: model.item.path
            ))
        }
        if !Task.isCancelled { recommendationRows = rows }
    }

    private func openStripDestination(_ index: Int) {
        let routes: [AppRoute] = [.library, .reclaim, .compare]
        guard routes.indices.contains(index) else { return }
        onRouteSelection(routes[index])
    }

    private func perform(_ action: WatchAlertPresentation.ActionKind, on alert: WatchAlert) {
        switch action {
        case .addFromHuggingFace(let repo):
            appHost.intake.open(with: repo)
            openWindow(id: IntakeWindow.id)
        case .reviewModelUpdate(let repo):
            Task { await modelUpdates.begin(repo: repo, alertID: alert.id) }
        case .openOnHuggingFace(let repo):
            if let url = URL(string: "https://huggingface.co/\(repo)") { NSWorkspace.shared.open(url) }
        case .reverify:
            watch.act(on: alert.id)
        }
    }

    private func perform(_ action: HomeNextAction) {
        switch action.kind {
        case .run(let path):
            appHost.selectedModelPath = path
            if let model = appHost.library.snapshot?.models.first(where: { $0.item.path == path || $0.outputPaths.contains(path) }) {
                modelWorkflow.prepareServe(model: model, exactPath: path)
            }
        case .prepare(let path):
            appHost.selectedModelPath = path
            if let model = appHost.library.snapshot?.models.first(where: { $0.item.path == path }) {
                modelWorkflow.inspect(source: model.item, snapshot: appHost.library.snapshot, qBits: appHost.config.qBits)
            }
        case .openModel(let path):
            appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
        case .configure, .scan, .activity, .library:
            break
        }
        onRouteSelection(AppRoute(rawID: action.route))
    }
}
