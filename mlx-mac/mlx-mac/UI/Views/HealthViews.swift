import AppKit
import SwiftUI

// MARK: - Tone

extension HealthTone {
    var color: Color {
        switch self {
        case .positive: return WorkbenchColor.success
        case .negative: return WorkbenchColor.failure
        case .pending: return WorkbenchColor.muted
        case .caution: return WorkbenchColor.warning
        }
    }
}

extension View {
    /// The one prominent control of a region gets the filled style; the others are bordered.
    @ViewBuilder
    func healthProminence(_ isProminent: Bool) -> some View {
        if isProminent {
            buttonStyle(.workbenchPrimary)
        } else {
            buttonStyle(.bordered)
        }
    }
}

// MARK: - Connector

/// Straight segments in the fork container's coordinates.
struct HealthConnector: Shape {
    let segments: [HealthConnectorSegment]

    func path(in rect: CGRect) -> SwiftUI.Path {
        var path = SwiftUI.Path()
        for segment in segments {
            path.move(to: segment.from)
            path.addLine(to: segment.to)
        }
        return path
    }
}

enum HealthAnchor: Hashable {
    case icon(HealthLinkID)
    /// The gap between the two columns (one row) or the two rows (two rows).
    case slot
}

struct HealthAnchorKey: PreferenceKey {
    static var defaultValue: [HealthAnchor: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [HealthAnchor: Anchor<CGRect>], nextValue: () -> [HealthAnchor: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The fork's lines, drawn behind the links from the measured icon bounds.
private struct HealthConnectorLayer: View {
    let mode: HealthLayout.ForkMode
    let links: [HealthLink]
    let anchors: [HealthAnchor: Anchor<CGRect>]
    let proxy: GeometryProxy

    var body: some View {
        let icons = Dictionary(uniqueKeysWithValues: links.compactMap { link in
            anchors[.icon(link.id)].map { (link.id, proxy[$0]) }
        })
        let segments = HealthConnectorPlan.segments(
            mode: mode, links: links, icons: icons, slot: anchors[.slot].map { proxy[$0] }
        )
        ZStack {
            HealthConnector(segments: segments.filter { !$0.isLive })
                .stroke(
                    WorkbenchColor.muted,
                    style: StrokeStyle(lineWidth: WorkbenchSize.stageTrack, dash: [WorkbenchSpacing.xxxs, WorkbenchSpacing.xxxs])
                )
            HealthConnector(segments: segments.filter(\.isLive))
                .stroke(WorkbenchColor.accent, style: StrokeStyle(lineWidth: WorkbenchSize.stageTrack))
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Link

struct HealthLinkView: View {
    let link: HealthLink
    let isRouteActive: Bool

    var body: some View {
        HStack(alignment: .top, spacing: WorkbenchSize.Health.linkSymbolGap) {
            Image(systemName: link.symbol)
                .font(WorkbenchTypography.section)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(link.tone.color)
                .contentTransition(isRouteActive ? .symbolEffect(.replace) : .identity)
                .workbenchAnimation(value: link.symbol)
                .frame(width: WorkbenchSize.Health.symbolColumn)
                .anchorPreference(key: HealthAnchorKey.self, value: .bounds) { [.icon(link.id): $0] }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                Text(link.title)
                    .font(WorkbenchTypography.emphasis)
                Text(link.stateWord)
                    .font(WorkbenchTypography.label)
                    .foregroundStyle(link.tone.color)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let detail = link.detail {
                    if link.detailIsPath {
                        Text(detail)
                            .font(WorkbenchTypography.compactValue)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(detail)
                    } else {
                        Text(detail)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                if !link.parts.isEmpty {
                    ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xxs) {
                        ForEach(link.parts) { part in
                            HealthPartChip(part: part)
                        }
                    }
                    .padding(.top, WorkbenchSpacing.xxs)
                    .accessibilityElement(children: .contain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: WorkbenchSize.Health.linkMinimum, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

private struct HealthPartChip: View {
    let part: HealthPart

    var body: some View {
        HStack(spacing: WorkbenchSpacing.xxs) {
            Image(systemName: part.isPresent ? "checkmark.circle.fill" : "xmark.circle.fill")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(part.isPresent ? WorkbenchColor.success : WorkbenchColor.failure)
                .frame(width: WorkbenchSize.Health.partGlyph)
            Text(part.name)
                .font(WorkbenchTypography.metadata)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(part.name), \(part.isPresent ? "present" : "missing")")
    }
}

// MARK: - Hero

/// The readiness hero: verdict, the fork of four links, the environment evidence and the resolving controls.
struct HealthHeroView: View {
    let chain: HealthChain
    let fingerprint: EnvironmentFingerprint
    let forkMode: HealthLayout.ForkMode
    let isRouteActive: Bool
    let installCommand: String
    @ObservedObject var installer: RuntimeInstaller
    @ObservedObject var verification: VerificationCoordinator
    var isCheckingRuntime: Bool = false
    var onRecheck: (() -> Void)? = nil
    let onRuntimeInstalled: () -> Void
    let onOpenSettings: () -> Void
    let onReviewOnOverview: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                Image(systemName: chain.verdict.symbol)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(chain.verdict.isReady ? WorkbenchColor.success : WorkbenchColor.warning)
                    .contentTransition(isRouteActive ? .symbolEffect(.replace) : .identity)
                    .workbenchAnimation(value: chain.verdict.symbol)
                    .accessibilityHidden(true)
                Text(chain.verdict.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(WorkbenchTypography.display)
            .lineLimit(2)
            fork
            HealthEvidenceStrip(
                fingerprint: fingerprint, verification: verification, onReview: onReviewOnOverview
            )
            actions
        }
    }

    // MARK: Fork

    @ViewBuilder
    private var fork: some View {
        let layout = forkLayout
        layout
            .backgroundPreferenceValue(HealthAnchorKey.self) { anchors in
                GeometryReader { proxy in
                    HealthConnectorLayer(mode: forkMode, links: chain.links, anchors: anchors, proxy: proxy)
                }
            }
    }

    @ViewBuilder
    private var forkLayout: some View {
        switch forkMode {
        case .oneRow:
            HStack(alignment: .top, spacing: WorkbenchSize.Health.forkGap) {
                column(chain.foundation)
                Color.clear
                    .frame(width: WorkbenchSize.Health.connectorWidth)
                    .anchorPreference(key: HealthAnchorKey.self, value: .bounds) { [.slot: $0] }
                column(chain.capabilities)
            }
        case .twoRow:
            VStack(alignment: .leading, spacing: 0) {
                pair(chain.foundation)
                Color.clear
                    .frame(height: WorkbenchSpacing.lg)
                    .anchorPreference(key: HealthAnchorKey.self, value: .bounds) { [.slot: $0] }
                pair(chain.capabilities)
            }
        case .stacked:
            VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                ForEach(chain.links) { link in
                    HealthLinkView(link: link, isRouteActive: isRouteActive)
                        .padding(.leading, link.id == .prepare || link.id == .run ? stackedIndent : 0)
                }
            }
        }
    }

    /// The capabilities sit one level under the foundations in the stacked tree.
    private var stackedIndent: CGFloat { WorkbenchSize.Health.symbolColumn + WorkbenchSize.Health.linkSymbolGap }

    private func column(_ links: [HealthLink]) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
            ForEach(links) { HealthLinkView(link: $0, isRouteActive: isRouteActive) }
        }
    }

    private func pair(_ links: [HealthLink]) -> some View {
        HStack(alignment: .top, spacing: WorkbenchSize.Health.forkGap) {
            ForEach(links) { HealthLinkView(link: $0, isRouteActive: isRouteActive) }
        }
    }

    // MARK: Actions

    @ViewBuilder
    private var actions: some View {
        if chain.actions.showsInstallCommand {
            Text(installCommand)
                .font(WorkbenchTypography.value)
                .foregroundStyle(WorkbenchColor.warning)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        if chain.actions.showsInstall {
            RuntimeInstallView(installer: installer, onFinished: onRuntimeInstalled)
        } else if installer.state != .idle {
            RuntimeInstallStatusView(installer: installer)
        }
        if chain.actions.showsInstallCommand || chain.actions.showsOpenSettings || onRecheck != nil {
            ReclaimFlowLayout {
                if chain.actions.showsInstallCommand {
                    Button("Copy command") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(installCommand, forType: .string)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                if chain.actions.showsOpenSettings {
                    Button("Open Settings", action: onOpenSettings)
                        .healthProminence(chain.actions.openSettingsIsProminent)
                        .controlSize(.small)
                }
                if let onRecheck {
                    Button(isCheckingRuntime ? "Checking…" : "Recheck", action: onRecheck)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isCheckingRuntime)
                }
            }
        }
    }
}

/// An explicit repair for a local model; opening this card only reads backend status.
struct ModelRuntimeRecoveryView: View {
    let appHost: AppHost
    @ObservedObject var session: ModelRuntimeRecoverySession
    let request: ModelRuntimeRecoveryRequest
    let onInstalled: () async -> Void
    let onReturn: () -> Void
    @Environment(\.isRouteActive) private var isRouteActive
    @State private var isReturning = false
    @State private var returnError: String?
    @State private var showingLog = false

    private var isCurrent: Bool {
        session.request?.id == request.id
            && appHost.modelRuntimeRecoveryIsCurrent(request, source: session.source ?? "")
    }

    var body: some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Repair model runtime")
                Text(request.modelName).font(WorkbenchTypography.emphasis)
                    .fixedSize(horizontal: false, vertical: true)
                Text(request.modelPath).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let backend = session.backend {
                    Text("\(request.backendID) · \(HealthBackendRow(entry: backend).status)")
                        .font(WorkbenchTypography.label)
                    if backend.state == .installed {
                        Text("Backend installed. Return to refresh this model's readiness. Verification and running the model remain separate actions.")
                            .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("runtime-repair-installed")
                    } else if backend.builtin {
                        Text("This backend ships with the base runtime. Use Install Runtime below to review its setup, then return to the model.")
                            .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if backend.state == .installing {
                        Text("Installation is in progress. Refresh requirements to check it again.")
                            .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if backend.state == .unknown {
                        Text("Installation status is unknown. Refresh requirements before attempting a repair.")
                            .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let plan = session.plan {
                    Text("Install \(plan.package) · \(plan.version)").font(WorkbenchTypography.label)
                    Text("Destination: \(plan.target)").font(WorkbenchTypography.metadata)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text("Downloads dependencies from \(plan.network.joined(separator: ", ")). No model files are downloaded.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !isCurrent, !session.isBusy {
                    Text("The model or engine changed. Select the model again in Library before repairing its runtime.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ErrorBanner(text: returnError ?? session.error)
                if session.backend?.logPath?.isEmpty == false {
                    Button(session.isReadingLog ? "Reading installation log…" : "View installation log…") {
                        let source = session.source ?? ""
                        Task {
                            await session.loadInstallationLog(isCurrent: {
                                appHost.modelRuntimeRecoveryIsCurrent(request, source: source)
                            })
                            showingLog = session.installationLog != nil
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isCurrent || session.isBusy || session.isReadingLog || isReturning)
                } else if session.backend?.state == .failed {
                    Text("The engine did not report an installation log. Review a new installation preview to retry.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if session.isBusy || isReturning { ProgressView().controlSize(.small) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: WorkbenchSpacing.sm) { actions }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { actions }
                }
                .disabled(session.isBusy || session.isReadingLog || isReturning)
            }
        }
        .task(id: isRouteActive ? request.id.uuidString + appHost.config.mlxAgentPath : nil) {
            if isRouteActive { await session.check(request: request, source: appHost.config.mlxAgentPath) }
        }
        .sheet(isPresented: $showingLog) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                HStack {
                    Text("Installation log · \(request.backendID)").font(WorkbenchTypography.cardTitle)
                    Spacer()
                    if isCurrent, case .content(let text, _) = session.installationLog, !text.isEmpty {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                    }
                    if isCurrent, let path = session.backend?.logPath, !path.isEmpty {
                        Button("Reveal log") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        }
                    }
                    Button("Done") { showingLog = false }.keyboardShortcut(.cancelAction)
                }
                Text("Recorded backend log. Reading it does not retry installation.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                if isCurrent, let path = session.backend?.logPath {
                    Text((path as NSString).abbreviatingWithTildeInPath).font(WorkbenchTypography.metadata).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isCurrent, let startedAt = session.backend?.startedAt {
                    Text("Recorded start: " + HealthLogSheetHelper.formattedTimestamp(startedAt)).font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                logContent
            }
            .padding(WorkbenchSpacing.lg)
            .frame(minWidth: 500, idealWidth: 580, minHeight: 380, idealHeight: 460)
        }
    }

    @ViewBuilder private var logContent: some View {
        switch isCurrent ? session.installationLog : nil {
        case .content(let text, let truncated):
            if truncated {
                Text("Showing recent output: up to 80 lines from the last 64 KiB.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            ScrollView {
                Text(text).font(WorkbenchTypography.value).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
            .accessibilityIdentifier("runtime-installation-log")
        case .empty:
            Text("The recorded installation log is empty.").font(WorkbenchTypography.secondary)
            Spacer()
        case .unavailable:
            Text("The recorded installation log could not be read. It may have moved or been removed.")
                .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
        case nil:
            Text("The backend context changed. Close this log and check the selected model again.")
                .font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
    }

    @ViewBuilder private var actions: some View {
        if session.plan != nil {
            Button("Confirm installation") {
                returnError = nil
                let source = session.source ?? ""
                Task {
                    await session.install(isCurrent: { appHost.modelRuntimeRecoveryIsCurrent(request, source: source) })
                    if session.error == nil, session.backend?.state == .installed { await onInstalled() }
                }
            }
            .healthProminence(true).disabled(!isCurrent)
            Button("Cancel installation review") { session.cancelReview() }.buttonStyle(.bordered)
        } else if session.canReview {
            Button("Review installation…") {
                returnError = nil
                let source = session.source ?? ""
                Task { await session.review(isCurrent: { appHost.modelRuntimeRecoveryIsCurrent(request, source: source) }) }
            }
            .healthProminence(true).disabled(!isCurrent)
        } else {
            Button("Refresh requirements") {
                returnError = nil
                Task { await session.check(request: request, source: appHost.config.mlxAgentPath) }
            }.buttonStyle(.bordered)
        }
        Button("Return to model") {
            let source = session.source ?? ""
            isReturning = true
            returnError = nil
            Task {
                defer { isReturning = false }
                do {
                    try await appHost.returnFromRuntimeRecovery(request, source: source)
                    onReturn()
                } catch { returnError = AppHost.render(error) }
            }
        }.buttonStyle(.bordered).disabled(appHost.library.isScanning || !isCurrent)
    }
}

/// The base probe does not inspect isolated model runtimes.
struct HealthRuntimeScopeView: View {
    @ObservedObject var backends: HealthBackendSession
    @ObservedObject var intake: IntakeCoordinator
    let source: String
    let onRefresh: () -> Void
    let onAddModel: () -> Void
    let onOpenRun: () -> Void
    var onInstallBackend: ((String) -> Void)? = nil
    var onViewBackendLog: ((HealthBackendRow) -> Void)? = nil
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Model-specific runtimes")
                Text("The checks above cover the base conversion tools and mlx-lm server. The optional MLX backends below use separate environments. Installed is an installation record, not proof that a model can run.")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(backends.isRefreshing ? "Refreshing backends…" : "Refresh backends", action: onRefresh)
                        .buttonStyle(.bordered).disabled(backends.isRefreshing)
                    if backends.isRefreshing { ProgressView().controlSize(.small) }
                }
                if let checkedAt = backends.checkedAt {
                    Text("Checked " + checkedAt.formatted(date: .abbreviated, time: .standard))
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
                if backends.isStale {
                    Text(backends.isRefreshing ? "Previous result while refreshing." : "Last available result; the latest refresh failed.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                        .accessibilityIdentifier("health-backends-stale")
                }
                ErrorBanner(text: backends.error)
                if backends.snapshot == nil, !backends.isRefreshing, backends.error == nil {
                    Text("Optional backend installations have not been checked.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
                if backends.snapshot != nil, backends.rows.isEmpty {
                    Text("No optional MLX backends were reported.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
                ForEach(backends.rows) { row in
                    Divider()
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.id).font(WorkbenchTypography.emphasis).textSelection(.enabled)
                            Spacer(minLength: WorkbenchSpacing.xs)
                            Text(row.status).font(WorkbenchTypography.secondary)
                                .foregroundStyle(backends.isStale ? WorkbenchColor.muted : row.tone.color)
                                .fixedSize()
                                .accessibilityIdentifier("health-backend-" + row.id + "-status")
                        }
                        Text("Target version: " + row.version).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        if !row.tasks.isEmpty {
                            Text(row.tasks).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if (row.state == .absent || row.state == .failed) || (row.logPath?.isEmpty == false) {
                            HStack(spacing: WorkbenchSpacing.xs) {
                                if row.state == .absent || row.state == .failed, let onInstallBackend {
                                    Button(row.state == .failed ? "Retry install…" : "Install…") {
                                        onInstallBackend(row.id)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                if row.logPath?.isEmpty == false, let onViewBackendLog {
                                    Button("View log…") {
                                        onViewBackendLog(row)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.top, WorkbenchSpacing.xxxs)
                        }
                    }
                }
                Text("For a missing backend, install it above or choose a model in Add from Hugging Face to review its installation. Strata is separate from this list. For serving-capable models, Serving checks the selected runtime before confirmation.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: WorkbenchSpacing.sm) { actions }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { actions }
                }
            }
        }
        .task(id: isRouteActive ? source : nil) {
            if isRouteActive { await backends.refresh(source: source) }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Add from Hugging Face…", action: onAddModel).buttonStyle(.bordered).disabled(intake.isBusy)
            .help(intake.isBusy ? "An intake is in progress" : "Choose a model and review its required backend before installing")
        Button("Open Serving", action: onOpenRun).buttonStyle(.bordered)
    }
}

// MARK: - Evidence

/// The environment fingerprint and how many verified models were verified under it.
struct HealthEvidenceStrip: View {
    let fingerprint: EnvironmentFingerprint
    @ObservedObject var verification: VerificationCoordinator
    let onReview: () -> Void

    var body: some View {
        let evidence = EnvironmentEvidence.make(reports: verification.reports, fingerprint: fingerprint)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text(evidence.parts)
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            switch evidence.status {
            case .pending:
                caption(EnvironmentEvidence.pendingText)
            case .noVerifiedModels:
                caption(EnvironmentEvidence.emptyText)
            case .counted(let current, let earlier, _):
                ReclaimFlowLayout(spacing: WorkbenchSpacing.lg, lineSpacing: WorkbenchSpacing.xs) {
                    if let text = evidence.currentText {
                        count(current, text, color: WorkbenchColor.ink)
                    }
                    if let text = evidence.earlierText {
                        count(earlier, text, color: WorkbenchColor.muted)
                        Button(EnvironmentEvidence.reviewTitle, action: onReview)
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                    }
                }
                .help(evidence.unrecordedHelp ?? "")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(WorkbenchColor.muted)
    }

    private func count(_ value: Int, _ text: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.xs) {
            Text("\(value)")
                .font(WorkbenchTypography.hero)
                .foregroundStyle(color)
                .contentTransition(.numericText())
                .workbenchAnimation(value: value)
            Text(text)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Findings

struct HealthFindingGroupView: View {
    let group: HealthFindingGroup
    let isCompact: Bool
    let wrapsHeader: Bool
    let onOpenReclaim: () -> Void
    var onReveal: ((String) -> Void)? = nil
    var onShowInLibrary: ((String) -> Void)? = nil
    var onRedownload: ((String) -> Void)? = nil
    var onTrashItem: ((HFCacheFindingDiagnosis) -> Void)? = nil
    var onTrashSafeBatch: (([HFCacheFindingDiagnosis]) -> Void)? = nil
    var onOpenClients: (() -> Void)? = nil
    var onOpenServing: (() -> Void)? = nil

    var body: some View {
        let safeTrashCandidates = group.rows.compactMap(\.diagnosis).filter(\.isSafeBatchTrashCandidate)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                Image(systemName: group.symbol)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(WorkbenchColor.warning)
                    .frame(width: WorkbenchSize.Health.findingSymbol)
                    .accessibilityHidden(true)
                Text(group.heading)
                    .font(WorkbenchTypography.label)
            }
            if let summary = group.summaryLine {
                Text(summary)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, WorkbenchSize.Health.findingSymbol + WorkbenchSpacing.sm)
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                ForEach(group.rows) { row in
                    HealthFindingRowView(
                        row: row,
                        isCompact: isCompact,
                        onReveal: onReveal,
                        onShowInLibrary: onShowInLibrary,
                        onRedownload: onRedownload,
                        onTrashItem: onTrashItem,
                        onOpenClients: onOpenClients,
                        onOpenServing: onOpenServing
                    )
                    if row.id != group.rows.last?.id { Divider() }
                }
                if let line = group.prunableLine {
                    prunable(line, safeTrashCandidates: safeTrashCandidates)
                }
            }
            .padding(.leading, WorkbenchSize.Health.findingSymbol + WorkbenchSpacing.sm)
        }
    }

    @ViewBuilder
    private func prunable(_ line: String, safeTrashCandidates: [HFCacheFindingDiagnosis]) -> some View {
        let totalSafeBytes = safeTrashCandidates.reduce(Int64(0)) { $0 + $1.totalBytes }
        let text = Text(line)
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(WorkbenchColor.warning)
            .fixedSize(horizontal: false, vertical: true)
        let buttons = HStack(spacing: WorkbenchSpacing.sm) {
            if !safeTrashCandidates.isEmpty, let onTrashSafeBatch {
                Button("Move stale & partial to Trash… (\(safeTrashCandidates.count) · \(ReclaimFormat.byteCount(totalSafeBytes)))") {
                    onTrashSafeBatch(safeTrashCandidates)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Button("Open Disk space", action: onOpenReclaim)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        if wrapsHeader {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { text; buttons }
        } else {
            HStack(spacing: WorkbenchSpacing.sm) { text; Spacer(minLength: WorkbenchSpacing.sm); buttons }
        }
    }
}

private struct HealthFindingRowView: View {
    let row: HealthFindingRow
    let isCompact: Bool
    var onReveal: ((String) -> Void)? = nil
    var onShowInLibrary: ((String) -> Void)? = nil
    var onRedownload: ((String) -> Void)? = nil
    var onTrashItem: ((HFCacheFindingDiagnosis) -> Void)? = nil
    var onOpenClients: (() -> Void)? = nil
    var onOpenServing: (() -> Void)? = nil

    private var remediationLine: String? {
        let parts = [row.remediation, isCompact ? row.size : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Text(row.title)
                        .font(WorkbenchTypography.emphasis)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if let diagnosis = row.diagnosis {
                        badge(diagnosis)
                    }
                }
                if let detail = row.detail {
                    Text(detail)
                        .font(WorkbenchTypography.compactValue)
                        .foregroundStyle(WorkbenchColor.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(detail)
                }
                if let line = remediationLine {
                    Text(line)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let diagnosis = row.diagnosis {
                    actionBar(diagnosis)
                } else {
                    driftActionBar(row)
                }
            }
            .frame(minWidth: isCompact ? nil : WorkbenchSize.Health.findingNameMinimum, maxWidth: .infinity, alignment: .leading)
            if !isCompact, let size = row.size {
                Text(size)
                    .font(WorkbenchTypography.tabular)
                    .frame(width: WorkbenchSize.Health.findingSizeColumn, alignment: .trailing)
            }
        }
    }

    @ViewBuilder
    private func driftActionBar(_ row: HealthFindingRow) -> some View {
        let showsClientFix = row.kind == "drift_missing_model" || row.kind == "drift_missing_file" || row.kind == "drift_hash_mismatch"
        let showsServingFix = row.kind == "drift_endpoint_conflict"
        let canReveal = row.detail.map { $0.hasPrefix("/") || $0.hasPrefix("~") } ?? false
        if (showsClientFix && onOpenClients != nil) || (showsServingFix && onOpenServing != nil) || (canReveal && onReveal != nil) {
            HStack(spacing: WorkbenchSpacing.sm) {
                if showsClientFix, let onOpenClients {
                    Button("Open Clients", action: onOpenClients)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if showsServingFix, let onOpenServing {
                    Button("Open Serving", action: onOpenServing)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if canReveal, let path = row.detail, let onReveal {
                    Button("Reveal") { onReveal(path) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(.top, WorkbenchSpacing.xxxs)
        }
    }

    private func badge(_ diagnosis: HFCacheFindingDiagnosis) -> some View {
        let color: Color
        switch diagnosis.status {
        case .intactRevisionPinned: color = WorkbenchStatus.verified.color
        case .staleWithCompleteCopy: color = WorkbenchStatus.warning.color
        case .partialDownload, .brokenSnapshot, .metadataOnly: color = WorkbenchColor.warning
        case .missingOnDisk: color = WorkbenchColor.muted
        }
        return Text(diagnosis.badgeTitle)
            .font(WorkbenchTypography.metadata)
            .foregroundStyle(color)
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxxs)
            .background(color.opacity(WorkbenchTint.fill), in: Capsule())
    }

    @ViewBuilder
    private func actionBar(_ diagnosis: HFCacheFindingDiagnosis) -> some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            if let path = diagnosis.cachePath, diagnosis.status != .missingOnDisk, let onReveal {
                Button("Reveal") { onReveal(path) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if let libraryPath = diagnosis.primaryLibraryPath, let onShowInLibrary {
                Button("Show in Library") { onShowInLibrary(libraryPath) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if diagnosis.canResumeOrRedownload, let onRedownload {
                Button("Re-download…") { onRedownload(diagnosis.repo) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if !diagnosis.isProtected, diagnosis.cachePath != nil, diagnosis.status != .missingOnDisk, let onTrashItem {
                Button("Move to Trash…", role: .destructive) { onTrashItem(diagnosis) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if diagnosis.isProtected {
                Text("Protected (serving or preferred)")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
            }
        }
        .padding(.top, WorkbenchSpacing.xxxs)
    }
}

enum HealthLogSheetHelper {
    static func formattedTimestamp(_ raw: String) -> String {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        let standard = ISO8601DateFormatter()
        if let date = standard.date(from: raw) {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        return raw
    }
}
