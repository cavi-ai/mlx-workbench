import SwiftUI

// MARK: - ContentView

struct ContentView: View {
    private let appHost: AppHost
    @ObservedObject private var endpoint: EndpointSupervisor
    @ObservedObject private var servingInventory: ServingInventoryCoordinator
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator
    @ObservedObject private var setup: SetupCoordinator
    @ObservedObject private var comparison: ComparisonCoordinator
    @ObservedObject private var verification: VerificationCoordinator
    @ObservedObject private var trainedAdapters: TrainedAdapterServingCoordinator
    @ObservedObject private var reclaim: ReclaimCoordinator
    @ObservedObject private var watch: WatchCoordinator
    /// Persisted across launches; a missing or unknown value resolves to Library.
    @AppStorage(AppRoute.selectionStorageKey) private var selectedRouteID = AppRoute.library.rawValue
    /// The workflow outcome last seen on Prepare or Activity; a failure stays in the toolbar until then.
    @AppStorage(Self.acknowledgedOutcomeStorageKey) private var acknowledgedOutcome = ""
    @State private var visitedRoutes: Set<AppRoute> = []
    @State private var servingEndpointName: String?
    @State private var viewport = CGSize(width: WorkbenchSize.windowDefaultWidth, height: WorkbenchSize.windowDefaultHeight)

    init(appHost: AppHost) {
        self.appHost = appHost
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _servingInventory = ObservedObject(wrappedValue: appHost.servingInventory)
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _setup = ObservedObject(wrappedValue: appHost.setup)
        _comparison = ObservedObject(wrappedValue: appHost.comparison)
        _verification = ObservedObject(wrappedValue: appHost.verification)
        _trainedAdapters = ObservedObject(wrappedValue: appHost.trainedAdapters)
        _reclaim = ObservedObject(wrappedValue: appHost.reclaim)
        _watch = ObservedObject(wrappedValue: appHost.watch)
    }

    private var selectedRoute: AppRoute {
        AppRoute(rawID: selectedRouteID).navigationDestination
    }

    private var selectedRouteBinding: Binding<AppRoute> {
        Binding(
            get: { selectedRoute },
            set: { selectedRouteID = $0.rawValue }
        )
    }

    var body: some View {
        NavigationSplitView {
            AppSidebar(selectedRoute: selectedRouteBinding, badges: sidebarBadges,
                       models: appHost.librarySnapshot?.models ?? [])
                // An opaque sidebar instead of the vibrant list material, so the desktop never shows through.
                .scrollContentBackground(.hidden)
                .background(WorkbenchColor.sidebar)
                .navigationSplitViewColumnWidth(min: WorkbenchSize.sidebarMinimum, ideal: WorkbenchSize.sidebarIdeal, max: WorkbenchSize.sidebarMaximum)
        } detail: {
            visitedDestinations
                .sheet(isPresented: inventoryReviewBinding, onDismiss: {
                    servingInventory.cancelReview()
                    Task { await servingInventory.refresh() }
                }) {
                    ServingInventoryReviewSheet(inventory: servingInventory, hosts: appHost.modelHosts)
                }
                .workbenchScrollEdge()
                .navigationTitle(selectedRoute.label)
                .navigationSubtitle(subtitle)
                .toolbar {
#if compiler(>=6.2)
                    if #available(macOS 26.0, *) {
                        // The status badge already supplies its own capsule.
                        // Avoid nesting it inside the system toolbar glass.
                        contextToolbar.sharedBackgroundVisibility(.hidden)
                    } else {
                        contextToolbar
                    }
#else
                    contextToolbar
#endif
                }
        }
        .frame(minWidth: WorkbenchSize.windowMinimumWidth, minHeight: WorkbenchSize.windowMinimumHeight)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
        .onChange(of: selectedRouteID) { _, _ in
            visitedRoutes.insert(selectedRoute)
            acknowledgeOutcomeOnItsPage()
        }
        .onChange(of: Self.outcomeKey(modelWorkflow.workflow)) { _, _ in
            acknowledgeOutcomeOnItsPage()
        }
        .onAppear {
            visitedRoutes.insert(selectedRoute)
            acknowledgeOutcomeOnItsPage()
        }
        .sheet(isPresented: $setup.isPresented) {
            SetupAssistantView(appHost: appHost, coordinator: setup)
                .interactiveDismissDisabled(false)
        }
    }

    /// ⌘1…⌘9 open the first nine sidebar pages in order; ⌘0 opens Settings.
    /// The Go menu (`WorkbenchCommands`) binds these keys.
    static let shortcutRoutes: [AppRoute] =
        Array(AppRoute.grouped.flatMap(\.routes).filter { $0 != .settings }.prefix(9)) + [.settings]

    /// Keeps a destination mounted after its first visit, preserving local
    /// view state without eagerly constructing every feature view.
    static func mountedRoutes(for visitedRoutes: Set<AppRoute>) -> [AppRoute] {
        let destinations = Set(visitedRoutes.map(\.navigationDestination))
        return AppRoute.allCases.filter { destinations.contains($0) }
    }

    @ViewBuilder
    private var visitedDestinations: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                ForEach(Self.mountedRoutes(for: visitedRoutes), id: \.self) { route in
                    DestinationViewport(isActive: route == selectedRoute, size: geometry.size, windowSize: viewport) {
                        routeDestination(route)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func routeDestination(_ route: AppRoute) -> some View {
        switch route {
        case .overview:
            HomeView(appHost: appHost, onRouteSelection: navigate)
        case .library, .lmStudio:
            LibraryWorkspace(appHost: appHost,
                lmStudioRequested: selectedRouteID == AppRoute.lmStudio.rawValue, onRouteSelection: navigate)
        case .use:
            UseWorkspaceView(appHost: appHost, onRouteSelection: navigate)
        case .prepare:
            ConvertView(appHost: appHost, onRouteSelection: navigate)
        case .compare:
            ComparisonWorkspace(appHost: appHost, onRouteSelection: navigate)
        case .run:
            ServeView(appHost: appHost, onEndpointSelection: { servingEndpointName = $0 }, onRouteSelection: navigate)
        case .monitor:
            ServingMonitorView(appHost: appHost, onRouteSelection: navigate)
        case .sources:
            ModelSourcesView(appHost: appHost, onRouteSelection: navigate)
        case .activity:
            JobsView(appHost: appHost, onRouteSelection: navigate)
        case .reclaim:
            DuplicatesView(appHost: appHost, onRouteSelection: navigate)
        case .clientSetup:
            WireView(appHost: appHost, onRouteSelection: navigate)
        case .health:
            DoctorView(appHost: appHost, onRouteSelection: navigate)
        case .discover, .adopt:
            DiscoveryWorkspace(appHost: appHost,
                recommendationRequested: selectedRouteID == AppRoute.adopt.rawValue, onRouteSelection: navigate)
        case .studies:
            StudiesView(lab: appHost.lab, installer: appHost.runtimeInstaller, agentPath: appHost.config.mlxAgentPath)
        case .training:
            TrainingView(appHost: appHost, onRouteSelection: navigate)
        case .settings:
            SettingsView(appHost: appHost, onRouteSelection: navigate)
        case .terminal:
            TerminalWorkspaceView(appHost: appHost, onRouteSelection: navigate)
        }
    }

    private func navigate(to route: AppRoute) {
        selectedRouteID = route.rawValue
        if appHost.liveServicesStarted { Task { await appHost.liveClock.activate() } }
    }

    private var inventoryReviewBinding: Binding<Bool> {
        Binding(get: { servingInventory.actionReview?.surface == .window }, set: { if !$0 { servingInventory.cancelReview() } })
    }

    private var sidebarBadges: [AppRoute: String] {
        var badges: [AppRoute: String] = [:]
        if let reclaimBadge = appHost.reclaim.badgeText {
            badges[AppRoute.BadgeDestination.reclaim.route] = reclaimBadge
        }
        let alertCount = appHost.watch.activeAlerts.count
        if alertCount > 0 {
            badges[AppRoute.BadgeDestination.alerts.route] = "\(alertCount)"
        }
        return badges
    }

    // MARK: - Window chrome

    private var subtitle: String {
        let servingName = trainedAdapters.selectedJob.map { $0.repo + " · trained adapter" } ?? servingEndpointName
        return Self.subtitle(route: selectedRoute, workflow: modelWorkflow.workflow, servingName: servingName)
    }

    static func subtitle(route: AppRoute, workflow: ConversionWorkflow, servingName: String?) -> String {
        switch route {
        case .prepare: return PrepareWorkflowPresentation(workflow: workflow).displayName
        case .run: return servingName ?? ""
        default: return ""
        }
    }

    static let acknowledgedOutcomeStorageKey = "acknowledgedWorkflowOutcome"

    /// One key per workflow and state, so a new failure is unacknowledged even for the same workflow.
    static func outcomeKey(_ workflow: ConversionWorkflow) -> String {
        "\(workflow.id.uuidString)-\(workflow.state.rawValue)"
    }

    /// In-flight conversions and unacknowledged failures ride in the toolbar off Prepare and Activity;
    /// successes stay on Overview, Prepare and Activity.
    static func showsWorkflowBadge(route: AppRoute, state: ConversionWorkflowState, acknowledged: Bool) -> Bool {
        guard route != .prepare, route != .activity else { return false }
        return state.isInFlight || (!acknowledged && (state == .failed || state == .verificationFailed))
    }

    private func acknowledgeOutcomeOnItsPage() {
        guard selectedRoute == .prepare || selectedRoute == .activity else { return }
        acknowledgedOutcome = Self.outcomeKey(modelWorkflow.workflow)
    }

    /// Serving and Activity stay accessible from every workspace.
    @ToolbarContentBuilder
    private var contextToolbar: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            SystemResourceHeader(resources: appHost.resources, endpoint: endpoint, hosts: appHost.modelHosts,
                                 servingInventory: appHost.servingInventory,
                                 servers: modelWorkflow.servers,
                                 libraryModels: appHost.librarySnapshot?.models ?? [],
                                 historyLoaded: comparison.hasLoadedHistory,
                                 onManageServing: { rowID in
                appHost.handoffs.send(ServingFocusRequest(rowID: rowID), as: .openServing)
                navigate(to: .run)
            },
                                 onRefreshServers: { await appHost.modelWorkflow.refreshServers() },
                                 onOpenHost: { host in
                appHost.handoffs.send(HostedModelsRequest(host: host), as: .openHostedModels)
                navigate(to: .library)
            }, occupancy: appHost.occupancy, onUnload: { server in
                await appHost.unloadServing(server)
            })
        }
        ToolbarItem(id: "workbench.activity", placement: .primaryAction) {
            let workflow = modelWorkflow.workflow
            let unacknowledged = (workflow.state == .failed || workflow.state == .verificationFailed)
                && Self.showsWorkflowBadge(route: selectedRoute, state: workflow.state,
                                           acknowledged: acknowledgedOutcome == Self.outcomeKey(workflow))
            ActivityToolbarItem(inference: appHost.inferenceTasks, endpointTest: appHost.endpointTest, status: ActivityToolbarStatus(
                workflow: workflow, history: modelWorkflow.history,
                statusUnavailable: appHost.conversionStatusError != nil,
                unacknowledgedFailure: unacknowledged, verifying: verification.activeModelPath != nil,
                comparing: comparison.activeRunID != nil, cleanupPending: comparison.cleanupPending,
                retryingCleanup: comparison.cleanupPending && comparison.isCancelling, reading: modelWorkflow.isLoadingHistory,
                saving: modelWorkflow.isSavingHistory), selected: selectedRoute == .activity,
                compact: viewport.width < 920) { target, route in
                if let target { appHost.handoffs.send(ActivityInferenceRequest(target: target), as: .revealInference) }
                if route == .compare { appHost.compareHostedModels = false }
                navigate(to: route)
            }
        }
    }
}

/// Keep drafts and selection mounted at their last visible size. Only the
/// selected page receives changing window dimensions during a resize.
struct DestinationViewport<Content: View>: View {
    let isActive: Bool
    let size: CGSize
    let windowSize: CGSize
    @ViewBuilder let content: () -> Content

    @State private var lastSize: CGSize?
    @State private var lastWindowSize: CGSize?

    var body: some View {
        let proposedSize = isActive ? size : lastSize ?? size
        content()
            .environment(\.isRouteActive, isActive)
            .environment(\.workbenchViewport, isActive ? windowSize : lastWindowSize ?? windowSize)
            .frame(width: proposedSize.width, height: proposedSize.height, alignment: .topLeading)
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
            .zIndex(isActive ? 1 : 0)
            .onChange(of: isActive, initial: true) { _, active in
                if !active {
                    lastSize = size
                    lastWindowSize = windowSize
                }
            }
    }
}

struct ActivityToolbarStatus: Equatable {
    enum Kind: Equatable { case idle, working, queued, attention }

    let kind: Kind
    let detail: String?
    let destination: AppRoute

    init(workflow: ConversionWorkflow, history: [ConversionWorkflow], statusUnavailable: Bool = false,
         unacknowledgedFailure: Bool = false, verifying: Bool = false, comparing: Bool = false,
         cleanupPending: Bool = false, retryingCleanup: Bool = false, reading: Bool = false, saving: Bool = false) {
        let earlier = history.lazy.filter { $0.id != workflow.id }
        let converting = workflow.state == .running || earlier.contains { $0.state == .running }
        let queued = earlier.reduce(workflow.state == .queued ? 1 : 0) { $0 + ($1.state == .queued ? 1 : 0) }
        if cleanupPending {
            self.init(retryingCleanup ? .working : .attention,
                      retryingCleanup ? "Cleaning up comparison" : "Comparison cleanup needed", destination: .compare)
        } else if statusUnavailable && (converting || queued > 0) {
            self.init(.attention, "Status unavailable")
        } else if unacknowledgedFailure {
            self.init(.attention, workflow.state == .verificationFailed ? "Verification failed" : "Conversion failed")
        } else if converting {
            self.init(.working, queued > 0 ? "Converting · \(queued) queued" : "Converting")
        } else if verifying || workflow.state == .verifying {
            self.init(.working, "Verifying")
        } else if comparing {
            self.init(.working, "Comparing")
        } else if queued > 0 {
            self.init(.queued, "\(queued) queued")
        } else if reading || saving {
            self.init(.working, reading ? "Reading history" : "Saving history")
        } else {
            self.init(.idle, nil)
        }
    }

    private init(_ kind: Kind, _ detail: String?, destination: AppRoute = .activity) {
        self.kind = kind
        self.detail = detail
        self.destination = destination
    }

    var symbol: String {
        switch kind {
        case .idle, .working: "waveform"
        case .queued: "clock"
        case .attention: "exclamationmark"
        }
    }
}

private struct ActivityToolbarItem: View {
    @ObservedObject var inference: InferenceTaskCoordinator
    @ObservedObject var endpointTest: EndpointTestCoordinator
    let status: ActivityToolbarStatus
    let selected: Bool
    let compact: Bool
    let action: (ActivityInferenceID?, AppRoute) -> Void

    var body: some View {
        let active = ActivityInferenceRows.current(tasks: inference.activity, activePrompt: endpointTest.activeActivity).first
        ActivityToolbarButton(status: status, selected: selected, compact: compact, inference: active) {
            action(active?.id, active == nil ? status.destination : .activity)
        }
    }
}

struct ActivityToolbarButton: View {
    let status: ActivityToolbarStatus
    let selected: Bool
    var compact = false
    var inference: ActivityInferenceRow?
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var kind: ActivityToolbarStatus.Kind {
        guard let inference else { return status.kind }
        return inference.tone == .attention ? .attention : .working
    }

    private var tint: Color {
        switch kind {
        case .idle: selected ? WorkbenchColor.accent : WorkbenchColor.muted
        case .working: WorkbenchColor.accent
        case .queued, .attention: WorkbenchColor.warning
        }
    }

    var body: some View {
        if inference?.startedAt != nil, scenePhase == .active {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                button(at: context.date)
            }
        } else {
            button(at: .now)
        }
    }

    private func button(at now: Date) -> some View {
        let summary = accessibilitySummary(at: now)
        return Button(action: action) {
            HStack(spacing: WorkbenchSpacing.xs) {
                glyph
                if let inference {
                    let label = compact ? (inference.statusUnavailable ? "Unconfirmed" : inference.shortTitle)
                        : "\(inference.title) · \(inference.status)"
                    Text(([label] + timeAndProgress(at: now, compact: compact)).joined(separator: " · "))
                        .font(WorkbenchTypography.metadata)
                        .monospacedDigit()
                        .foregroundStyle(tint)
                        .lineLimit(1)
                    if status.kind == .attention {
                        Image(systemName: "exclamationmark.circle")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.warning)
                            .accessibilityHidden(true)
                    }
                } else if !compact || status.destination == .compare {
                    if !compact { Text("Activity").font(WorkbenchTypography.metadata.weight(.semibold)) }
                    if let detail = status.detail {
                        if !compact { Divider().frame(height: 12) }
                        Text(detail).font(WorkbenchTypography.metadata).foregroundStyle(tint)
                    }
                }
            }
            .fixedSize()
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxxs)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(WorkbenchColor.hairline, lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Activity")
        .accessibilityValue(summary ?? "Idle")
        .accessibilityHint(inference != nil ? "Shows this inference in Activity" : status.destination == .compare ? "Opens Compare" : "Opens Activity")
        .accessibilityIdentifier("activity-toolbar-button")
        .help(summary.map { "Activity · " + $0 } ?? "Open Activity")
    }

    private func accessibilitySummary(at now: Date) -> String? {
        guard let inference else { return status.detail }
        return ([inference.title, inference.model, inference.status] + timeAndProgress(at: now, compact: false)
            + [status.detail].compactMap { $0 }).joined(separator: ", ")
    }

    private func timeAndProgress(at now: Date, compact: Bool) -> [String] {
        guard let inference else { return [] }
        var details: [String] = []
        if let seconds = inference.elapsed(at: now), let elapsed = ActivityFormat.duration(seconds) {
            details.append(compact ? elapsed : "\(elapsed) elapsed")
        }
        if let percent = inference.remainingPercent { details.append("\(percent)% left") }
        if let seconds = inference.estimatedRemaining, let remaining = ActivityFormat.duration(seconds, roundUp: true) {
            details.append(compact ? "~\(remaining)" : "About \(remaining) remaining")
        }
        return details
    }

    private var glyph: some View {
        Image(systemName: inference == nil ? status.symbol : (kind == .attention ? "exclamationmark" : "waveform"))
            .font(WorkbenchTypography.metadata.weight(.semibold))
            .symbolRenderingMode(.hierarchical)
            .symbolEffect(.variableColor.iterative, options: .repeating,
                          isActive: kind == .working && !reduceMotion)
            .foregroundStyle(tint)
            .frame(width: 20, height: 20)
            .background(tint.opacity(WorkbenchTint.fill), in: Circle())
            .accessibilityHidden(true)
    }
}
