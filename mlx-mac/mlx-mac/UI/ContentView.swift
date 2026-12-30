import SwiftUI

// MARK: - ContentView

struct ContentView: View {
    private let appHost: AppHost
    /// Persisted across launches; a missing or unknown value resolves to Library.
    @AppStorage(AppRoute.selectionStorageKey) private var selectedRouteID = AppRoute.library.rawValue
    @State private var visitedRoutes: Set<AppRoute> = []
    @State private var servingEndpointName: String?
    @State private var viewport = CGSize(width: WorkbenchSize.windowDefaultWidth, height: WorkbenchSize.windowDefaultHeight)
    @State private var hasMeasuredViewport = false

    init(appHost: AppHost) {
        self.appHost = appHost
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
            SidebarContainerView(appHost: appHost, selectedRoute: selectedRouteBinding)
        } detail: {
            detailPane
                .modifier(InventoryReviewSheetModifier(servingInventory: appHost.servingInventory, hosts: appHost.modelHosts))
                .workbenchScrollBoundary()
                .navigationTitle(selectedRoute.label)
                .modifier(RouteSubtitleModifier(
                    modelWorkflow: appHost.modelWorkflow,
                    trainedAdapters: appHost.trainedAdapters,
                    selectedRoute: selectedRoute,
                    servingEndpointName: servingEndpointName
                ))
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
        .onGeometryChange(for: CGSize.self) { $0.size } action: { updateViewport(to: $0) }
        .onChange(of: appHost.setupScanVersion) { _, version in
            if version != nil { selectedRouteID = AppRoute.library.rawValue }
        }
        .onChange(of: selectedRoute, initial: true) { _, route in
#if DEBUG
            VisibleTiming.published("route", target: selectedRoute.rawValue)
#endif
            let mounted = Set(Self.mountedRoutes(for: visitedRoutes, selecting: route))
            if visitedRoutes != mounted { visitedRoutes = mounted }
        }
#if DEBUG
        .onAppear { VisibleTiming.startIfRequested(appHost) }
#endif
        .modifier(WorkflowOutcomeAcknowledger(modelWorkflow: appHost.modelWorkflow, selectedRoute: selectedRoute))
        .modifier(SetupSheetModifier(appHost: appHost, setup: appHost.setup))
        .modifier(ModelUpdateSheetModifier(appHost: appHost, modelUpdates: appHost.modelUpdates))
    }

    private func updateViewport(to newSize: CGSize) {
        if !hasMeasuredViewport {
            hasMeasuredViewport = true
            viewport = newSize
            return
        }
        guard Self.shouldUpdateViewport(from: viewport, to: newSize) else { return }
        viewport = newSize
    }

    static func shouldUpdateViewport(from current: CGSize, to next: CGSize, step: CGFloat = 16) -> Bool {
        if (current.width < 920) != (next.width < 920) { return true }
        if (current.width < WorkbenchSize.Library.inspectorWindowMinimum)
            != (next.width < WorkbenchSize.Library.inspectorWindowMinimum) { return true }
        return abs(next.width - current.width) >= step || abs(next.height - current.height) >= step
    }

    /// ⌘1…⌘9 open the first nine sidebar pages in order; ⌘0 opens Settings.
    /// The Go menu (`WorkbenchCommands`) binds these keys.
    static let shortcutRoutes: [AppRoute] =
        Array(AppRoute.grouped.flatMap(\.routes).filter { $0 != .settings }.prefix(9)) + [.settings]

    private static let retainedPair: Set<AppRoute> = [.library, .run]

    /// Keep a live Terminal session, and reuse Library and Serving only during
    /// a direct round trip. Visiting any other workspace releases the pair.
    static func mountedRoutes(for visited: Set<AppRoute>, selecting selection: AppRoute) -> [AppRoute] {
        let active = selection.navigationDestination
        var routes: Set<AppRoute> = [active]
        if visited.contains(.terminal) { routes.insert(.terminal) }
        if retainedPair.contains(active) {
            routes.formUnion(retainedPair.intersection(visited.map(\.navigationDestination)))
        }
        return AppRoute.allCases.filter { routes.contains($0) }
    }

    private var detailPane: some View {
        let active = selectedRoute
        let routes = Self.mountedRoutes(for: visitedRoutes, selecting: active)
        // The split view already knows the available space. A hidden page’s
        // ideal size must not push the visible inspector outside the window.
        return GeometryReader { pane in
            ZStack(alignment: .topLeading) {
                ForEach(routes, id: \.self) { route in
                    // Serving divides this pane again into an endpoint list and a form.
                    // The navigation sidebar is already outside the offered width.
                    DestinationViewport(isActive: active == route, size: pane.size,
                                        windowSize: route == .run ? pane.size : viewport,
                                        retained: Self.retainedPair.contains(route)) {
                        routeDestination(route)
                            .timingSurface("route", target: active == route ? route.rawValue : nil)
                    }
                }
            }
            .frame(width: pane.size.width, height: pane.size.height, alignment: .topLeading)
        }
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

    // MARK: - Window chrome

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

    /// Serving and Activity stay accessible from every workspace.
    @ToolbarContentBuilder
    private var contextToolbar: some ToolbarContent {
        ToolbarItem(id: "workbench.resources", placement: .automatic) {
            ToolbarResourceWrapper(appHost: appHost, onNavigate: navigate)
        }
        // AppKit retains the toolbar item's fitting width. Replace the item only
        // when its label changes between the icon and the full Activity button.
        if viewport.width < 920 {
            ToolbarItem(id: "workbench.activity.compact", placement: .primaryAction) {
                activityButton(compact: true)
            }
        } else {
            ToolbarItem(id: "workbench.activity", placement: .primaryAction) {
                activityButton(compact: false)
            }
        }
    }

    private func activityButton(compact: Bool) -> some View {
        ToolbarActivityWrapper(appHost: appHost, selectedRoute: selectedRoute, compact: compact, onNavigate: navigate)
    }
}

private struct SidebarContainerView: View {
    let appHost: AppHost
    @Binding var selectedRoute: AppRoute
    @ObservedObject private var reclaim: ReclaimCoordinator
    @ObservedObject private var watch: WatchCoordinator

    init(appHost: AppHost, selectedRoute: Binding<AppRoute>) {
        self.appHost = appHost
        _selectedRoute = selectedRoute
        _reclaim = ObservedObject(wrappedValue: appHost.reclaim)
        _watch = ObservedObject(wrappedValue: appHost.watch)
    }

    private var sidebarBadges: [AppRoute: String] {
        var badges: [AppRoute: String] = [:]
        if let reclaimBadge = reclaim.badgeText {
            badges[AppRoute.BadgeDestination.reclaim.route] = reclaimBadge
        }
        let alertCount = watch.activeAlerts.count
        if alertCount > 0 {
            badges[AppRoute.BadgeDestination.alerts.route] = "\(alertCount)"
        }
        return badges
    }

    var body: some View {
        AppSidebar(selectedRoute: $selectedRoute, badges: sidebarBadges,
                   counts: appHost.library.index.sidebarCounts)
            // An opaque sidebar instead of the vibrant list material, so the desktop never shows through.
            .scrollContentBackground(.hidden)
            .workbenchScrollBoundary()
            .background(WorkbenchColor.sidebar)
            .navigationSplitViewColumnWidth(min: WorkbenchSize.sidebarMinimum, ideal: WorkbenchSize.sidebarIdeal, max: WorkbenchSize.sidebarMaximum)
    }
}

private struct InventoryReviewSheetModifier: ViewModifier {
    @ObservedObject var servingInventory: ServingInventoryCoordinator
    let hosts: ModelHostsCoordinator

    private var isPresented: Binding<Bool> {
        Binding(
            get: { servingInventory.actionReview?.surface == .window },
            set: { if !$0 { servingInventory.cancelReview() } }
        )
    }

    func body(content: Content) -> some View {
        content.sheet(isPresented: isPresented, onDismiss: {
            servingInventory.cancelReview()
            Task { await servingInventory.refresh() }
        }) {
            ServingInventoryReviewSheet(inventory: servingInventory, hosts: hosts)
        }
    }
}

private struct SetupSheetModifier: ViewModifier {
    let appHost: AppHost
    @ObservedObject var setup: SetupCoordinator

    func body(content: Content) -> some View {
        content.sheet(isPresented: $setup.isPresented) {
            SetupAssistantView(appHost: appHost, coordinator: setup)
                .interactiveDismissDisabled(false)
        }
    }
}

private struct ModelUpdateSheetModifier: ViewModifier {
    let appHost: AppHost
    @ObservedObject var modelUpdates: ModelUpdateCoordinator
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.sheet(isPresented: $modelUpdates.isPresented) {
            ModelUpdateReviewSheet(coordinator: modelUpdates) { repo in
                appHost.intake.open(with: repo)
                openWindow(id: IntakeWindow.id)
            }
        }
    }
}

private struct RouteSubtitleModifier: ViewModifier {
    @ObservedObject var modelWorkflow: ModelWorkflowCoordinator
    @ObservedObject var trainedAdapters: TrainedAdapterServingCoordinator
    let selectedRoute: AppRoute
    let servingEndpointName: String?

    func body(content: Content) -> some View {
        let servingName = trainedAdapters.selectedJob.map { $0.repo + " · trained adapter" } ?? servingEndpointName
        content.navigationSubtitle(
            ContentView.subtitle(route: selectedRoute, workflow: modelWorkflow.workflow, servingName: servingName)
        )
    }
}

private struct WorkflowOutcomeAcknowledger: ViewModifier {
    @ObservedObject var modelWorkflow: ModelWorkflowCoordinator
    let selectedRoute: AppRoute
    @AppStorage(ContentView.acknowledgedOutcomeStorageKey) private var acknowledgedOutcome = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: selectedRoute) { _, _ in acknowledgeOutcomeOnItsPage() }
            .onChange(of: ContentView.outcomeKey(modelWorkflow.workflow)) { _, _ in acknowledgeOutcomeOnItsPage() }
            .onAppear { acknowledgeOutcomeOnItsPage() }
    }

    private func acknowledgeOutcomeOnItsPage() {
        guard selectedRoute == .prepare || selectedRoute == .activity else { return }
        acknowledgedOutcome = ContentView.outcomeKey(modelWorkflow.workflow)
    }
}

private struct ToolbarResourceWrapper: View {
    let appHost: AppHost
    let onNavigate: (AppRoute) -> Void

    var body: some View {
        SystemResourceHeader(
            resources: appHost.resources,
            endpoint: appHost.endpoint,
            hosts: appHost.modelHosts,
            servingInventory: appHost.servingInventory,
            appHost: appHost,
            onManageServing: { rowID in
                appHost.handoffs.send(ServingFocusRequest(rowID: rowID), as: .openServing)
                onNavigate(.run)
            },
            onRefreshServers: { await appHost.modelWorkflow.refreshServers() },
            onOpenHost: { host in
                appHost.handoffs.send(HostedModelsRequest(host: host), as: .openHostedModels)
                onNavigate(.library)
            },
            onUnload: { server in
                await appHost.unloadServing(server)
            }
        )
    }
}

private struct ToolbarActivityWrapper: View {
    let appHost: AppHost
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator
    @ObservedObject private var verification: VerificationCoordinator
    @ObservedObject private var comparison: ComparisonCoordinator
    @ObservedObject private var inference: InferenceTaskCoordinator
    @ObservedObject private var endpointTest: EndpointTestCoordinator
    @AppStorage(ContentView.acknowledgedOutcomeStorageKey) private var acknowledgedOutcome = ""
    let selectedRoute: AppRoute
    let compact: Bool
    let onNavigate: (AppRoute) -> Void

    init(appHost: AppHost, selectedRoute: AppRoute, compact: Bool, onNavigate: @escaping (AppRoute) -> Void) {
        self.appHost = appHost
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _verification = ObservedObject(wrappedValue: appHost.verification)
        _comparison = ObservedObject(wrappedValue: appHost.comparison)
        _inference = ObservedObject(wrappedValue: appHost.inferenceTasks)
        _endpointTest = ObservedObject(wrappedValue: appHost.endpointTest)
        self.selectedRoute = selectedRoute
        self.compact = compact
        self.onNavigate = onNavigate
    }

    var body: some View {
        let workflow = modelWorkflow.workflow
        let unacknowledged = (workflow.state == .failed || workflow.state == .verificationFailed)
            && ContentView.showsWorkflowBadge(
                route: selectedRoute,
                state: workflow.state,
                acknowledged: acknowledgedOutcome == ContentView.outcomeKey(workflow)
            )
        let status = ActivityToolbarStatus(
            workflow: workflow,
            history: modelWorkflow.history,
            statusUnavailable: appHost.conversionStatusError != nil,
            unacknowledgedFailure: unacknowledged,
            verifying: verification.activeModelPath != nil,
            comparing: comparison.activeRunID != nil,
            cleanupPending: comparison.cleanupPending,
            retryingCleanup: comparison.cleanupPending && comparison.isCancelling,
            reading: modelWorkflow.isLoadingHistory,
            saving: modelWorkflow.isSavingHistory
        )
        let active = ActivityInferenceRows.current(tasks: inference.activity, activePrompt: endpointTest.activeActivity).first
        ActivityToolbarButton(status: status, selected: selectedRoute == .activity, compact: compact, inference: active) {
            if let target = active?.id {
                appHost.handoffs.send(ActivityInferenceRequest(target: target), as: .revealInference)
            }
            let destination = active == nil ? status.destination : .activity
            if destination == .compare { appHost.compareHostedModels = false }
            onNavigate(destination)
        }
    }
}

/// Keep drafts and selection mounted at their last visible size. Only the
/// selected page receives changing window dimensions during a resize.
struct DestinationViewport<Content: View>: View {
    let isActive: Bool
    let size: CGSize
    let windowSize: CGSize
    let retained: Bool
    @ViewBuilder let content: () -> Content

    @State private var lastSize: CGSize?
    @State private var lastWindowSize: CGSize?

    @ViewBuilder private var page: some View {
        // Apply the two changing values inside the host. This leaves the rest
        // of the window environment stable across page switches.
        let destination = content()
            .environment(\.isRouteActive, isActive)
            .environment(\.workbenchViewport, isActive ? windowSize : lastWindowSize ?? windowSize)
        if retained {
            RetainedPage(isActive: isActive, content: destination)
        } else {
            destination.opacity(isActive ? 1 : 0)
        }
    }

    var body: some View {
        let proposed = isActive ? size : lastSize ?? size
        page
            .frame(width: proposed.width, height: proposed.height, alignment: .topLeading)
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

/// The split view supplies exact bounds. Let AppKit hide a retained page as
/// a unit, without changing isEnabled and measuring every control on both pages.
private struct RetainedPage<Content: View>: NSViewRepresentable {
    let isActive: Bool
    let content: Content

    struct Root: View {
        let content: Content
        let environment: EnvironmentValues

        var body: some View {
            // Forward scene actions such as openWindow to the nested host.
            content.environment(\.self, environment)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    func makeNSView(context: Context) -> RetainedPageHost<Root> {
        RetainedPageHost(root: Root(content: content, environment: context.environment))
    }

    func updateNSView(_ view: RetainedPageHost<Root>, context: Context) {
        view.update(root: Root(content: content, environment: context.environment), active: isActive)
    }
}

private final class RetainedPageHost<Content: View>: NSView {
    private let page: NSHostingView<Content>

    init(root: Content) {
        page = NSHostingView(rootView: root)
        super.init(frame: .zero)
        page.sizingOptions = []
        page.safeAreaRegions = []
        page.frame = bounds
        page.autoresizingMask = [.width, .height]
        addSubview(page)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(root: Content, active: Bool) {
        if !active, !page.isHidden, let responder = window?.firstResponder as? NSView {
            // A text field's editor can be owned by the window.
            let editor = responder as? NSTextView
            let owner = editor?.isFieldEditor == true ? editor?.delegate as? NSView : nil
            if responder.isDescendant(of: page) || owner?.isDescendant(of: page) == true {
                window?.makeFirstResponder(nil)
            }
        }
        page.rootView = root
        page.isHidden = !active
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
