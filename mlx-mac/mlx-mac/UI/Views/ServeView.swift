import SwiftUI

enum RunPortInput: Equatable {
    case automatic
    case explicit(Int)
    case invalid

    init(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { self = .automatic }
        else if let port = Int(value), (1...65535).contains(port) { self = .explicit(port) }
        else { self = .invalid }
    }

    var port: Int? {
        if case .explicit(let port) = self { return port }
        return nil
    }

    var error: String? {
        self == .invalid ? "Enter a port between 1 and 65535, or leave it blank for automatic selection." : nil
    }
}

/// AppKit can draw the current choice without laying out every ready model
/// on the first visit to Serving. Build the full menu on its first opening.
struct ServingModelPicker: NSViewRepresentable {
    let catalog: ReadyModelCatalog
    let version: UInt64
    let selectedPath: String?
    let choose: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton { context.coordinator.button }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.update(self)
        button.isEnabled = context.environment.isEnabled && !catalog.choices.isEmpty
    }

    @MainActor
    final class Coordinator: NSObject {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        private var picker: ServingModelPicker?
        private var expanded = false

        override init() {
            super.init()
            button.setAccessibilityIdentifier("serving-model-picker")
            button.setAccessibilityLabel("Model")
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.target = self
            button.action = #selector(selectModel)
            button.menu?.autoenablesItems = false
            NotificationCenter.default.addObserver(self, selector: #selector(populate),
                name: NSPopUpButton.willPopUpNotification, object: button)
        }

        func update(_ next: ServingModelPicker) {
            let previous = picker
            picker = next
            if previous?.version != next.version {
                if expanded { button.menu?.cancelTrackingWithoutAnimation() }
                expanded = false
            } else if previous?.selectedPath == next.selectedPath {
                return
            }
            if expanded {
                selectCurrent()
            } else {
                button.menu?.items = [item(for: next.selectedPath.flatMap(next.catalog.choice))]
            }
        }

        @objc private func populate() {
            guard !expanded, let picker else { return }
            expanded = true
            // Replace the choices together so AppKit can update the button once.
            var items = [item(for: nil)]
            items.reserveCapacity(picker.catalog.choices.count + 1)
            for model in picker.catalog.choices { items.append(item(for: model)) }
            button.menu?.items = items
            selectCurrent()
        }

        private func item(for model: ReadyModelCatalog.Choice?) -> NSMenuItem {
            let item = NSMenuItem(title: model?.name ?? "Choose a ready model", action: nil, keyEquivalent: "")
            item.representedObject = model?.id
            item.toolTip = model?.id
            item.isEnabled = model != nil
            return item
        }

        private func selectCurrent() {
            let path = picker?.selectedPath ?? ""
            let index = button.indexOfItem(withRepresentedObject: path)
            button.selectItem(at: max(0, index))
        }

        @objc private func selectModel() {
            guard let path = button.selectedItem?.representedObject as? String else { return }
            picker?.choose(path)
        }
    }
}

private struct ServingPortReview: Identifiable {
    let id = UUID()
    let slot: EndpointSlot
    let port: Int
}

struct ServeView: View {
    let appHost: AppHost
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator
    @ObservedObject private var endpoint: EndpointSupervisor
    @ObservedObject private var frontDoor: FrontDoorCoordinator
    @ObservedObject private var trainedAdapters: TrainedAdapterServingCoordinator
    @Environment(\.isRouteActive) private var isRouteActive
    @Environment(\.workbenchViewport) private var viewport
    // Only the selected tool needs a sheet. Keep reviews and the running
    // prompt separate so an asynchronous result cannot replace an open tool.
    private struct Panel: Identifiable {
        enum Destination {
            case tailnet(ServerInfo)
            case sources
            case keyWizard
            case clientSetup(ServerInfo)
            case memory(EndpointSlot)
            case profile(EndpointSlot)
            case splashEditor(existing: SplashPreset?, slotID: UUID?)
            case splashPreset(EndpointSlot)
            case router(selectedSlotID: UUID?)
            case recommendRoles
        }

        let id = UUID()
        let destination: Destination
    }

    @State private var panel: Panel?

    private func present(_ destination: Panel.Destination) {
        panel = Panel(destination: destination)
    }

    @State private var mode = ServeMode.saveEndpoint
    @State private var action: EndpointChangeReview?
    @State private var authenticationReview: EndpointAuthenticationReview?
    @State private var keyResetReview: WorkbenchKeyResetReview?
    @State private var workspaceSelection: String?
    @State private var inventoryFilter = ""
    @State private var inspectorScroll: ServingInspectorPresentation.Section?
    @State private var includesAvailable = false
    @State private var showsServerSetup = false
    @State private var portReview: ServingPortReview?
    @State private var actionError: String?
    @State private var openingExistingEndpoint = false
    @State private var newSlotResidency: EndpointResidency = .unloadAfterIdle(seconds: EndpointResidency.defaultIdleSeconds)
    @State private var newSlotRole: ServingRole? = nil
    @State private var requireAPIKey = true
    @State private var showsInternalPort = false
    @State private var splashPresets: [SplashPreset] = []
    @State private var loadedSplashPresets = false
    @State private var agentMemoryBudget: AgentMemoryBudget?
    @State private var selectedSplashPresetName = ""
    @State private var splashPresetError: String?
    @State private var endpointPortError: String?
    @State private var expandedDetails: Set<String> = []
    @State private var revealedModelPath: String?
    @State private var reportedActionError: String?
    private let onRouteSelection: (AppRoute) -> Void
    private let onEndpointSelection: (String?) -> Void
    @State private var runtime = "auto"
    @State private var inferenceOptions = LocalInferenceOptions()
    @State private var showsSetupOptions = false
    @State private var revealInferenceRevision = UUID()
    @State private var promptPresentation: EndpointTestPresentation?
    @State private var portText = ""
    @State private var endpointPortText = ""
    @State private var newSlotLoadOnRequest = true
    @StateObject private var fleetHold: FleetOverrideHold
    private var pendingFleetAction: PendingFleetAction? {
        get { fleetHold.pending }
        nonmutating set { fleetHold.pending = newValue }
    }
    @State private var showLoginItemPreview = false
    @State private var loginPlans: [LoginItemPlan] = []
    @State private var loginFitOverride = false
    @State private var loginPlist = ""
    @State private var loginBusy = false
    @State private var loginItemMessage: String?
    @State private var loginItemMessageIsError = false
    @State private var roleSplashPresetName = ""

    enum ServeMode: String, CaseIterable, Identifiable {
        case startNow = "Start now"
        case saveEndpoint = "Save as endpoint"
        var id: String { rawValue }
    }

    init(appHost: AppHost, initialReview: EndpointChangeReview? = nil, fleetHold: FleetOverrideHold? = nil,
         onEndpointSelection: @escaping (String?) -> Void = { _ in },
         onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        _action = State(initialValue: initialReview)
        _requireAPIKey = State(initialValue: true)
        _fleetHold = StateObject(wrappedValue: fleetHold ?? FleetOverrideHold())
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _frontDoor = ObservedObject(wrappedValue: appHost.frontDoor)
        _trainedAdapters = ObservedObject(wrappedValue: appHost.trainedAdapters)
        self.onRouteSelection = onRouteSelection
        self.onEndpointSelection = onEndpointSelection
    }

    // MARK: - State

    private var models: [LibraryModel] { appHost.librarySnapshot?.models ?? [] }

    private var selectedModel: LibraryModel? {
        guard let path = RunPresentation.shownModelPath(workflow: modelWorkflow.workflow, selectedModelPath: appHost.selectedModelPath) else { return nil }
        return appHost.libraryIndex.model(at: path)
    }

    private var presentation: RunPresentation {
        RunPresentation(
            workflow: modelWorkflow.workflow,
            model: selectedModel,
            servers: modelWorkflow.servers,
            serveInFlight: modelWorkflow.isServeSubmissionInFlight
        )
    }

    private var effectiveViewportWidth: CGFloat {
        let width = viewport.width > 0 ? viewport.width : (WorkbenchSize.assumedContentWidth + WorkbenchSpacing.pageInset * 2)
        return width - (width >= WorkbenchSize.Serving.splitMinimum ? WorkbenchSize.Serving.sidebar + 1 : 0)
    }

    private var layout: RunLayout { RunLayout(viewportWidth: effectiveViewportWidth) }
    private var portInput: RunPortInput { RunPortInput(portText) }
    private var innerWidth: CGFloat { layout.innerWidth }
    private var isCompact: Bool { layout.isCompact }
    private var isTwoLine: Bool { layout.isTwoLine }
    private var runningServers: [ServerInfo] { appHost.servingInventory.structural.snapshot.liveServers }

    var body: some View {
        let structural = appHost.servingInventory.structural
        let allModels = models
        let modelIndex = appHost.libraryIndex
        let allRows = ServingRows.build(slots: endpoint.fleet.slots, snapshot: structural.snapshot)
        let rows = ServingWorkspacePresentation.rows(allRows, includeAvailable: includesAvailable)
        let isWideSplit = viewport.width >= WorkbenchSize.Serving.splitMinimum
        let inventory = ServingRolesPresentation.Inventory(rows: rows, models: allModels,
            query: isWideSplit ? inventoryFilter : "")
        let activeRow = resolvedSelectedRow(in: rows)
        Group {
            if isWideSplit {
                HStack(spacing: 0) {
                    ServingModelList(appHost: appHost, listener: frontDoor.listening, roleRows: ServingRolesPresentation.roleRows(slots: endpoint.fleet.slots, rows: rows),
                        inventory: inventory, query: $inventoryFilter,
                        slots: endpoint.fleet.slots, models: allModels, states: endpoint.slotStates,
                        sourceIssueCount: structural.snapshot.sourceErrors.count,
                        selectedID: $workspaceSelection, includesAvailable: $includesAvailable,
                        choose: chooseModel, change: changeModel, toggle: toggleEndpoint,
                        removalAvailable: !endpoint.isChanging, remove: reviewServerRemoval,
                        add: openServerSetup, monitor: { onRouteSelection(.monitor) },
                        refresh: { Task { await refreshServing() } }, showSources: { present(.sources) },
                        recommendRoles: { present(.recommendRoles) })
                    Divider()
                    if inventory.filtering, let activeRow, !inventory.rows.contains(where: { $0.id == activeRow.id }) {
                        ContentUnavailableView {
                            Label("Selection hidden by filter", systemImage: "line.3.horizontal.decrease.circle")
                        } actions: {
                            Button("Clear filter") { inventoryFilter = "" }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        workspaceDetail(rows: rows, selectedRow: activeRow, structural: structural, modelIndex: modelIndex)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    WorkbenchAPIRowView(appHost: appHost, coordinator: appHost.frontDoor, endpoint: appHost.endpoint)
                        .padding(.horizontal, WorkbenchSpacing.md).padding(.top, WorkbenchSpacing.xs)
                    HStack {
                        Menu(activeRow.map { ServingWorkspacePresentation.name($0, models: allModels) } ?? "Choose endpoint") {
                            ForEach(rows) { row in
                                Button(ServingWorkspacePresentation.name(row, models: allModels)) { workspaceSelection = row.id; showsServerSetup = false }
                            }
                            Divider()
                            Toggle("Include available models", isOn: $includesAvailable)
                        }
                        Spacer()
                        Button("Serve a model", action: openServerSetup).accessibilityIdentifier("serving-add-model")
                        Button("Monitor") { onRouteSelection(.monitor) }
                        Button(structural.snapshot.sourceErrors.isEmpty ? "Serving Doctor" : "Serving Doctor (\(structural.snapshot.sourceErrors.count))") { present(.sources) }
                            .help(structural.snapshot.sourceErrors.isEmpty ? "Check serving connections and endpoints that need attention."
                                  : ServingWorkspacePresentation.sourceIssueTitle(structural.snapshot.sourceErrors.count))
                    }.padding(WorkbenchSpacing.md)
                    Divider()
                    workspaceDetail(rows: rows, selectedRow: activeRow, structural: structural, modelIndex: modelIndex)
                }
            }
        }
        .onChange(of: workspaceSelection) { _, new in
            if new != nil { showsServerSetup = false }
        }
        .onChange(of: activeRow.map { ServingWorkspacePresentation.name($0, models: allModels) }, initial: true) { _, name in
            onEndpointSelection(name)
        }
        .onChange(of: rows.map(\.id), initial: true) { _, ids in
            if isRouteActive, shownPath != revealedModelPath { focusShownModel() }
            if let selection = workspaceSelection, !ids.contains(selection) { workspaceSelection = ids.first }
            else if workspaceSelection == nil && !showsServerSetup { workspaceSelection = ids.first }
        }
        .onChange(of: shownPath, initial: true) { old, _ in
            if old != shownPath { inferenceOptions = .init() }
            focusShownModel()
        }
        .onChange(of: endpoint.fleet.slots.map(\.id)) { old, new in
            if showsServerSetup, let id = new.first(where: { !old.contains($0) }) {
                workspaceSelection = "endpoint-\(id.uuidString)"; showsServerSetup = false
            }
        }
        .onChange(of: appHost.handoffs[.openServing], initial: true) { _, _ in focusRequestedServer() }
        .onChange(of: appHost.handoffs[.serveWithRuntime], initial: true) { _, _ in applyRequestedRuntime() }
        .onChange(of: appHost.handoffs[.reopenPromptTest], initial: true) { _, _ in reopenPrompt() }
        .sheet(item: $panel) { panel in
            panelContent(panel.destination, rows: allRows, structural: structural)
        }
        .sheet(item: $portReview) { review in portReviewSheet(review) }
        .sheet(item: gated($action)) { pending in confirmation(pending) }
        .sheet(item: gated($authenticationReview)) { review in authenticationConfirmation(review) }
        .sheet(item: gated($keyResetReview)) { review in keyResetConfirmation(review) }
        .sheet(item: $promptPresentation) { presentation in
            EndpointTestSheet(presentation: presentation, coordinator: appHost.endpointTest, showActivity: { id in
                promptPresentation = nil
                appHost.handoffs.send(ActivityInferenceRequest(target: .prompt(id)), as: .revealInference)
                onRouteSelection(.activity)
            }) {
                guard let request = ClientWiringRequest.forServer(presentation.server) else { return }
                appHost.handoffs.send(request, as: .wireClient)
                onRouteSelection(.clientSetup)
            }
        }
        .modifier(ServeViewLifecycleTaskModifier(
            isRouteActive: isRouteActive,
            onTask: { await loadSplashPresets() },
            onRouteTask: {
                async let discovery: Void = refreshDiscovery()
                await modelWorkflow.refreshServers()
                await discovery
            },
            onRouteActiveChanged: { active in
                if active { focusShownModel(); focusRequestedServer(); applyRequestedRuntime(); reopenPrompt() }
                else { closePrompt() }
            },
            onAppear: {
                if endpointPortText.isEmpty {
                    endpointPortText = String(suggestedPort)
                }
            },
            onDisappear: closePrompt
        ))
        .modifier(ServeViewServerSyncModifier(
            selectedModelPath: selectedModel?.item.path,
            servers: modelWorkflow.servers,
            serversError: modelWorkflow.serversError,
            onSelectedModelChanged: {
                selectedSplashPresetName = ""
                runtime = "auto"
                newSlotRole = nil
            },
            onServersChanged: { servers in trainedAdapters.receiveServers(servers, error: modelWorkflow.serversError) },
            onServersErrorChanged: { error in trainedAdapters.receiveServers(modelWorkflow.servers, error: error) }
        ))
        .modifier(ServeViewFormSyncModifier(
            selectedSplashPresetName: selectedSplashPresetName,
            newSlotLoadOnRequest: newSlotLoadOnRequest,
            requireAPIKey: requireAPIKey,
            inferenceOptions: inferenceOptions,
            runtime: runtime,
            mode: mode,
            servingProfile: modelWorkflow.servingProfile,
            portText: portText,
            onSplashPresetChanged: { name in
                if !name.isEmpty { newSlotLoadOnRequest = true; inferenceOptions.sharedPrefixCacheMiB = nil }
                inferenceOptions = inferenceContext.normalized(inferenceOptions)
                modelWorkflow.invalidateServePreview()
            },
            onLoadOnRequestChanged: { enabled in
                if !enabled {
                    inferenceOptions.clearRequestDefaults()
                    inferenceOptions.sharedPrefixCacheMiB = nil
                }
            },
            onRequireAPIKeyChanged: { required in
                if !required { inferenceOptions.sharedPrefixCacheMiB = nil }
            },
            onInferenceOptionsChanged: { modelWorkflow.invalidateServePreview() },
            onRuntimeChanged: {
                inferenceOptions = inferenceContext.normalized(inferenceOptions)
                modelWorkflow.invalidateServePreview()
            },
            onModeChanged: { value in
                if value == .startNow {
                    inferenceOptions.clearRequestDefaults()
                    inferenceOptions.sharedPrefixCacheMiB = nil
                }
                inferenceOptions = inferenceContext.normalized(inferenceOptions)
                modelWorkflow.invalidateServePreview()
            },
            onServingProfileChanged: {
                inferenceOptions = inferenceContext.normalized(inferenceOptions)
            },
            onPortChanged: { modelWorkflow.invalidateServePreview() }
        ))
    }

    @ViewBuilder
    private func panelContent(_ destination: Panel.Destination, rows: [ServingRow],
                              structural: ServingInventoryCoordinator.StructuralState) -> some View {
        switch destination {
        case .tailnet(let server):
            TailnetSharingWizard(server: server, coordinator: appHost.tailnetSharing)
        case .sources:
            sourceIssuesSheet(rows: rows, structural: structural)
        case .keyWizard:
            WorkbenchKeyWizard(appHost: appHost)
        case .clientSetup(let server):
            ClientSetupWizard(appHost: appHost, server: server, onRouteSelection: onRouteSelection)
        case .memory(let slot):
            EndpointMemoryReviewSheet(slot: slot, endpoint: endpoint, api: appHost.api)
        case .profile(let slot):
            EndpointProfileSheet(slot: slot, endpoint: endpoint, profiles: appHost.servingProfiles)
        case .splashEditor(let existing, let slotID):
            SplashPresetEditor(api: appHost.api, existing: existing) { preset in
                await loadSplashPresets(force: true)
                if let slotID, let slot = endpoint.fleet.slots.first(where: { $0.id == slotID }) {
                    let isRunningHealthy: Bool = {
                        if case .running = endpoint.slotStates[slotID] { return true }
                        return false
                    }()
                    if isRunningHealthy {
                        present(.splashPreset(slot))
                    } else {
                        _ = await endpoint.setSlotSplashPreset(id: slot.id, preset: preset)
                        actionError = endpoint.lastError
                    }
                } else {
                    selectedSplashPresetName = preset.name
                }
            }
        case .splashPreset(let slot):
            SplashPresetApplySheet(slot: slot, endpoint: endpoint, api: appHost.api,
                                   onEditPreset: { preset in present(.splashEditor(existing: preset, slotID: slot.id)) })
        case .router(let selectedSlotID):
            FleetRouterSheet(appHost: appHost, selectedSlotID: selectedSlotID)
        case .recommendRoles:
            RoleRecommendationsSheet(appHost: appHost, endpoint: endpoint) { panel = nil }
        }
    }

    private var workspaceRows: [ServingRow] {
        ServingWorkspacePresentation.rows(servingRows, includeAvailable: includesAvailable)
    }

    private func resolvedSelectedRow(in rows: [ServingRow]) -> ServingRow? {
        guard !showsServerSetup, trainedAdapters.selectedJob == nil else { return nil }
        return rows.first { $0.id == workspaceSelection } ?? rows.first
    }

    private var selectedWorkspaceRow: ServingRow? {
        resolvedSelectedRow(in: workspaceRows)
    }

    private func workspaceDetail(
        rows: [ServingRow],
        selectedRow: ServingRow?,
        structural: ServingInventoryCoordinator.StructuralState,
        modelIndex: LibraryModelIndex
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                if let pending = pendingFleetAction {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                        InlineMessage(kind: .warning, text: "Fleet memory: \(pending.summary). Enable anyway?")
                        HStack {
                            Button("Cancel") { pendingFleetAction = nil }
                            Spacer()
                            Button("Enable anyway") { pending.confirm(); pendingFleetAction = nil }
                                .buttonStyle(.workbenchPrimary)
                        }
                    }.padding(WorkbenchSpacing.md).accessibilityIdentifier("serving-memory-override")
                }
                if endpoint.fleet.slots.contains(where: { $0.enabled && $0.apiKeySHA256 != endpoint.fleet.frontDoor?.apiKeySHA256 }) {
                    HStack(spacing: WorkbenchSpacing.sm) {
                        InlineMessage(kind: .warning, text: "Some models use separate ports and aren't on the unified Workbench API yet.")
                        Button("Route all on Workbench API") {
                            actionError = nil
                            Task {
                                guard await endpoint.routeAllEndpointsThroughWorkbenchAPI() else {
                                    actionError = endpoint.lastError
                                    return
                                }
                                await frontDoor.startProtected(using: endpoint)
                                actionError = frontDoor.error ?? endpoint.lastError
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(endpoint.isChanging || appHost.frontDoor.busy)
                        .accessibilityIdentifier("serving-route-all-workbench-api")
                    }
                    .padding(.horizontal, WorkbenchSpacing.md)
                    .padding(.top, WorkbenchSpacing.sm)
                }
                if let row = selectedRow { connectionBar(row, structural: structural) }
                if let error = visibleActionError(structural: structural) {
                    HStack(alignment: .top, spacing: WorkbenchSpacing.xs) {
                        InlineMessage(kind: .error, text: error)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                        if actionError != nil {
                            Button {
                                actionError = nil
                            } label: {
                                Label("Dismiss", systemImage: "xmark.circle.fill")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .help("Dismiss message")
                            .accessibilityIdentifier("serving-dismiss-error")
                        }
                    }
                    .padding(WorkbenchSpacing.md)
                }
                workspaceScroll(rows: rows, selectedRow: selectedRow, structural: structural, modelIndex: modelIndex)
            }
            .accessibilityIdentifier("serving-model-workspace")
        }
    }

    private func workspaceScroll(
        rows: [ServingRow],
        selectedRow: ServingRow?,
        structural: ServingInventoryCoordinator.StructuralState,
        modelIndex: LibraryModelIndex
    ) -> some View {
        ScrollViewReader { proxy in
            workspaceContent(rows: rows, selectedRow: selectedRow, structural: structural, modelIndex: modelIndex)
                .onChange(of: inspectorScroll) { _, target in
                    guard let target else { return }
                    withAnimation { proxy.scrollTo(target, anchor: .top) }
                    inspectorScroll = nil
                }
        }
    }

    private func workspaceContent(
        rows: [ServingRow],
        selectedRow: ServingRow?,
        structural: ServingInventoryCoordinator.StructuralState,
        modelIndex: LibraryModelIndex
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                if let request = appHost.handoffs[.returnToUse] {
                    HStack {
                        Text("Review this server, then return to your session.").font(WorkbenchTypography.secondary)
                        Spacer()
                        ServeReturnToUseButton(useWorkspace: appHost.useWorkspace) {
                            await returnToUse(request)
                        }
                    }
                }
                if trainedAdapters.selectedJob != nil {
                    TrainedAdapterRunPanel(coordinator: trainedAdapters, reviewEndpoint: { preview in
                        try await endpoint.reviewTrainedAdapterEndpoint(
                            binding: preview.binding, port: preview.port,
                            loadOnRequest: preview.loadOnRequest, requireAPIKey: preview.requireAPIKey
                        )
                    }, saveAsEndpoint: { review in
                        await endpoint.addTrainedAdapterSlot(
                            binding: review.binding, port: review.port, allowUnverified: true,
                            loadOnRequest: review.loadOnRequest, requireAPIKey: review.requireAPIKey,
                            review: review
                        )
                        await modelWorkflow.refreshServers()
                        return endpoint.lastError
                    }) { await modelWorkflow.refreshServers() }
                } else if let row = selectedRow {
                    selectedWorkspace(row, rows: rows, structural: structural, modelIndex: modelIndex)
                } else {
                    newServerWorkspace(hasRows: !rows.isEmpty, readyModels: modelIndex.readyEndpoints)
                }
                if !endpoint.pendingStops.isEmpty {
                    Button("Retry stopping servers") { Task { await endpoint.retryPendingStops() } }.disabled(endpoint.isChanging)
                }
            }
            .padding(WorkbenchSpacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("run-content-scroll")
    }

    private func newServerWorkspace(hasRows: Bool, readyModels: ReadyModelCatalog) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Serve a model").font(WorkbenchTypography.pageTitle)
                Spacer()
                if hasRows { Button("Back to endpoints") { showsServerSetup = false } }
            }
            HStack {
                Text("Model")
                ReadyModelPicker(catalog: readyModels, version: appHost.librarySnapshotVersion,
                                 selectedPath: selectedModel?.item.path) { path in
                    guard let model = appHost.libraryIndex.readyEndpoint(at: path) else { return }
                    appHost.selectedModelPath = path
                    modelWorkflow.prepareServe(model: model)
                    showsServerSetup = true
                }
            }
            if selectedModel != nil {
                serveSection(presentation)
            } else {
                Text("Choose a model from Library to configure its API and serving settings.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                Button("Open Library") { onRouteSelection(.library) }
            }
        }
    }

    /// The selected row's runtime: explicit slot override, else running server's, else the endpoint's model and profile.
    private func workspaceContext(_ row: ServingRow, modelIndex: LibraryModelIndex) -> ServingInferenceContext {
        let server = ServingWorkspacePresentation.server(row)
        if case .endpoint(let slot, _, _) = row {
            return ServingInferenceContext.resolve(model: modelIndex.model(for: slot.modelPath),
                override: slot.runtime ?? server?.runtime ?? "auto", profile: slot.servingProfile, chip: appHost.hardwareProfile.chip)
        }
        return ServingInferenceContext(runtime: server?.runtime ?? "auto", chip: appHost.hardwareProfile.chip)
    }

    /// Pinned above the scrolling inspector: state, address, port, key and Start or Stop.
    @ViewBuilder
    private func connectionBar(_ row: ServingRow, structural: ServingInventoryCoordinator.StructuralState) -> some View {
        Group {
            if effectiveViewportWidth >= 920 {
                HStack(spacing: WorkbenchSpacing.md) {
                    connectionIdentity(row).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    connectionAddress(row)
                    connectionControls(row, structural: structural)
                }
            } else if effectiveViewportWidth >= 560 {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    connectionIdentity(row)
                    HStack(spacing: WorkbenchSpacing.sm) {
                        connectionAddress(row)
                        Spacer(minLength: 0)
                        connectionControls(row, structural: structural)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    connectionIdentity(row)
                    connectionAddress(row)
                    connectionControls(row, structural: structural)
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, WorkbenchSpacing.lg)
        .padding(.vertical, WorkbenchSpacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkbenchColor.surface)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("serving-connection-bar")
    }

    private func connectionIdentity(_ row: ServingRow) -> some View {
        let name = ServingWorkspacePresentation.name(row, models: models)
        return HStack(spacing: WorkbenchSpacing.xs) {
            Circle().fill(ServingWorkspacePresentation.dotColor(row, states: endpoint.slotStates)).frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                Text(name).font(WorkbenchTypography.emphasis).lineLimit(1).truncationMode(.middle).help(name)
                ServingStatusLabel(row: row, states: endpoint.slotStates, compact: true)
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    .lineLimit(1).truncationMode(.tail)
            }
        }
    }

    @ViewBuilder
    private func connectionAddress(_ row: ServingRow) -> some View {
        if let url = ServingWorkspacePresentation.baseURL(row, listener: frontDoor.listening) {
            HStack(spacing: WorkbenchSpacing.xs) {
                Text(url).font(WorkbenchTypography.value).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                    .help("Base URL. Loopback only: reachable from this Mac.")
                Button { ServedModelsSelection.copy(url) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("Copy base URL")
                    .accessibilityLabel("Copy base URL").accessibilityIdentifier("serving-copy-base-url")
            }
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxs)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip))
        }
    }

    private func connectionControls(_ row: ServingRow, structural: ServingInventoryCoordinator.StructuralState) -> some View {
        let server = ServingWorkspacePresentation.server(row)
        return HStack(spacing: WorkbenchSpacing.sm) {
            if case .endpoint(let slot, _, _) = row {
                if !slot.isTrainedAdapter && slot.removalStopPending != true {
                    ServingModelChangeButton(slot: slot, models: models, slots: endpoint.fleet.slots,
                                             disabled: endpoint.isChanging || endpoint.pendingStops[slot.id] != nil) { model in
                        changeModel(of: slot, to: model)
                    }
                }
                let isUnified = ServingWorkspacePresentation.routedPort(row, listener: frontDoor.listening) != nil
                if !isUnified {
                    ServingPortControl(
                        slot: slot,
                        isDisabled: endpoint.isChanging || endpoint.pendingStops[slot.id] != nil || slot.splashPresetName != nil
                    ) { portText in
                        reviewConnectionPort(slot, portText: portText)
                    }
                    .id(slot.id)
                }
                Toggle(isOn: Binding(get: { slot.apiKeySHA256 != nil }, set: { value in
                    if value != (slot.apiKeySHA256 != nil) { prepareAuthentication(slot, required: value) }
                })) {
                    Image(systemName: slot.apiKeySHA256 != nil ? "lock.fill" : "lock.open")
                }
                .toggleStyle(.button)
                .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                .accessibilityLabel("Protected by Workbench key")
                .accessibilityIdentifier("serving-require-api-key")
                .help((slot.apiKeySHA256 != nil ? "Protected: clients need the API key. " : "Open: any local client can connect. ")
                      + ServingInspectorPresentation.caption(.requireKey))
                ServeEndpointToggleButton(
                    slot: slot,
                    endpoint: endpoint,
                    comparison: appHost.comparison,
                    mayStop: changes.mayStop(slot),
                    onStop: { Task { if let error = await changes.stop(slot) { actionError = error } } },
                    onStart: { prepare(slot: slot, remove: false) }
                )
                if case .degraded = endpoint.slotStates[slot.id] {
                    Button("Restart") {
                        actionError = nil
                        Task {
                            _ = await endpoint.recoverSlot(id: slot.id)
                            actionError = endpoint.lastError
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                    .accessibilityIdentifier("serving-restart-degraded")
                }
            } else {
                if let server {
                    Image(systemName: server.apiKeySHA256 == nil ? "lock.open" : "lock.fill")
                        .foregroundStyle(WorkbenchColor.muted)
                        .help(server.apiKeySHA256 == nil ? "No API key required" : "API key required")
                        .accessibilityLabel(server.apiKeySHA256 == nil ? "No API key required" : "API key required")
                }
                if let service = ServingWorkspacePresentation.service(row), service.canStop {
                    Button("Stop server…") { Task { await appHost.servingInventory.prepare(.stop, service: service) } }
                        .buttonStyle(.workbenchPrimary)
                        .disabled(!appHost.servingInventory.mayChange(service) || structural.isChanging)
                }
            }
        }
    }

    private func selectedWorkspace(
        _ row: ServingRow,
        rows: [ServingRow],
        structural: ServingInventoryCoordinator.StructuralState,
        modelIndex: LibraryModelIndex
    ) -> some View {
        var slot: EndpointSlot?
        if case .endpoint(let value, _, _) = row { slot = value }
        let server = ServingWorkspacePresentation.server(row)
        let context = workspaceContext(row, modelIndex: modelIndex)
        let sections = ServingInspectorPresentation.sections(for: slot?.role, typedTasks: server?.runtime == "tasks")
            .filter { $0 != .acceleration || slot != nil || !unmanagedAcceleration(server).isEmpty }
        return ServingInspector(
            sections: sections,
            endpoint: endpoint, slot: slot, context: context,
            onManageProfile: { _ in
                if let slot { present(.profile(slot)) }
            },
            onEditSplashPreset: slot.map { s in
                {
                    if let name = s.splashPresetName, let existing = splashPresets.first(where: { $0.name == name }) {
                        present(.splashEditor(existing: existing, slotID: s.id))
                    } else {
                        present(.splashPreset(s))
                    }
                }
            },
            onManageStrataProfiles: slot.map { s in { present(.profile(s)) } }
        ) { section in
            switch section {
            case .status: statusSection(row, rows: rows, structural: structural, modelIndex: modelIndex)
            case .load: loadSection(row, structural: structural, modelIndex: modelIndex)
            case .inference: unmanagedInferenceSection(row)
            case .acceleration: ServingInferenceEvidenceView(rows: unmanagedAcceleration(server))
            case .access: accessSection(row)
            case .tasks: tasksSection(row, modelIndex: modelIndex)
            }
        }
        .id(row.id)
    }

    private func statusSection(
        _ row: ServingRow,
        rows: [ServingRow],
        structural: ServingInventoryCoordinator.StructuralState,
        modelIndex: LibraryModelIndex
    ) -> some View {
        let server = ServingWorkspacePresentation.server(row)
        let name = ServingWorkspacePresentation.name(row, models: models)
        let providerRole = ServingWorkspacePresentation.provider(row)
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if case .endpoint(let slot, _, _) = row {
                let slotModel = modelIndex.model(at: slot.modelPath)
                let assignableRoles = ServingRole.allCases.filter { role in
                    let freeOrSame = !endpoint.fleet.slots.contains { $0.id != slot.id && $0.role == role }
                    let accepted = slotModel.map { ServingRolesPresentation.accepts(role, $0) } ?? true
                    return freeOrSame && accepted
                }
                LabeledContent("Role") {
                    Picker("Role", selection: Binding<ServingRole?>(
                        get: { slot.role },
                        set: { newRole in
                            guard newRole != slot.role else { return }
                            actionError = nil
                            Task {
                                await endpoint.updateSlot(id: slot.id, modelPath: slot.modelPath, port: slot.port, role: newRole)
                                actionError = endpoint.lastError
                            }
                        }
                    )) {
                        Text("Unassigned").tag(ServingRole?.none)
                        ForEach(assignableRoles) { candidateRole in
                            Text(candidateRole.title).tag(Optional(candidateRole))
                        }
                    }
                    .labelsHidden()
                    .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                    .accessibilityIdentifier("serving-slot-role-picker")
                }
            } else {
                LabeledContent("Role", value: providerRole)
            }
            if let server, server.jit == true {
                LabeledContent("Model state", value: (server.modelState ?? "unknown").capitalized)
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        servingObservabilityBadges(row, server: server)
                        if let reason = ServingWorkspacePresentation.attentionReason(row, states: endpoint.slotStates) {
                            let isDegraded: Bool = {
                                if case .endpoint(let slot, _, _) = row, case .degraded = endpoint.slotStates[slot.id] { return true }
                                return false
                            }()
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                                Label {
                                    Text(reason + " " + (isDegraded ? ServingWorkspacePresentation.degradedNextStep : ServingWorkspacePresentation.attentionNextStep))
                                        .textSelection(.enabled)
                                } icon: {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WorkbenchColor.failure)
                                }
                                .font(WorkbenchTypography.secondary)
                                .accessibilityIdentifier("serving-attention-reason")
                                if case .endpoint(let slot, _, _) = row {
                                    let logPath = server?.logPath ?? endpoint.lastLogPath(for: slot.id)
                                    let needsBackendHelp = reason.localizedCaseInsensitiveContains("backend")
                                        || reason.localizedCaseInsensitiveContains("architecture")
                                        || reason.localizedCaseInsensitiveContains("unsupported")
                                    let canSwitchToSplash = needsBackendHelp && !slot.isTrainedAdapter && slot.runtime != "splash"
                                    let primaryActions = Group {
                                        if canSwitchToSplash {
                                            Button("Switch to Splash & restart") {
                                                actionError = nil
                                                Task {
                                                    _ = await endpoint.updateSlotRuntime(id: slot.id, runtime: "splash")
                                                    actionError = endpoint.lastError
                                                }
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                            .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                                            .accessibilityIdentifier("serving-switch-splash")
                                        }
                                        Button("Restart server") {
                                            actionError = nil
                                            Task {
                                                _ = await endpoint.recoverSlot(id: slot.id)
                                                actionError = endpoint.lastError
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                                        .accessibilityIdentifier("serving-restart-server")
                                        if slot.enabled {
                                            Button("Disable") {
                                                actionError = nil
                                                Task {
                                                    await endpoint.setSlotEnabled(id: slot.id, false)
                                                    actionError = endpoint.lastError
                                                }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                                            .accessibilityIdentifier("serving-disable-server")
                                        }
                                    }
                                    let secondaryActions = Group {
                                        if let logPath {
                                            Button("Reveal log") {
                                                let url = URL(fileURLWithPath: logPath)
                                                if FileManager.default.fileExists(atPath: logPath) {
                                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                                } else {
                                                    NSWorkspace.shared.open(url.deletingLastPathComponent())
                                                }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .accessibilityIdentifier("serving-reveal-log")
                                        }
                                        if needsBackendHelp {
                                            Button("Open Health") {
                                                onRouteSelection(.health)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .accessibilityIdentifier("serving-open-health")
                                        }
                                        Button("Remove…", role: .destructive) {
                                            reviewServerRemoval(slot)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(endpoint.isChanging)
                                        .accessibilityIdentifier("serving-attention-remove-server")
                                    }
                                    ViewThatFits(in: .horizontal) {
                                        HStack(spacing: WorkbenchSpacing.xs) {
                                            primaryActions
                                            secondaryActions
                                        }
                                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                                            HStack(spacing: WorkbenchSpacing.xs) { primaryActions }
                                            HStack(spacing: WorkbenchSpacing.xs) { secondaryActions }
                                        }
                                    }
                                }
                            }
                            .padding(WorkbenchSpacing.sm)
                            .background(WorkbenchColor.failure.opacity(WorkbenchTint.wash), in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                        }
                    }
                    Spacer()
                    if case .endpoint(let slot, _, let service) = row {
                        if slot.usesJIT, slot.enabled, let service, service.canUnload {
                            Button("Unload model…") { Task { await appHost.servingInventory.prepare(.unload, service: service) } }
                                .disabled(structural.isChanging || !appHost.servingInventory.mayChange(service))
                                .accessibilityIdentifier("serving-unload-model")
                        }
                        if slot.removalStopPending == true {
                            Button("Retry removal…") { reviewServerRemoval(slot) }
                                .disabled(endpoint.isChanging)
                                .accessibilityIdentifier("serving-retry-removal")
                        } else {
                            slotMenu(slot, server: server, service: service, name: name, structural: structural)
                            Button(role: .destructive) { reviewServerRemoval(slot) } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(WorkbenchColor.failure)
                            }
                            .buttonStyle(.borderless)
                            .disabled(endpoint.isChanging)
                            .accessibilityLabel("Remove server")
                            .accessibilityIdentifier("serving-remove-server")
                            .help("Remove this saved server…")
                        }
                    }
                }
                if let server, !ServingWorkspacePresentation.removalPending(row) {
                    HStack(spacing: WorkbenchSpacing.sm) { promptButtons(server, name: name, modelIndex: modelIndex) }
                }
            }
            ServingSiblingEndpoints(row: row, rows: rows) { workspaceSelection = $0 }
            statusConnection(row)
        }
    }

    @ViewBuilder
    private func statusConnection(_ row: ServingRow) -> some View {
        let server = ServingWorkspacePresentation.server(row)
        let apiModelID = ServingWorkspacePresentation.modelID(row)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            ServingConnectionField(title: "Model ID", value: apiModelID, identifier: "serving-copy-model-id", compact: true)
            if let filePath = ServingWorkspacePresentation.modelPath(row), filePath != apiModelID {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Text("Model files")
                        .font(WorkbenchTypography.label)
                        .foregroundStyle(WorkbenchColor.muted)
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Text(filePath)
                            .font(WorkbenchTypography.compactValue)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: WorkbenchSpacing.xxs)
                        Button { ServedModelsSelection.copy(filePath) } label: {
                            Image(systemName: "doc.on.doc")
                                .font(WorkbenchTypography.metadata)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy model folder path")
                        .accessibilityLabel("Copy model folder path")
                        Button {
                            let url = URL(fileURLWithPath: filePath)
                            if FileManager.default.fileExists(atPath: filePath) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } else {
                                NSWorkspace.shared.open(url.deletingLastPathComponent())
                            }
                        } label: {
                            Image(systemName: "folder")
                                .font(WorkbenchTypography.metadata)
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal in Finder")
                        .accessibilityLabel("Reveal in Finder")
                    }
                    .accessibilityIdentifier("serving-model-files")
                }
            }
            if let server {
                Text(server.runtime == "tasks" ? "Typed task API · /v1/tasks" : server.jit == true ? "OpenAI Chat Completions · Responses · Anthropic Messages" : "OpenAI Chat Completions")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            if let server, server.runtime == "splash" {
                SplashContextRows(server: server, isActive: isRouteActive)
                if case .endpoint(let slot, _, _) = row,
                   let presetName = slot.splashPresetName,
                   let preset = splashPresets.first(where: { $0.name == presetName }) {
                    if let cachedStates = preset.tuning.cachedStates {
                        LabeledContent("Cached states", value: cachedStates)
                    }
                    if preset.tuning.persistentCache == true {
                        LabeledContent("Persistent SSD cache", value: "Enabled")
                    }
                    if let maxDiskGB = preset.tuning.maxCacheDiskGB {
                        LabeledContent("SSD cache quota", value: maxDiskGB == 0 ? "Off" : "\(maxDiskGB.formatted()) GB")
                    }
                    if let wait = preset.executionWaitSeconds, wait > 0 {
                        LabeledContent("Execution wait", value: "\(wait) s")
                    }
                }
                if server.modelState == "failed" {
                    InlineMessage(kind: .error, text: "Splash failed to load. Review the server log for details.")
                    if case .endpoint(let slot, _, _) = row, slot.splashPresetName != nil {
                        Button("Review Splash launch…") { present(.splashPreset(slot)) }
                            .disabled(endpoint.pendingStops[slot.id] != nil)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func accessSection(_ row: ServingRow) -> some View {
        let server = ServingWorkspacePresentation.server(row)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if case .endpoint(let slot, _, _) = row {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                        if let hash = slot.apiKeySHA256 {
                            HStack {
                                Button("Copy API key") {
                                    do { ServedModelsSelection.copyCredential(try EndpointCredentialStore.token(for: hash)) }
                                    catch { actionError = AppHost.render(error) }
                                }.accessibilityIdentifier("serving-copy-api-key")
                                if hash == endpoint.fleet.frontDoor?.apiKeySHA256 {
                                    Button("Reset Workbench key…") { prepareWorkbenchKeyReset() }.disabled(endpoint.isChanging)
                                        .accessibilityIdentifier("serving-reset-workbench-key")
                                }
                            }
                        }
                        if let door = endpoint.fleet.frontDoor {
                            if slot.apiKeySHA256 == door.apiKeySHA256 {
                                Text("Uses the Workbench key · routed at 127.0.0.1:\(String(door.port)) while the Workbench API runs.")
                                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                            } else if slot.apiKeySHA256 != nil {
                                Button("Use Workbench key…") { prepareAuthentication(slot, required: true) }
                                    .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                                    .accessibilityIdentifier("serving-use-front-door-key")
                            }
                        }
                }
            }
            if let server, server.jit == true, UseChatClient.supports(server) {
                ServeTailnetAddressField(tailnet: appHost.tailnetSharing, port: server.port)
                Button("Share via Tailscale…") { present(.tailnet(server)) }
                    .accessibilityIdentifier("serving-share-tailnet")
            }
            if let server, WireEndpoint(server: server) != nil {
                ServingClientSetup(appHost: appHost, server: server, onRouteSelection: onRouteSelection)
                    .id("clients-\(server.id)")
            } else {
                Text(server?.runtime == "tasks" ? "This model uses the typed task API. Copy its API address and run a task from Tasks." : "Start this endpoint to connect an app.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            if let quickTarget = quickConnectTarget(for: row) {
                ServeQuickConnectDisclosure(
                    frontDoor: appHost.frontDoor,
                    target: quickTarget,
                    server: ServingWorkspacePresentation.server(row)
                )
            }
            if case .endpoint(let slot, _, _) = row {
                DisclosureGroup("Internal backend port", isExpanded: $showsInternalPort) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        ServingPortControl(
                            slot: slot,
                            isDisabled: endpoint.isChanging || endpoint.pendingStops[slot.id] != nil || slot.splashPresetName != nil
                        ) { portText in
                            reviewConnectionPort(slot, portText: portText)
                        }
                        .id(slot.id)
                        Text("Internal loopback port: http://127.0.0.1:\(slot.port)/v1")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    .padding(.top, WorkbenchSpacing.xxs)
                }
                .font(WorkbenchTypography.secondary)
            }
        }
    }

    private func quickConnectTarget(for row: ServingRow) -> QuickConnectTarget? {
        let server = ServingWorkspacePresentation.server(row)
        if let server, let target = QuickConnectTarget.direct(server: server, baseURL: ServingWorkspacePresentation.baseURL(row)) {
            return target
        }
        if case .endpoint(let slot, _, _) = row {
            return QuickConnectTarget.direct(slot: slot, server: server)
        }
        if let baseURL = ServingWorkspacePresentation.baseURL(row) {
            let modelID = ServingWorkspacePresentation.modelID(row)
            guard !modelID.isEmpty else { return nil }
            return QuickConnectTarget(
                baseURL: baseURL,
                modelID: modelID,
                requiresAPIKey: false,
                isFrontDoor: false,
                supportsChat: true,
                statusLabel: ServingWorkspacePresentation.status(row, states: endpoint.slotStates)
            )
        }
        return nil
    }

    private func unmanagedAcceleration(_ server: ServerInfo?) -> [InferenceOptionEvidence] {
        InferenceOptionEvidence.rows(prefill: server?.prefillKernel, lookup: server?.decodeProfile, vision: server?.visionProfile)
    }

    private func unmanagedInferenceSection(_ row: ServingRow) -> some View {
        if ServingWorkspacePresentation.server(row) != nil {
            ServingCaption("Launch settings are controlled by the app or command that started this server.")
        } else {
            ServingCaption("Inference settings are managed by \(ServingWorkspacePresentation.provider(row)).")
        }
    }

    @ViewBuilder
    private func tasksSection(_ row: ServingRow, modelIndex: LibraryModelIndex) -> some View {
        if let server = ServingWorkspacePresentation.server(row), server.runtime == "tasks",
           let model = modelIndex.model(for: server.modelIdentity), let origin = try? ServedTaskOrigin(server: server) {
            TaskDestinationPanel(appHost: appHost, model: model, initialOrigin: origin)
        } else {
            ServingCaption("Start this endpoint to run a task. Generation settings belong to each task request.")
        }
    }

    /// Runtime and headroom, loading, residency, memory check and execution wait; fleet actions share one footer row.
    @ViewBuilder
    private func loadSection(
        _ row: ServingRow,
        structural: ServingInventoryCoordinator.StructuralState,
        modelIndex: LibraryModelIndex
    ) -> some View {
        let server = ServingWorkspacePresentation.server(row)
        let context = workspaceContext(row, modelIndex: modelIndex)
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.md) {
            if case .endpoint(let slot, _, _) = row, !slot.isTrainedAdapter {
                LabeledContent("Runtime") {
                    Picker("Runtime", selection: Binding(
                        get: { slot.runtime ?? "auto" },
                        set: { selected in
                            actionError = nil
                            Task {
                                _ = await endpoint.updateSlotRuntime(id: slot.id, runtime: selected == "auto" ? nil : selected)
                                actionError = endpoint.lastError
                            }
                        }
                    )) {
                        let resolvedLabel = ServingWorkspacePresentation.runtimeTitle(server?.runtime)
                        Text(resolvedLabel.map { "Automatic (\($0))" } ?? "Automatic").tag("auto")
                        Text("Splash").tag("splash")
                        Text("MLX-LM").tag("mlx_lm")
                        Text("MLX-VLM").tag("mlx-vlm")
                        Text("Strata").tag("strata")
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                    .accessibilityIdentifier("serving-slot-runtime-picker")
                }
                .help(ServingInspectorPresentation.caption(.runtime)
                      + ((slot.runtime ?? "auto") == "auto" ? " The engine picks it when the endpoint starts." : ""))
            } else {
                LabeledContent("Runtime") { Text(ServingWorkspacePresentation.runtimeTitle(context.runtime) ?? "Chosen at start") }
                    .help(ServingInspectorPresentation.caption(.runtime)
                          + (context.runtime == "auto" ? " The engine picks it when the endpoint starts." : ""))
            }
            ServingSystemHeadroom(resources: appHost.resources).lineLimit(1).fixedSize()
        }
        if case .endpoint(let slot, _, _) = row,
           slot.runtime == "splash" || server?.runtime == "splash" || slot.splashPresetName != nil {
            let activePreset = slot.splashPresetName.flatMap { name in splashPresets.first { $0.name == name } }
            let isRunningHealthy: Bool = {
                if case .running = endpoint.slotStates[slot.id] { return true }
                return false
            }()
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                LabeledContent("Splash preset") {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Picker("Splash preset", selection: Binding(
                            get: { slot.splashPresetName ?? "" },
                            set: { chosen in
                                guard chosen != (slot.splashPresetName ?? "") else { return }
                                actionError = nil
                                if chosen.isEmpty {
                                    Task {
                                        _ = await endpoint.setSlotSplashPreset(id: slot.id, preset: nil)
                                        actionError = endpoint.lastError
                                    }
                                } else if let preset = splashPresets.first(where: { $0.name == chosen }) {
                                    if isRunningHealthy && server?.runtime == "splash" {
                                        present(.splashPreset(slot))
                                    } else {
                                        Task {
                                            _ = await endpoint.setSlotSplashPreset(id: slot.id, preset: preset)
                                            actionError = endpoint.lastError
                                        }
                                    }
                                }
                            }
                        )) {
                            Text("Default settings").tag("")
                            ForEach(splashPresets) { preset in Text(preset.name).tag(preset.name) }
                            if let name = slot.splashPresetName, !splashPresets.contains(where: { $0.name == name }) {
                                Text(name).tag(name)
                            }
                        }
                        .labelsHidden().fixedSize()
                        .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                        if let activePreset {
                            Button("Edit…") { present(.splashEditor(existing: activePreset, slotID: slot.id)) }
                                .buttonStyle(.bordered).controlSize(.small)
                                .accessibilityIdentifier("serving-edit-splash-preset")
                        }
                        Button("New…") { present(.splashEditor(existing: nil, slotID: slot.id)) }
                            .buttonStyle(.bordered).controlSize(.small)
                            .accessibilityIdentifier("serving-new-splash-preset")
                        Button("Presets…") { present(.splashPreset(slot)) }
                            .buttonStyle(.borderless).controlSize(.small)
                            .disabled(endpoint.pendingStops[slot.id] != nil)
                    }
                }
                .help(ServingInspectorPresentation.caption(.splashPreset))
                if let activePreset {
                    Text(activePreset.summary)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if case .endpoint(let slot, _, _) = row, slot.splashPresetName == nil, (context.isStrata || slot.servingProfile != nil) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                LabeledContent("Strata profile") {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Text(slot.servingProfile?.name ?? "Runtime defaults").lineLimit(1)
                        if let profile = slot.servingProfile, !profile.hasPassedVerification || profile.modelPath != slot.modelPath {
                            Text("Needs verification").foregroundStyle(WorkbenchColor.failure)
                        }
                        Button(slot.servingProfile == nil ? "Choose / create…" : "Manage profiles…") { present(.profile(slot)) }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(endpoint.pendingStops[slot.id] != nil)
                            .accessibilityIdentifier("serving-manage-strata-profiles")
                    }
                }
                .help("Configure, verify, or switch Strata decoding, expert memory, and context profiles for this endpoint.")
                if let profile = slot.servingProfile {
                    Text("\(profile.options.decodingTitle) · expert memory \(profile.options.expertMemoryGB.map { "\($0.formatted()) GB" } ?? "automatic") · \(profile.options.contextTokens.formatted()) tokens")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        if case .endpoint(let slot, _, _) = row {
            LabeledContent("Loading") {
                Toggle("Load on request", isOn: Binding(get: { slot.usesJIT }, set: { value in
                    Task { await endpoint.setSlotLoadOnRequest(id: slot.id, value) }
                })).toggleStyle(.checkbox).disabled(endpoint.isChanging)
            }
            .help(ServingInspectorPresentation.caption(.loadOnRequest))
            if slot.usesJIT { residencyRows(slot) }
        }
        fleetCoResidencyBudgetBar(modelIndex: modelIndex)
        if let service = ServingWorkspacePresentation.service(row) {
            ServingServiceDetails(service: service, inventory: appHost.servingInventory)
            if service.canUnload {
                Button(ServingInventoryPresentation.unloadTitle(for: service)) { Task { await appHost.servingInventory.prepare(.unload, service: service) } }
                    .disabled(structural.isChanging || !appHost.servingInventory.mayChange(service))
            }
        }
        Divider()
        HStack(spacing: WorkbenchSpacing.sm) {
            if case .endpoint(let slot, _, _) = row, slot.usesJIT {
                Button("Review memory policy…") { present(.memory(slot)) }
                    .disabled(endpoint.isUnloading || slot.splashPresetName != nil)
                    .accessibilityIdentifier("endpoint-memory-review")
            }
            let selectedRouterSlotID: UUID? = if case .endpoint(let slot, _, _) = row { slot.id } else { nil }
            Button("Fleet router…") { present(.router(selectedSlotID: selectedRouterSlotID)) }
                .help("Export fleet-router.yaml for all running role endpoints across your serving fleet.")
            loginItemSection
        }
        .controlSize(.small)
    }

    private func openServerSetup() {
        showsServerSetup = true; workspaceSelection = nil
        actionError = nil
        requireAPIKey = (endpoint.fleet.frontDoor != nil)
        let initial = suggestedPort
        endpointPortText = String(initial)
        endpointPortError = nil
        Task {
            let free = await endpoint.allocateFreeInternalPort()
            if showsServerSetup, endpointPortText == String(initial) {
                endpointPortText = String(free)
            }
        }
    }

    private func focusShownModel() {
        guard isRouteActive, let path = shownPath, path != revealedModelPath else { return }
        revealedModelPath = path
        if let row = workspaceRows.first(where: { HFRepoID.matches(ServingWorkspacePresentation.modelID($0), path) }) {
            workspaceSelection = row.id; showsServerSetup = false
        } else { workspaceSelection = nil; showsServerSetup = true }
    }

    private func applyRequestedRuntime() {
        guard isRouteActive, let request = appHost.handoffs[.serveWithRuntime] else { return }
        revealedModelPath = request.modelPath
        openServerSetup()
        mode = .startNow
        runtime = request.runtime
        appHost.handoffs.finish(request, as: .serveWithRuntime)
    }

    private func focusRequestedServer() {
        guard isRouteActive, let request = appHost.handoffs[.openServing] else { return }
        if let id = request.rowID {
            if !workspaceRows.contains(where: { $0.id == id }) { includesAvailable = true }
            workspaceSelection = id
        } else if workspaceSelection == nil { workspaceSelection = workspaceRows.first?.id }
        showsServerSetup = false
        if request.showDoctor { present(.sources) }
        appHost.handoffs.finish(request, as: .openServing)
    }

    private func reviewConnectionPort(_ slot: EndpointSlot, portText: String) {
        guard let port = Int(portText), ServingPortBounds.range.contains(port),
              !endpoint.fleet.slots.contains(where: { $0.id != slot.id && $0.port == port }) else {
            actionError = "Choose an unused endpoint port from \(ServingPortBounds.range.lowerBound) to \(ServingPortBounds.range.upperBound)."; return
        }
        portReview = ServingPortReview(slot: slot, port: port)
    }

    private func portReviewSheet(_ review: ServingPortReview) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Change endpoint port?").font(WorkbenchTypography.cardTitle)
            Text(review.slot.enabled
                ? "Port \(review.slot.port) → \(review.port). Changing ports restarts this endpoint. Update connected apps to use the new address."
                : "Port \(review.slot.port) → \(review.port). Update connected apps to use the new address.")
            HStack {
                Button("Cancel") { portReview = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(review.slot.enabled ? "Save & restart" : "Save port") {
                    Task {
                        guard endpoint.fleet.slots.contains(review.slot),
                              endpoint.pendingStops[review.slot.id] == nil,
                              !review.slot.enabled || changes.mayStop(review.slot),
                              !endpoint.fleet.slots.contains(where: { $0.id != review.slot.id && $0.port == review.port }),
                              !runningServers.contains(where: { $0.port == review.port }) else {
                            actionError = "Endpoint or port changed, or target port is in use. Review the port again."; portReview = nil; return
                        }
                        if review.slot.enabled {
                            if !(await endpoint.changeSlotPortRestart(id: review.slot.id, to: review.port)) {
                                actionError = endpoint.lastError
                            }
                        } else {
                            if runningServers.contains(where: { $0.port == review.slot.port }) {
                                actionError = "A server is still running on this port. Stop it or review again."; portReview = nil; return
                            }
                            await endpoint.updateSlot(id: review.slot.id, modelPath: review.slot.modelPath, port: review.port, role: review.slot.role)
                        }
                        portReview = nil
                    }
                }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
            }
        }.padding(WorkbenchSpacing.lg).frame(width: WorkbenchSize.MediaReuse.reviewWidth)
    }

    private func sourceIssuesSheet(
        rows: [ServingRow],
        structural: ServingInventoryCoordinator.StructuralState
    ) -> some View {
        let inventory = appHost.servingInventory
        let endpoints = rows.compactMap { row -> ServingDoctorSheet.Finding? in
            guard let reason = ServingWorkspacePresentation.attentionReason(row, states: endpoint.slotStates) else { return nil }
            var fixTitle: String? = nil
            var fixAction: (() -> Void)? = nil
            if case .endpoint(let slot, _, _) = row {
                fixTitle = "Restart"
                fixAction = {
                    panel = nil
                    actionError = nil
                    Task {
                        _ = await endpoint.restartSlot(id: slot.id)
                        actionError = endpoint.lastError
                    }
                }
            }
            return .init(
                id: row.id,
                title: ServingWorkspacePresentation.name(row, models: models),
                detail: reason,
                openEndpoint: {
                    workspaceSelection = row.id
                    showsServerSetup = false
                    panel = nil
                },
                fixTitle: fixTitle,
                fixAction: fixAction
            )
        }
        func findings(_ details: [String: String]) -> [ServingDoctorSheet.Finding] {
            details.sorted { $0.key < $1.key }.map {
                .init(id: $0.key, title: inventory.sourceName($0.key), detail: $0.value)
            }
        }
        return ServingDoctorSheet(
            issues: endpoints + findings(structural.snapshot.sourceErrors),
            detectedServers: findings(structural.snapshot.protectedDiscoveries),
            isRefreshing: structural.isRefreshing,
            recheck: { Task { await inventory.refresh(refreshHosts: true) } },
            openSources: { panel = nil; onRouteSelection(.sources) },
            openHealth: { panel = nil; onRouteSelection(.health) },
            done: { panel = nil }
        )
    }

    private var shownPath: String? {
        RunPresentation.shownModelPath(workflow: modelWorkflow.workflow, selectedModelPath: appHost.selectedModelPath)
    }

    private func visibleActionError(structural: ServingInventoryCoordinator.StructuralState) -> String? {
        actionError ?? structural.actionError(for: .window) ?? endpoint.lastError
    }

    /// A sheet binding that stays empty while this route is hidden, so a retained page never presents.
    private func gated<Value>(_ binding: Binding<Value?>) -> Binding<Value?> {
        Binding(get: { isRouteActive ? binding.wrappedValue : nil }, set: { binding.wrappedValue = $0 })
    }

    private func closePrompt() {
        guard let presentation = promptPresentation else { return }
        appHost.endpointTest.close(presentationID: presentation.id)
        promptPresentation = nil
    }

    private func reopenPrompt() {
        guard isRouteActive, promptPresentation == nil,
              let request = appHost.handoffs.take(.reopenPromptTest) else { return }
        promptPresentation = appHost.endpointTest.reopenActivity(id: request.activityID)
    }

    private func designedState(symbol: String, text: String) -> some View {
        Label {
            Text(text)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
        } icon: {
            Image(systemName: symbol).foregroundStyle(WorkbenchColor.muted)
        }
    }

    // MARK: - Served models

    /// The memory runway is the page's hero region.
    private func serveSection(_ presentation: RunPresentation) -> some View {
        WorkbenchSurface() {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Endpoint setup")
                if let model = selectedModel { modelHeader(model) }
                if presentation.canAddEndpoint { modePicker }
                if mode == .saveEndpoint && presentation.canAddEndpoint {
                    addEndpointForm(presentation)
                } else {
                    startNowControls(presentation)
                }
                if let message = presentation.visibleMessage {
                    Text(message)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                ErrorBanner(text: presentation.visibleError)
            }
        }
        .id("run-serve-primary")
    }

    private var modePicker: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            if effectiveViewportWidth >= 560 {
                HStack(spacing: WorkbenchSpacing.sm) { modeSelector; modeCaption }
            } else {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) { modeSelector; modeCaption }
            }
        }
    }

    private var modeSelector: some View {
        Picker("Mode", selection: $mode) {
            ForEach(ServeMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .accessibilityLabel("Serve mode")
    }

    private var modeCaption: some View {
        Text(mode == .startNow ? "Starts one server for this model now."
             : "Keeps a stable port that restarts with Workbench and can load on request.")
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(WorkbenchColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func startNowControls(_ presentation: RunPresentation) -> some View {
        Group {
            switch presentation.stage {
                case .noModel:
                    designedState(symbol: "tray", text: "Select a completed, ready MLX model from Library or Activity before running it.")
                    Button("Open Library") { onRouteSelection(.library) }
                        .buttonStyle(.bordered)
                case .nonServable:
                    designedState(
                        symbol: "nosign",
                        text: selectedModel?.item.isCompanion == true
                            ? "A vision projector runs only beside its matching base model."
                            : "\(selectedModel?.item.task?.type.title ?? "This kind of") models are not served. Use them from the Library inspector."
                    )
                    Button("Open Library") {
                        if let selectedModel { appHost.handoffs.send(LibraryRevealRequest(modelPath: selectedModel.item.path), as: .revealModel) }
                        onRouteSelection(.library)
                    }
                        .buttonStyle(.bordered)
                case .notEligible where !presentation.canPrepareSelection:
                    if let error = presentation.selectionError { InlineMessage(kind: .info, text: error) }
                    if presentation.needsWorkflowReview {
                        Button("Review Prepare") { onRouteSelection(.prepare) }.buttonStyle(.bordered)
                    } else {
                        Button("Open Library") { onRouteSelection(.library) }.buttonStyle(.bordered)
                    }
                default:
                    serveControls(presentation)
                }
        }
    }

    private func modelHeader(_ model: LibraryModel) -> some View {
        let item = model.item
        let facts = [
            item.architecture, item.parameters, item.quantization,
            ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file), item.status,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            Image(systemName: item.task?.type.symbolName ?? "cube")
                .font(WorkbenchTypography.section)
                .foregroundStyle(WorkbenchColor.accent)
                .frame(width: WorkbenchSize.symbolTile, height: WorkbenchSize.symbolTile)
                .background(WorkbenchColor.accent.opacity(.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                Text(model.displayName)
                    .font(WorkbenchTypography.emphasis)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.path)
                Text(facts.joined(separator: " · "))
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func serveControls(_ presentation: RunPresentation) -> some View {
        HStack {
            Text("Preview checks this model's serving runtime before confirmation.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            Spacer()
            Button("Open Health") { onRouteSelection(.health) }.buttonStyle(.bordered)
        }
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                launchFields
                Spacer(minLength: WorkbenchSpacing.xs)
                stateWords(presentation)
                serveActions(presentation)
            }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                HStack(spacing: WorkbenchSpacing.sm) {
                    serveActions(presentation)
                    stateWords(presentation)
                }
                launchFields
            }
        }
        if modelWorkflow.discoveryCoverageLimited {
            Text("This engine checks Workbench servers only.").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
        }
        if !modelWorkflow.existingServers.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("This model is already serving").font(WorkbenchTypography.emphasis)
                Text("The existing endpoint keeps its own settings.").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                ForEach(Array(modelWorkflow.existingServers.enumerated()), id: \.offset) { _, server in
                    HStack {
                        Text("\(server.runtime ?? "Runtime unavailable") · port \(server.port.map(String.init) ?? "—") · Running")
                        Spacer()
                        Button("Open existing endpoint") { Task { await openExistingEndpoint(server) } }
                            .buttonStyle(.workbenchPrimary).disabled(openingExistingEndpoint)
                            .accessibilityIdentifier("open-existing-endpoint")
                    }
                }
            }.accessibilityIdentifier("existing-serving-endpoints")
        }
        inferenceSettings
        if let error = portInput.error {
            Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
        }
    }

    private func loadSplashPresets(force: Bool = false) async {
        guard force || !loadedSplashPresets else { return }
        do {
            splashPresets = try await appHost.api.splashPresets()
            loadedSplashPresets = true
            splashPresetError = nil
        } catch {
            splashPresetError = AppHost.render(error)
        }
    }

    private var selectedSplashPreset: SplashPreset? {
        splashPresets.first { $0.name == selectedSplashPresetName }
    }

    private var inferenceContext: ServingInferenceContext {
        let selectedRuntime = (mode == .startNow || runtime != "auto")
            ? runtime
            : ServingInferenceContext.savedEndpointOverride(model: selectedModel, presetSelected: selectedSplashPreset != nil, profile: modelWorkflow.servingProfile)
        return ServingInferenceContext.resolve(model: selectedModel, override: selectedRuntime, profile: modelWorkflow.servingProfile, chip: appHost.hardwareProfile.chip)
    }

    @ViewBuilder
    private func servingObservabilityBadges(_ row: ServingRow, server: ServerInfo?) -> some View {
        let slot: EndpointSlot? = {
            if case .endpoint(let s, _, _) = row { return s }
            return nil
        }()
        let preset = slot?.splashPresetName.flatMap { name in splashPresets.first { $0.name == name } }
        let badges: [String] = {
            var items: [String] = []
            if server?.runtime == "splash" || slot?.splashPresetName != nil {
                if let effective = server?.splashEffectiveContextTokens, let configured = server?.splashConfiguredContextTokens, effective != configured {
                    items.append("Context \(effective.formatted()) / \(configured.formatted())")
                } else if let effective = server?.splashEffectiveContextTokens {
                    items.append("Context \(effective.formatted())")
                } else if let configured = server?.splashConfiguredContextTokens ?? preset?.contextTokens {
                    items.append("Context \(configured.formatted()) configured")
                }
                if let cachedStates = preset?.tuning.cachedStates {
                    items.append("States \(cachedStates)")
                }
                if preset?.tuning.persistentCache == true {
                    if let disk = preset?.tuning.maxCacheDiskGB, disk > 0 {
                        items.append("SSD cache \(disk.formatted()) GB · persistent")
                    } else {
                        items.append("Persistent SSD cache")
                    }
                } else if let disk = preset?.tuning.maxCacheDiskGB {
                    items.append(disk == 0 ? "SSD cache off" : "SSD cache \(disk.formatted()) GB")
                }
            }
            if let mib = slot?.inferenceOptions.sharedPrefixCacheMiB {
                items.append("Prefix cache \(mib) MiB")
            }
            let wait = server?.memoryPolicy?.executionWaitSeconds ?? slot?.memoryPolicy?.executionWaitSeconds ?? preset?.executionWaitSeconds
            if let wait, wait > 0 {
                items.append("Queue wait \(wait) s")
            }
            return items
        }()
        if !badges.isEmpty {
            ReclaimFlowLayout(spacing: WorkbenchSpacing.xs, lineSpacing: WorkbenchSpacing.xs) {
                ForEach(badges, id: \.self) { badge in
                    Text(badge)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .padding(.horizontal, WorkbenchSpacing.xs)
                        .padding(.vertical, WorkbenchSpacing.xxxs)
                        .background(WorkbenchColor.well, in: Capsule())
                }
            }
        }
    }

    @ViewBuilder
    private var inferenceSettings: some View {
        ServingInferenceControls(options: $inferenceOptions, context: inferenceContext, allowRequestDefaults: mode == .saveEndpoint && newSlotLoadOnRequest,
                                 showsAcceleration: mode != .saveEndpoint, modelPath: selectedModel?.item.path)
            .modifier(ServeProfileActivityGate(profiles: appHost.servingProfiles, serveInFlight: modelWorkflow.isServeSubmissionInFlight))
        if mode == .saveEndpoint && newSlotLoadOnRequest && requireAPIKey && selectedSplashPreset == nil && modelWorkflow.servingProfile == nil && !inferenceContext.isStrata && !inferenceContext.isSplash {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Toggle("Shared prefix cache (MLX-LM)", isOn: Binding(
                        get: { inferenceOptions.sharedPrefixCacheMiB != nil },
                        set: { enabled in inferenceOptions.sharedPrefixCacheMiB = enabled ? 256 : nil }
                    ))
                    .toggleStyle(.checkbox)
                    .disabled(inferenceOptions.accelerationRequested || !inferenceOptions.systemPrompt.isEmpty)
                    if let mib = inferenceOptions.sharedPrefixCacheMiB {
                        Picker("Budget", selection: Binding(
                            get: { mib },
                            set: { inferenceOptions.sharedPrefixCacheMiB = $0 }
                        )) {
                            ForEach([64, 128, 256, 512, 1024, 2048], id: \.self) { value in
                                Text("\(value) MiB").tag(value)
                            }
                            if ![64, 128, 256, 512, 1024, 2048].contains(mib) {
                                Text("\(mib) MiB").tag(mib)
                            }
                        }
                        .frame(maxWidth: 140)
                    }
                }
                Text("Reuses identical system-prompt prefixes across multi-agent requests on keyed MLX-LM endpoints (16–2048 MiB).")
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }
        }
        if mode == .saveEndpoint && (runtime == "splash" || inferenceContext.isSplash || ServingInferenceContext.supportsSavedSplashPreset(model: selectedModel, profile: modelWorkflow.servingProfile)) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Picker("Splash preset", selection: $selectedSplashPresetName) {
                        Text("Default settings").tag("")
                        ForEach(splashPresets) { preset in Text(preset.name).tag(preset.name) }
                    }
                    if let preset = selectedSplashPreset {
                        Button("Edit…") { present(.splashEditor(existing: preset, slotID: nil)) }
                    }
                    Button("New preset…") { present(.splashEditor(existing: nil, slotID: nil)) }
                }
                if let preset = selectedSplashPreset {
                    Text(preset.summary).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let splashPresetError { InlineMessage(kind: .warning, text: splashPresetError) }
            }
        }
        if inferenceContext.isStrata {
            ServingProfileControls(profiles: appHost.servingProfiles, workflow: modelWorkflow, endpoint: endpoint,
                modelPath: shownPath, onCompare: { setup in
                    guard appHost.comparison.activeRunID == nil, !appHost.comparison.savingPromptSet else {
                        return "Wait for the current comparison or prompt-set save to finish."
                    }
                    appHost.handoffs.send(setup, as: .compareServingProfiles)
                    onRouteSelection(.compare)
                    return nil
                }, onPrepareModel: {
                    if let selectedModel { modelWorkflow.prepareServe(model: selectedModel) }
                })
        }
        ServingInferenceEvidenceView(rows: modelWorkflow.inferenceEvidence)
    }

    @ViewBuilder
    private func stateWords(_ presentation: RunPresentation) -> some View {
        if modelWorkflow.existingServers.isEmpty, let words = presentation.stateWords {
            Text(words)
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.muted)
                .livePulse(presentation.stage == .starting && isRouteActive)
        }
    }

    @ViewBuilder
    private var launchFields: some View {
        let fields = Group {
            Picker("Runtime", selection: $runtime) {
                Text("Automatic").tag("auto")
                Text("Text · MLX-LM").tag("mlx_lm")
                Text("Vision · MLX-VLM").tag("mlx-vlm")
                Text("Text · Splash").tag("splash")
                Text("Text · Strata").tag("strata")
            }
            .frame(width: WorkbenchSize.Run.runtimeWidth)
            .disabled(modelWorkflow.servingProfile != nil)
            TextField("Port", text: $portText, prompt: Text("Optional"))
                .textFieldStyle(.roundedBorder)
                .frame(width: WorkbenchSize.Run.portField)
                .accessibilityLabel("Serving port")
            RunContextControl(
                resources: appHost.resources,
                model: selectedModel,
                hardware: appHost.hardwareProfile,
                reserveGB: appHost.config.fitReserveGB
            )
        }
        if isCompact {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { fields }
        } else {
            HStack(spacing: WorkbenchSpacing.sm) { fields }
        }
    }

    private func previewServeAction() {
        guard portInput.error == nil, presentation.canPreview || !modelWorkflow.existingServers.isEmpty else { return }
        if presentation.canPrepareSelection {
            guard let model = selectedModel else { return }
            modelWorkflow.prepareServe(model: model)
        }
        guard presentation.selectedCompletedModel != nil else { return }
        let port = portInput.port
        let runtime = runtime
        let options = inferenceOptions
        Task { await modelWorkflow.previewServe(runtime: runtime, port: port, m5Prefill: options.m5Prefill, promptLookup: options.promptLookup, visionCache: options.visionCache, thinkingOff: options.thinkingOff, maximumTokens: options.maximumTokens) }
    }

    private func confirmServeAction() {
        guard portInput.error == nil else { return }
        let port = portInput.port
        let runtime = runtime
        let options = inferenceOptions
        Task {
            await modelWorkflow.confirmServe(runtime: runtime, port: port, m5Prefill: options.m5Prefill, promptLookup: options.promptLookup, visionCache: options.visionCache, thinkingOff: options.thinkingOff, maximumTokens: options.maximumTokens)
            if modelWorkflow.workflow.serveState == .running { onRouteSelection(.activity) }
        }
    }

    @ViewBuilder
    private func serveActions(_ presentation: RunPresentation) -> some View {
        let busy = modelWorkflow.isServeSubmissionInFlight || portInput.error != nil
            || inferenceOptions.validationError != nil || (modelWorkflow.servingProfile.map { !$0.hasPassedVerification } ?? false) || appHost.servingProfiles.activeID != nil
        // Exactly one action is armed at a time: preview until the intent is
        // ready to confirm, then confirm.
        if !modelWorkflow.existingServers.isEmpty {
            Button("Check again", action: previewServeAction).buttonStyle(.bordered).disabled(busy || openingExistingEndpoint)
        } else if presentation.canConfirm {
            Button("Preview serve", action: previewServeAction)
                .buttonStyle(.bordered)
                .disabled(!presentation.canPreview || busy)
            Button("Confirm and run", action: confirmServeAction)
                .buttonStyle(.workbenchPrimary)
                .disabled(busy)
        } else if presentation.canPreview {
            Button("Preview serve", action: previewServeAction)
                .buttonStyle(.workbenchPrimary)
                .disabled(busy)
            Button("Confirm and run", action: confirmServeAction)
                .buttonStyle(.bordered)
                .disabled(true)
        } else {
            Button("Preview serve", action: previewServeAction)
                .buttonStyle(.bordered)
                .disabled(true)
            Button("Confirm and run", action: confirmServeAction)
                .buttonStyle(.bordered)
                .disabled(true)
        }
    }

    // MARK: - Endpoints

    /// Smallest internal port not claimed by any slot or the Workbench API.
    private var suggestedPort: Int {
        var used = Set(endpoint.fleet.slots.map(\.port))
        if let doorPort = endpoint.fleet.frontDoor?.port { used.insert(doorPort) }
        return (49152...60999).first(where: { !used.contains($0) }) ?? EndpointConfig.defaultPort
    }

    private var servingRows: [ServingRow] {
        ServingRows.build(slots: endpoint.fleet.slots, snapshot: appHost.servingInventory.structural.snapshot)
    }

    private func openExistingEndpoint(_ expected: ServerInfo) async {
        guard !openingExistingEndpoint else { return }
        openingExistingEndpoint = true
        defer { openingExistingEndpoint = false }
        let workflowID = modelWorkflow.workflow.id
        let modelPath = modelWorkflow.workflow.completedModelPath
        await appHost.servingInventory.refresh()
        guard isRouteActive, modelWorkflow.workflow.id == workflowID,
              modelWorkflow.workflow.completedModelPath == modelPath else { return }
        guard let row = ServingRows.existingEndpoint(expected, in: servingRows) else {
            actionError = "The endpoint changed or is unavailable. Refresh and try again."; return
        }
        workspaceSelection = row.id; showsServerSetup = false; actionError = nil
    }

    private func refreshServing() async {
        await modelWorkflow.refreshServers()
        await appHost.servingInventory.refresh(refreshHosts: true)
        await refreshAgentMemoryBudget()
    }

    private func refreshAgentMemoryBudget() async {
        let budget = try? await appHost.api.agentMemoryBudget()
        guard !Task.isCancelled else { return }
        agentMemoryBudget = budget
    }

    private func fleetBudgetSummary(modelIndex: LibraryModelIndex) -> FleetFitAdvisor.BudgetSummary? {
        let enabledSlots = endpoint.fleet.slots.filter { $0.enabled && !$0.modelPath.isEmpty }
        guard !enabledSlots.isEmpty, let memory = appHost.resources.memory else { return nil }
        let estimates = enabledSlots.map { slot -> FleetFitAdvisor.Estimate in
            let model = modelIndex.model(for: slot.modelPath)
            let server = ServingInventoryPresentation.liveServer(for: slot, in: appHost.servingInventory.structural.snapshot)
            let modality = FleetFitAdvisor.modality(for: model, server: server, role: slot.role)
            let residency: FleetFitAdvisor.Residency
            if let presetName = slot.splashPresetName,
               let cap = splashPresets.first(where: { $0.name == presetName })?.memoryGB,
               cap > 0 {
                residency = .splashCapped(maxMemoryGB: cap)
            } else if slot.usesJIT {
                let state = server?.modelState?.lowercased()
                residency = (state == "unloaded" || state == "idle" || server == nil) ? .jitUnloaded : .resident
            } else {
                residency = .resident
            }
            let modelBytes: Int64? = (model?.item.bytes ?? 0) > 0 ? model?.item.bytes : nil
            let contextTokens = slot.memoryPolicy?.contextTokens ?? appHost.resources.contextTokens
            return FleetFitAdvisor.Estimate.slot(
                modelBytes: modelBytes,
                contextTokens: contextTokens,
                parameters: model?.item.parameters,
                modality: modality,
                residency: residency
            )
        }
        return FleetFitAdvisor.assess(
            estimates: estimates,
            availableBytes: memory.availableBytes,
            reserveBytes: Int64(max(0, appHost.config.fitReserveGB) * 1e9),
            agentBudget: agentMemoryBudget
        )
    }

    @ViewBuilder
    private func fleetCoResidencyBudgetBar(modelIndex: LibraryModelIndex) -> some View {
        if let summary = fleetBudgetSummary(modelIndex: modelIndex) {
            let tint: Color = {
                switch summary.verdict {
                case .fits: return WorkbenchColor.success
                case .tight: return WorkbenchColor.warning
                case .wontFit: return WorkbenchColor.failure
                case .unknown: return WorkbenchColor.muted
                }
            }()
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                HStack {
                    Text("Fleet co-residency budget")
                        .font(WorkbenchTypography.label)
                    Spacer()
                    Text("\(summary.totalSlotCount)/\(EndpointFleetConfig.maxSlots) slots")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                ProgressView(value: min(1.0, max(0.0, summary.utilizationFraction)))
                    .tint(tint)
                Text(summary.summaryText)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(summary.isPartial ? WorkbenchColor.warning : WorkbenchColor.muted)
                if !summary.modalityBreakdown.isEmpty {
                    let breakdown = FleetFitAdvisor.Modality.allCases.compactMap { modality -> String? in
                        guard let bytes = summary.modalityBreakdown[modality], bytes > 0 else { return nil }
                        return String(format: "%@ %.1f GB", modality.title, Double(bytes) / 1e9)
                    }
                    if !breakdown.isEmpty {
                        Text(breakdown.joined(separator: " · "))
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                }
                if let admission = summary.agentAdmissionBytes, let accounted = summary.agentAccountedBytes {
                    Text(String(format: "Shared agent budget: %.1f GB accounted / %.1f GB admission",
                                Double(accounted) / 1e9, Double(admission) / 1e9))
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(summary.agentWithinBudget == false ? WorkbenchColor.failure : WorkbenchColor.muted)
                }
            }
            .padding(WorkbenchSpacing.sm)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            .accessibilityIdentifier("serving-coresidency-budget-bar")
            .task(id: isRouteActive) {
                // This read starts an engine process. Only the visible budget
                // bar needs it, including when the first slot becomes enabled.
                if isRouteActive { await refreshAgentMemoryBudget() }
            }
        }
    }

    private func refreshDiscovery() async {
        if appHost.liveServicesStarted { await appHost.servingInventory.refresh(refreshHosts: false) }
    }

    @ViewBuilder
    private func useButton(_ server: ServerInfo) -> some View {
        if let model = models.first(where: { $0.readiness == .ready && UseChatClient.matches(server, modelPath: $0.item.path) }),
           !UseMode.modes(for: model).isEmpty {
            Button("Use…") {
                appHost.handoffs.send(UseModelRequest(modelPath: model.item.path, server: server), as: .useModel)
                onRouteSelection(.use)
            }.buttonStyle(.bordered).controlSize(.small)
                .disabled(modelWorkflow.serversError != nil)
                .accessibilityIdentifier("run-use-model-\(server.port ?? 0)")
        }
    }

    @ViewBuilder
    private func taskButton(_ server: ServerInfo, modelIndex: LibraryModelIndex) -> some View {
        if (try? ServedTaskOrigin(server: server)) != nil,
           modelIndex.containsReadyResolvedPath(server.path) {
            Button("Run a task…") { inspectorScroll = .tasks }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(modelWorkflow.serversError != nil)
                .accessibilityIdentifier("run-model-task-\(server.port ?? 0)")
        }
    }

    private func returnToUse(_ request: UseServerReviewRequest) async {
        let workspace = appHost.useWorkspace
        do {
            if workspace.selected?.id != request.sessionID { try await workspace.select(id: request.sessionID) }
            let candidates = modelWorkflow.servers.filter { server in
                guard UseChatClient.matches(server, modelPath: request.modelPath) else { return false }
                return workspace.selected?.mode == .tasks ? (try? ServedTaskOrigin(server: server)) != nil : UseChatClient.supports(server)
            }
            if candidates.count == 1, let current = candidates.first { try await workspace.setEndpoint(current) }
            appHost.handoffs.finish(request, as: .returnToUse)
            onRouteSelection(.use)
        } catch { workspace.showError(error); onRouteSelection(.use) }
    }

    private func revealModel(_ path: String) {
        appHost.selectedModelPath = path
        appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
        onRouteSelection(.library)
    }

    @ViewBuilder
    private func promptButtons(_ server: ServerInfo, name: String, modelIndex: LibraryModelIndex) -> some View {
        useButton(server)
        taskButton(server, modelIndex: modelIndex)
        if EndpointTestCoordinator.supports(server) {
            ServeTryPromptButton(
                endpointTest: appHost.endpointTest,
                server: server,
                name: name,
                blocked: modelWorkflow.serversError != nil || appHost.occupancy.blocksStop(server)
            ) { presentation in
                promptPresentation = presentation
            }
        }
        if WireEndpoint(server: server) != nil {
            Button("Connect app…") {
                present(.clientSetup(server))
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(modelWorkflow.serversError != nil)
            .accessibilityIdentifier("run-configure-clients-\(server.port ?? 0)")
            .accessibilityLabel("Connect an app to \(name) on port \(server.port ?? 0)")
        }
    }

    private func slotMenu(
        _ slot: EndpointSlot,
        server: ServerInfo?,
        service: ServingServiceObservation?,
        name: String,
        structural: ServingInventoryCoordinator.StructuralState
    ) -> some View {
        Menu {
            slotMenuItems(slot, server: server, service: service, structural: structural, includeCopyURL: isCompact)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: WorkbenchSize.Run.overflow)
        .help("Endpoint actions")
        .disabled(endpoint.isChanging)
        .accessibilityLabel("Actions for \(name)")
    }

    /// The endpoint's commands, shared by the overflow menu and the row's context menu.
    @ViewBuilder
    private func slotMenuItems(
        _ slot: EndpointSlot,
        server: ServerInfo?,
        service: ServingServiceObservation?,
        structural: ServingInventoryCoordinator.StructuralState,
        includeCopyURL: Bool
    ) -> some View {
        let connection = ServedModelsSelection.connection(slot: slot, state: endpoint.slotStates[slot.id], server: server)
        Group {
            if includeCopyURL {
                Button("Copy base URL") { ServedModelsSelection.copy("http://127.0.0.1:\(slot.port)/v1") }
                Divider()
            }
            Toggle("Load on request", isOn: Binding(
                get: { slot.usesJIT },
                set: { value in Task { await endpoint.setSlotLoadOnRequest(id: slot.id, value) } }))
                .help("Keep the endpoint reachable without resident weights. Changing load mode restarts this endpoint.")
                .disabled(endpoint.isUnloading)
            if slot.usesJIT {
                Button("Memory management…") { inspectorScroll = .load }
            }
            if slot.runtime == "splash" || server?.runtime == "splash" || slot.splashPresetName != nil {
                Button("Splash presets…") { present(.splashPreset(slot)) }
                    .disabled(endpoint.pendingStops[slot.id] != nil)
            }
            Button("Inference settings…") { inspectorScroll = .inference }
                .disabled(endpoint.pendingStops[slot.id] != nil)
                .help("Review and edit inference settings (restarts running endpoints).")
            if let connection { Button("Copy model ID") { ServedModelsSelection.copy(connection.modelName) } }
            else if slot.apiKeySHA256 != nil, let server {
                Button("Copy model ID") { ServedModelsSelection.copy(server.modelIdentity) }
            }
            if let hash = slot.apiKeySHA256 {
                Button("Copy API key") {
                    do { ServedModelsSelection.copyCredential(try EndpointCredentialStore.token(for: hash)) }
                    catch { actionError = AppHost.render(error) }
                }
                if hash == endpoint.fleet.frontDoor?.apiKeySHA256 {
                    Button("Reset Workbench key…") { prepareWorkbenchKeyReset() }
                        .disabled(endpoint.isChanging)
                }
            }
            Button(slot.apiKeySHA256 == nil ? "Protect with Workbench key…" : "Disable authentication…") {
                prepareAuthentication(slot, required: slot.apiKeySHA256 == nil)
            }.disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                .help("Changes to authentication on a running endpoint trigger a restart.")
            if server?.runtime == "tasks" {
                Button("Copy jobs URL") { ServedModelsSelection.copy("http://127.0.0.1:\(slot.port)/v1/tasks") }
            }
            if let service, service.canUnload {
                Button("Unload model…") { Task { await appHost.servingInventory.prepare(.unload, service: service) } }
                    .disabled(structural.isChanging || !appHost.servingInventory.mayChange(service))
            }
            Button("Restart server") {
                actionError = nil
                Task {
                    _ = await endpoint.recoverSlot(id: slot.id)
                    actionError = endpoint.lastError
                }
            }
            .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
            if let logPath = server?.logPath ?? endpoint.lastLogPath(for: slot.id) {
                Button("Reveal server log") {
                    let url = URL(fileURLWithPath: logPath)
                    if FileManager.default.fileExists(atPath: logPath) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(url.deletingLastPathComponent())
                    }
                }
            }
            if appHost.libraryIndex.model(at: slot.modelPath) != nil {
                Button("Show in Library") { revealModel(slot.modelPath) }
            }
            Divider()
            Button("Remove server…", role: .destructive) { reviewServerRemoval(slot) }
                .disabled(endpoint.isChanging)
                .help("Remove this endpoint. Model files stay in Library.")
        }
    }

    /// Residency, memory check with reserve, and execution wait for a load-on-request endpoint.
    @ViewBuilder
    private func residencyRows(_ slot: EndpointSlot) -> some View {
        let policy = slot.memoryPolicy ?? endpoint.slotMemoryPolicies[slot.id] ?? .legacy
        let residency = EndpointResidency(policy)
        Group {
            if let presetName = slot.splashPresetName {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Text("Managed by preset “\(presetName)”.")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    if let existing = splashPresets.first(where: { $0.name == presetName }) {
                        Button("Edit preset…") { present(.splashEditor(existing: existing, slotID: slot.id)) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    Button("Use endpoint defaults") {
                        actionError = nil
                        Task {
                            _ = await endpoint.setSlotSplashPreset(id: slot.id, preset: nil)
                            actionError = endpoint.lastError
                        }
                    }
                    .buttonStyle(.borderless).controlSize(.small)
                    .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                }
            }
            LabeledContent("Residency") {
                if effectiveViewportWidth >= 600 {
                    HStack(spacing: WorkbenchSpacing.xs) { residencyPickers(slot, policy: policy, residency: residency) }
                } else {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { residencyPickers(slot, policy: policy, residency: residency) }
                }
            }
            .help("Release weights after each request: " + ServingInspectorPresentation.caption(.releaseAfterRequest)
                  + " Keep loaded: " + ServingInspectorPresentation.caption(.keepLoaded)
                  + " Unload after idle: " + ServingInspectorPresentation.caption(.idleUnload))
            LabeledContent("Memory check") {
                Toggle("Check before loading", isOn: Binding(get: { policy.minimumHeadroomGB != nil }, set: { enabled in
                    var updated = policy
                    updated.minimumHeadroomGB = enabled ? 2 : nil
                    if !enabled { updated.unloadUnderPressure = nil; updated.contextTokens = nil; updated.modelMemoryBudgetGB = nil }
                    saveMemoryPolicy(slot, updated)
                }))
                .toggleStyle(.checkbox).fixedSize()
                if let reserve = policy.minimumHeadroomGB {
                    Picker("Reserve", selection: Binding(get: { reserve }, set: { value in
                        var updated = policy
                        updated.minimumHeadroomGB = value
                        saveMemoryPolicy(slot, updated)
                    })) {
                        ForEach([1.0, 2, 4, 8], id: \.self) { value in Text("\(Int(value)) GB").tag(value) }
                        if ![1.0, 2, 4, 8].contains(reserve) { Text("\(reserve, specifier: "%.1f") GB").tag(reserve) }
                    }
                    .fixedSize()
                }
            }
            .help(ServingInspectorPresentation.caption(.memoryPolicy) + " Uses estimated weights + runtime allowance + reserve; other processes and larger contexts can change actual use. Unknown headroom blocks loading.")
            LabeledContent("Execution wait") {
                Picker("Execution wait", selection: Binding(get: { policy.executionWaitSeconds ?? 0 }, set: { value in
                    var updated = policy
                    updated.executionWaitSeconds = value == 0 ? nil : value
                    saveMemoryPolicy(slot, updated)
                })) {
                    Text("Off (0 s)").tag(0)
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("2 minutes").tag(120)
                    Text("5 minutes").tag(300)
                    Text("10 minutes").tag(600)
                    Text("30 minutes").tag(1800)
                    Text("1 hour").tag(3600)
                    if let current = policy.executionWaitSeconds, ![0, 30, 60, 120, 300, 600, 1800, 3600].contains(current) {
                        Text(verbatim: "\(current) seconds").tag(current)
                    }
                }
                .labelsHidden().fixedSize()
            }
            .help("Wait up to this many seconds for host compute before rejecting a queued request (0–3600 s).")
        }
        .disabled(endpoint.isUnloading || slot.splashPresetName != nil)
    }

    /// The residency choice, and its idle duration when it unloads after idle.
    @ViewBuilder
    private func residencyPickers(_ slot: EndpointSlot, policy: EndpointMemoryPolicy, residency: EndpointResidency) -> some View {
        Picker("Residency", selection: Binding(get: { residency.kind }, set: { kind in
            saveMemoryPolicy(slot, EndpointResidency(kind, from: policy).applied(to: policy))
        })) {
            ForEach(EndpointResidency.Kind.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden().fixedSize()
        .accessibilityIdentifier("endpoint-memory-release-after-request")
        if case .unloadAfterIdle(let seconds) = residency {
            let choices = EndpointResidency.idleChoices + (EndpointResidency.idleChoices.contains(seconds) ? [] : [seconds])
            Picker("Idle time", selection: Binding(get: { seconds }, set: { value in
                saveMemoryPolicy(slot, EndpointResidency.unloadAfterIdle(seconds: value).applied(to: policy))
            })) {
                ForEach(choices, id: \.self) { Text(EndpointResidency.duration($0)).tag($0) }
            }
            .labelsHidden().fixedSize()
            .accessibilityIdentifier("endpoint-memory-idle")
        }
    }

    private func saveMemoryPolicy(_ slot: EndpointSlot, _ policy: EndpointMemoryPolicy) {
        Task { await endpoint.setSlotMemoryPolicy(id: slot.id, policy) }
    }

    @ViewBuilder
    private func addEndpointForm(_ presentation: RunPresentation) -> some View {
        if endpoint.fleet.slots.count >= EndpointFleetConfig.maxSlots {
            designedState(symbol: "square.stack.3d.up.slash", text: "Endpoint cap reached (\(EndpointFleetConfig.maxSlots)). Remove one to add another.")
        } else {
            let unverified = selectedModel.map { !appHost.isModelVerified($0.item.path) } ?? false
            endpointSetupControls
            if unverified {
                InlineMessage(kind: .warning, text: "This model has not passed verification. Confirm only if you intend to serve it unverified.")
            }
            HStack(spacing: WorkbenchSpacing.xs) {
                Spacer(minLength: WorkbenchSpacing.xs)
                ServeAddEndpointButton(
                    title: unverified ? "Add unverified endpoint…" : "Add endpoint…",
                    helpText: presentation.addEndpointBlockedReason ?? "Review and add the model shown above as a saved endpoint.",
                    comparison: appHost.comparison,
                    baseDisabled: !presentation.canAddEndpoint || endpoint.isChanging || inferenceOptions.validationError != nil || (modelWorkflow.servingProfile.map { !$0.hasPassedVerification } ?? false)
                ) {
                    prepareAddEndpoint()
                }
            }
        }
    }

    @ViewBuilder
    private var endpointSetupControls: some View {
        if layout.fitsSetupColumns {
            HStack(alignment: .top, spacing: WorkbenchSpacing.lg) {
                addEndpointLoadColumn.frame(width: RunLayout.loadColumnWidth, alignment: .topLeading)
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) { inferenceSettings }
                    .frame(minWidth: RunLayout.inferenceColumnMinimum, maxWidth: 620, alignment: .topLeading)
            }
        } else {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                addEndpointLoadColumn
                inferenceSettings
            }
        }
    }

    /// Load and server settings for a new endpoint, then the runtime's experimental features.
    private var addEndpointLoadColumn: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            addEndpointLoadCard
            ServingExperimentalCard(
                options: $inferenceOptions,
                context: inferenceContext,
                activeSplashPresetName: selectedSplashPreset?.name,
                activeStrataProfileName: modelWorkflow.servingProfile?.name,
                onEditSplashPreset: (mode == .saveEndpoint && (runtime == "splash" || inferenceContext.isSplash || ServingInferenceContext.supportsSavedSplashPreset(model: selectedModel, profile: modelWorkflow.servingProfile))) ? {
                    present(.splashEditor(existing: selectedSplashPreset, slotID: nil))
                } : nil
            )
            .modifier(ServeProfileActivityGate(profiles: appHost.servingProfiles, serveInFlight: modelWorkflow.isServeSubmissionInFlight))
        }
    }

    private var availableNewSlotRoles: [ServingRole] {
        guard let model = selectedModel else { return [] }
        return ServingRole.allCases.filter { role in
            !endpoint.fleet.slots.contains { $0.role == role } && ServingRolesPresentation.accepts(role, model)
        }
    }

    private var addEndpointLoadCard: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Label("Load & identity", systemImage: "memorychip").font(WorkbenchTypography.cardTitle)
            LabeledContent("Runtime") {
                Picker("Runtime", selection: $runtime) {
                    Text("Automatic").tag("auto")
                    Text("Splash").tag("splash")
                    Text("MLX-LM").tag("mlx_lm")
                    Text("MLX-VLM").tag("mlx-vlm")
                    Text("Strata").tag("strata")
                }
                .labelsHidden()
                .disabled(modelWorkflow.servingProfile != nil)
                .accessibilityIdentifier("serve-new-slot-runtime")
            }
            if !availableNewSlotRoles.isEmpty {
                LabeledContent("Role") {
                    Picker("Role", selection: $newSlotRole) {
                        Text("Unassigned").tag(ServingRole?.none)
                        ForEach(availableNewSlotRoles) { role in
                            Text(role.title).tag(Optional(role))
                        }
                    }
                    .labelsHidden()
                    .onChange(of: newSlotRole) { _, _ in
                        endpointPortText = String(suggestedPort)
                    }
                    .accessibilityIdentifier("serve-new-slot-role")
                }
            }
            let apiPort = endpoint.fleet.frontDoor?.port ?? ServingRole.workbenchAPIDefaultPort
            Text("Served via Workbench API (http://127.0.0.1:\(apiPort)/v1)")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
            DisclosureGroup("Internal backend port") {
                addEndpointPortAndRole
            }
            .font(WorkbenchTypography.secondary)
            if let endpointPortError {
                Text(endpointPortError).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            addEndpointLoadToggle
            if newSlotLoadOnRequest {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("Residency").font(WorkbenchTypography.label)
                    Picker("Residency", selection: Binding(get: { newSlotResidency.kind }, set: { kind in
                        newSlotResidency = EndpointResidency(kind, from: newSlotResidency.applied(to: .automatic))
                    })) {
                        ForEach(EndpointResidency.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("serve-model-residency")
                    if case .unloadAfterIdle(let seconds) = newSlotResidency {
                        Picker("Idle unload", selection: Binding(get: { seconds }, set: { value in
                            newSlotResidency = .unloadAfterIdle(seconds: value)
                        })) {
                            ForEach(EndpointResidency.idleChoices, id: \.self) { Text(EndpointResidency.duration($0)).tag($0) }
                        }
                        .labelsHidden()
                    }
                }
                .disabled(selectedSplashPreset != nil)
                .help(selectedSplashPreset != nil
                      ? "Residency is controlled by the selected Splash preset."
                      : "Release weights after each request, unload after idle time, or keep weights resident.")
            }
            Toggle("Require API key", isOn: $requireAPIKey)
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("serve-model-authentication")
                .help("Only clients with this key can use inference. The endpoint stays on loopback; the key is saved in Keychain when you confirm.")
        }
        .padding(WorkbenchSpacing.md)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
    }

    @ViewBuilder
    private var addEndpointPortAndRole: some View {
        LabeledContent("Port") {
            TextField("Port", text: $endpointPortText)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: WorkbenchSize.Run.portField)
                .onChange(of: endpointPortText) { _, _ in endpointPortError = nil }
        }
    }

    private var addEndpointLoadToggle: some View {
        Toggle("Load on request", isOn: $newSlotLoadOnRequest)
            .toggleStyle(.checkbox)
            .frame(minWidth: WorkbenchSize.Run.loadToggle, alignment: .leading)
            .help("Start a reachable endpoint now; load the selected local model on the first inference request.")
    }

    /// A port the user may give a new endpoint: 1024 to 65535, unused by any endpoint, live server, or reserved front door.
    nonisolated static func isUsablePort(_ port: Int, slots: [EndpointSlot], servers: [ServerInfo], reservedPorts: Set<Int> = []) -> Bool {
        (1024...65535).contains(port) && !reservedPorts.contains(port) && !slots.contains { $0.port == port } && !servers.contains { $0.port == port }
    }

    /// Returns `preferred` when available, otherwise the first free port starting near canonical role ports.
    nonisolated static func nextUsablePort(preferred: Int, slots: [EndpointSlot], servers: [ServerInfo], reservedPorts: Set<Int> = []) -> Int? {
        if isUsablePort(preferred, slots: slots, servers: servers, reservedPorts: reservedPorts) { return preferred }
        if preferred < 65535, let above = ((preferred + 1)...65535).first(where: { isUsablePort($0, slots: slots, servers: servers, reservedPorts: reservedPorts) }) {
            return above
        }
        if preferred > 8091, let nearRole = (8091..<preferred).first(where: { isUsablePort($0, slots: slots, servers: servers, reservedPorts: reservedPorts) }) {
            return nearRole
        }
        let lowerBound = min(preferred, 8091)
        if lowerBound > 1024 {
            return (1024..<lowerBound).first(where: { isUsablePort($0, slots: slots, servers: servers, reservedPorts: reservedPorts) })
        }
        return nil
    }

    private var changes: EndpointChanges { EndpointChanges(appHost: appHost) }

    private func prepareAddEndpoint() {
        let keepLoaded: Bool
        if case .keepLoaded = newSlotResidency { keepLoaded = true } else { keepLoaded = false }
        let chosenRuntime = runtime == "auto" ? nil : runtime
        let explicitPolicy = newSlotLoadOnRequest && (runtime == "splash" ? selectedSplashPreset == nil : true)
            ? newSlotResidency.applied(to: .automatic)
            : nil
        switch changes.reviewAdd(model: selectedModel, portText: endpointPortText, suggestedPort: suggestedPort, role: newSlotRole,
                                 runtime: chosenRuntime, loadOnRequest: newSlotLoadOnRequest, keepLoaded: keepLoaded,
                                 memoryPolicy: explicitPolicy, requireKey: requireAPIKey, inference: inferenceOptions,
                                 profile: modelWorkflow.servingProfile,
                                 splashPreset: (runtime == "splash" || inferenceContext.isSplash || ServingInferenceContext.supportsSavedSplashPreset(model: selectedModel, profile: modelWorkflow.servingProfile)) ? selectedSplashPreset : nil) {
        case .noModel, .chooseRole: return
        case .portRejected(let message): endpointPortError = message
        case .review(let review): endpointPortError = nil; action = review
        }
    }

    /// Reviews a new endpoint for a role, automatically selecting a free internal port or reusing an existing unassigned slot.
    private func chooseModel(for role: ServingRole, _ model: LibraryModel) {
        roleSplashPresetName = ""
        if let existing = endpoint.fleet.slots.first(where: { $0.role == nil && ServedModelsSelection.matches($0, model: model) }) {
            actionError = nil
            Task {
                await endpoint.updateSlot(id: existing.id, modelPath: existing.modelPath, port: existing.port, role: role)
                actionError = endpoint.lastError
            }
            return
        }
        Task {
            let port = await endpoint.allocateFreeInternalPort()
            switch changes.reviewAdd(model: model, portText: "", suggestedPort: port, role: role,
                                     loadOnRequest: true, keepLoaded: false, requireKey: endpoint.fleet.frontDoor != nil) {
            case .noModel, .chooseRole: return
            case .portRejected(let message): actionError = message
            case .review(let review): actionError = nil; action = review
            }
        }
    }

    private func changeModel(of slot: EndpointSlot, to model: LibraryModel) {
        actionError = nil
        action = changes.reviewSwap(slot: slot, to: model)
    }

    private func toggleEndpoint(_ slot: EndpointSlot) {
        if slot.enabled { Task { actionError = await changes.stop(slot) } }
        else { prepare(slot: slot, remove: false) }
    }

    private func prepare(slot: EndpointSlot, remove: Bool) {
        action = changes.review(slot: slot, remove: remove)
    }

    private func reviewServerRemoval(_ slot: EndpointSlot) {
        guard !endpoint.isChanging else { return }
        actionError = nil
        prepare(slot: slot, remove: true)
    }

    private func confirmation(_ pending: EndpointChangeReview) -> some View {
        let canChooseRolePreset = pending.slot == nil && pending.role != nil && pending.loadOnRequest
            && pending.splashPreset == nil && !splashPresets.isEmpty
            && ServingInferenceContext.supportsSavedSplashPreset(model: pending.model, profile: pending.profile)
        var reviewed = pending
        if canChooseRolePreset {
            reviewed.splashPreset = splashPresets.first { $0.name == roleSplashPresetName }
        }
        let loadingDescription: String
        if reviewed.splashPreset != nil {
            loadingDescription = "Loads on request with the preset’s memory settings."
        } else if pending.loadOnRequest {
            loadingDescription = pending.keepLoaded
                ? "Loads on request and stays loaded."
                : "Loads on request and releases weights after each request."
        } else {
            loadingDescription = "Always loaded."
        }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text(pending.remove ? "Remove server?" : pending.slot == nil ? "Add this endpoint?" : pending.swapTo != nil ? "Change this endpoint's model?" : "Start this endpoint?")
                .font(WorkbenchTypography.cardTitle)
            Text(pending.model?.displayName ?? pending.slot?.modelPath ?? "Model").textSelection(.enabled)
            if let slot = pending.slot, pending.swapTo != nil {
                Text(slot.enabled
                     ? "Workbench will restart the endpoint on port \(pending.port) with this model."
                     : "Save this model for the next time the endpoint starts on port \(pending.port).")
            } else {
                Text(verbatim: pending.remove ? "Remove the saved server on port \(pending.port). Workbench tries to stop the endpoint if it is running. Model files stay in Library."
                     : "Other apps can connect to http://127.0.0.1:\(pending.port)/v1.")
            }
            if !pending.remove && pending.slot == nil {
                Text(verbatim: "\(pending.role.map { "Role: \($0.title). " } ?? "")\(loadingDescription)")
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                if pending.requireKey {
                    Text("Only clients with a new API key can use inference. The endpoint stays on loopback; the key is saved in Keychain.")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
            }
            if !pending.remove, let name = pending.slot?.splashPresetName {
                Text("Splash preset: \(name)").font(WorkbenchTypography.secondary)
            }
            if !pending.remove, pending.slot == nil {
                Text(pending.inference.summary).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                if let profile = pending.profile { Text("Profile: \(profile.name) · \(profile.options.decodingTitle)").font(WorkbenchTypography.secondary) }
                if canChooseRolePreset {
                    Picker("Serving runtime", selection: $roleSplashPresetName) {
                        Text("Automatic").tag("")
                        ForEach(splashPresets) { preset in
                            Text("Splash · \(preset.name)").tag(preset.name)
                        }
                    }
                    .accessibilityIdentifier("serving-role-runtime")
                }
                if let preset = reviewed.splashPreset {
                    Text(preset.summary).font(WorkbenchTypography.secondary)
                }
            }
            if pending.unverified { InlineMessage(kind: .warning, text: "This model has not passed verification. Confirm only if you intend to serve it unverified.") }
            if let warning = pending.memoryWarning { InlineMessage(kind: .warning, text: warning) }
            HStack {
                Button("Cancel") { action = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                if pending.remove {
                    Button("Remove server", role: .destructive) { Task { await apply(pending) } }
                        .disabled(endpoint.isChanging)
                        .accessibilityIdentifier("serving-confirm-remove-server")
                } else {
                    Button(pending.swapTo != nil ? (pending.unverified ? "Change to unverified model" : "Change model") : pending.slot != nil ? "Start endpoint" : pending.unverified ? "Add unverified endpoint" : "Add endpoint") {
                        Task { await apply(reviewed) }
                    }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
                }
            }
        }.padding(WorkbenchSpacing.lg).frame(width: 460)
    }

    /// Rechecks the reviewed change against current state, then performs it.
    private func apply(_ pending: EndpointChangeReview, overrideMemory: Bool = false) async {
        action = nil; actionError = nil
        switch await changes.confirm(pending, overrideMemory: overrideMemory) {
        case .completed:
            break
        case .memoryHold(let summary):
            fleetHold.hold(summary) { Task { await apply(pending, overrideMemory: true) } }
        case .refused(let message):
            actionError = message
        }
    }

    private func prepareAuthentication(_ slot: EndpointSlot, required: Bool) {
        if required, endpoint.fleet.frontDoor == nil { present(.keyWizard); return }
        Task {
            do { authenticationReview = try await endpoint.previewAuthentication(slot: slot, required: required, allowRunning: true) }
            catch { actionError = AppHost.render(error) }
        }
    }

    private func prepareWorkbenchKeyReset() {
        Task {
            do { keyResetReview = try await endpoint.resetWorkbenchKeyPreview() }
            catch { actionError = AppHost.render(error) }
        }
    }

    private func keyResetConfirmation(_ review: WorkbenchKeyResetReview) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Reset the Workbench key?").font(WorkbenchTypography.cardTitle)
            Text("These restart in order, then the previous key stops working:")
            ForEach(review.endpoints, id: \.slot.id) { entry in
                Text("Endpoint 127.0.0.1:\(entry.slot.port)\(entry.slot.enabled ? " (running)" : " (stopped)")").textSelection(.enabled)
            }
            Text("Workbench API 127.0.0.1:\(review.workbenchAPIPort)").textSelection(.enabled)
            Text("Copy the new key after saving and update each client. If a restart fails, the previous key stays in Keychain.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            HStack {
                Button("Cancel") { keyResetReview = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Reset key") {
                    Task {
                        let done = await endpoint.confirmWorkbenchKeyReset(review)
                        if done { keyResetReview = nil }
                        actionError = endpoint.lastError
                    }
                }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
            }
        }.padding(WorkbenchSpacing.lg).frame(width: 460)
    }

    private func authenticationConfirmation(_ review: EndpointAuthenticationReview) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text(review.keySHA256 == nil ? "Disable API key authentication?" : "Protect with the Workbench key?")
                .font(WorkbenchTypography.cardTitle)
            Text("Endpoint: 127.0.0.1:\(review.slot.port)").textSelection(.enabled)
            Text(review.keySHA256 == nil ? "Any local client will be able to use this endpoint after you start it."
                 : "Clients holding the Workbench key can use this endpoint directly or through the Workbench API. Previous keys for this endpoint stop working.")
            Text(review.restartsRunningEndpoint
                 ? "Saving restarts this endpoint on 127.0.0.1:\(review.slot.port). Model files stay in place."
                 : "The endpoint stays stopped. Model files stay in place.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            HStack {
                Button("Cancel") { authenticationReview = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(review.restartsRunningEndpoint ? "Save & restart" : "Save authentication") {
                    Task {
                        if await endpoint.confirmAuthentication(review) { authenticationReview = nil }
                        actionError = endpoint.lastError
                    }
                }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
            }
        }.padding(WorkbenchSpacing.lg).frame(width: 460)
    }

    // MARK: - Login item

    private var loginItemSection: some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            if appHost.endpoint.fleet.installedAtLogin {
                Button("Remove login item") {
                    loginBusy = true
                    Task {
                        let result = await WorkbenchIO.perform { Result { try LaunchAgentManager().uninstall() } }
                        do {
                            try result.get()
                            appHost.endpoint.markLoginItemInstalled(false)
                            loginItemMessageIsError = false; loginItemMessage = "Login item removed."
                        } catch { loginItemMessageIsError = true; loginItemMessage = AppHost.render(error) }
                        loginBusy = false
                    }
                }
            } else {
                Button("Install login item…") { loginPlans = []; loginPlist = ""; loginFitOverride = false; showLoginItemPreview = true }
            }
        }
        .buttonStyle(.bordered)
        .disabled(loginBusy)
        .sheet(isPresented: $showLoginItemPreview) {
            loginItemPreviewSheet
        }
    }

    private var loginItemPreviewSheet: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text("Login item preview").font(WorkbenchTypography.emphasis)
            Text("One LaunchAgent per enabled endpoint starts that endpoint once at login (RunAtLoad). The preview lists every command. The app keeps reconciling while it runs; mlx-agent receipts remain the process authority.")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
            if loginBusy { ProgressView("Reviewing endpoint startup…") }
            if let refusal = loginFitRefusal {
                InlineMessage(kind: .warning, text: "Fleet memory: \(refusal). Install anyway?")
            }
            if let loginItemMessage, loginItemMessageIsError { InlineMessage(kind: .error, text: loginItemMessage) }
            ScrollView {
                Text(loginPlist)
                    .font(WorkbenchTypography.value)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Cancel") { showLoginItemPreview = false }.disabled(loginBusy)
                Spacer()
                if loginFitRefusal != nil {
                    Button("Install anyway") { installLoginItem(fitOverride: true) }
                        .disabled(loginBusy || loginPlans.isEmpty)
                }
                Button("Confirm install") { installLoginItem() }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(loginBusy || loginPlans.isEmpty || loginFitRefusal != nil)
            }
        }
        .padding(WorkbenchSpacing.md)
        .frame(width: WorkbenchSize.Run.loginSheetWidth, height: WorkbenchSize.Run.loginSheetHeight)
        .interactiveDismissDisabled(loginBusy)
        .task { await prepareLoginItem() }
    }

    private var agentRootPath: String {
        appHost.config.mlxAgentPath.isEmpty ? appHost.vendorAgentPath : appHost.config.mlxAgentPath
    }

    private var loginFitRefusal: String? {
        LoginFleetInstall.refusal(verdict: appHost.loginFleetVerdict(), overridden: loginFitOverride)
    }

    private func loginPlansAreCurrent(_ plans: [LoginItemPlan]) -> Bool {
        let slots = endpoint.fleet.slots.filter(\.enabled)
        guard plans.count == slots.count, !plans.isEmpty else { return false }
        return zip(plans, slots).allSatisfy { plan, slot in
            plan.slot == slot && plan.effectiveSlot == endpoint.effectiveSlot(slot)
                && plan.agentPath == agentRootPath && plan.fleetURL == endpoint.fleetFileURL
        }
    }

    private func prepareLoginItem() async {
        loginBusy = true; loginItemMessage = nil; loginFitOverride = false
        defer { loginBusy = false }
        do {
            let plans = try await endpoint.loginItemPlans(api: appHost.api)
            var texts: [String] = []
            for plan in plans {
                let plist = try await WorkbenchIO.perform { Result { try LaunchAgentManager().plistPreview(plan: plan) } }.get()
                let name = URL(fileURLWithPath: plan.slot.modelPath).lastPathComponent
                texts.append("Endpoint \(plan.slot.port) · \(name)\n\(plist)")
            }
            try Task.checkCancellation()
            guard loginPlansAreCurrent(plans) else {
                throw WorkflowEvidenceError.invalid("Endpoint settings changed. Open the login preview again.")
            }
            loginPlans = plans; loginPlist = texts.joined(separator: "\n\n")
        } catch { loginItemMessageIsError = true; loginItemMessage = AppHost.render(error) }
    }

    private func installLoginItem(fitOverride: Bool = false) {
        let plans = loginPlans
        guard loginPlansAreCurrent(plans) else {
            loginPlans = []; loginItemMessageIsError = true
            loginItemMessage = "Endpoint settings changed. Open the login preview again."; return
        }
        if fitOverride { loginFitOverride = true }
        if let refusal = LoginFleetInstall.refusal(verdict: appHost.loginFleetVerdict(), overridden: fitOverride || loginFitOverride) {
            loginItemMessageIsError = true
            loginItemMessage = "Fleet memory: \(refusal). Install anyway?"
            return
        }
        loginBusy = true
        let reviewedPlist = loginPlist
        Task {
            defer { loginBusy = false }
            do {
                let current = try await endpoint.loginItemPlans(api: appHost.api)
                guard current == plans, loginPlansAreCurrent(plans) else {
                    throw WorkflowEvidenceError.invalid("Endpoint settings changed. Open the login preview again.")
                }
                try await WorkbenchIO.perform { Result {
                    let manager = LaunchAgentManager()
                    let texts = try current.map { plan in
                        let name = URL(fileURLWithPath: plan.slot.modelPath).lastPathComponent
                        return "Endpoint \(plan.slot.port) · \(name)\n" + (try manager.plistPreview(plan: plan))
                    }
                    guard texts.joined(separator: "\n\n") == reviewedPlist else {
                        throw WorkflowEvidenceError.invalid("The launch context changed. Open the login preview again.")
                    }
                    try manager.install(plans: current)
                } }.get()
                endpoint.markLoginItemInstalled(true)
                loginItemMessageIsError = false; loginItemMessage = "Login item installed."
                showLoginItemPreview = false
            } catch { loginItemMessageIsError = true; loginItemMessage = AppHost.render(error) }
        }
    }
}

/// A wont-fit fleet action awaiting the user's explicit override.
struct PendingFleetAction: Identifiable {
    let id = UUID()
    let summary: String
    let confirm: () -> Void
}

/// Holds the wont-fit action the Run page asks the user to override.
@MainActor
final class FleetOverrideHold: ObservableObject {
    @Published var pending: PendingFleetAction?

    func hold(_ summary: String, confirm: @escaping () -> Void) {
        pending = PendingFleetAction(summary: summary, confirm: confirm)
    }
}

/// A reviewed endpoint change: add, start or remove. Confirmation rechecks it before acting.
struct EndpointChangeReview: Identifiable {
    let id = UUID()
    let model: LibraryModel?
    let slot: EndpointSlot?
    let port: Int
    let role: ServingRole?
    var runtime: String? = nil
    let loadOnRequest: Bool
    let keepLoaded: Bool
    var memoryPolicy: EndpointMemoryPolicy? = nil
    let requireKey: Bool
    let memoryWarning: String?
    let unverified: Bool
    let remove: Bool
    var inference = LocalInferenceOptions()
    var profile: ServingProfile? = nil
    var splashPreset: SplashPreset? = nil
    /// Set for a model change on `slot`: confirmation swaps the slot to this model on its port.
    var swapTo: LibraryModel? = nil
}

/// Reviews endpoint changes and rechecks them against current state when confirmed.
@MainActor
struct EndpointChanges {
    let appHost: AppHost

    enum AddOutcome {
        case review(EndpointChangeReview)
        case portRejected(String)
        case noModel
        /// The model has no endpoint yet; the caller picks one of the chat roles.
        case chooseRole(LibraryModel)
    }

    enum Confirmation: Equatable {
        case completed
        case memoryHold(String)
        case refused(String)
    }

    private var models: [LibraryModel] { appHost.librarySnapshot?.models ?? [] }

    /// Live servers whose ports a new endpoint must not take. Stopped or stale receipts do not hold ports.
    var occupiedServers: [ServerInfo] {
        appHost.servingInventory.snapshot.liveServers
    }

    private var reservedPorts: Set<Int> {
        appHost.endpoint.fleet.frontDoor.map { Set([$0.port]) } ?? []
    }

    func reviewAdd(model: LibraryModel?, portText: String, suggestedPort: Int, role: ServingRole?, runtime: String? = nil, loadOnRequest: Bool,
                   keepLoaded: Bool, memoryPolicy: EndpointMemoryPolicy? = nil, requireKey: Bool, inference: LocalInferenceOptions = .init(), profile: ServingProfile? = nil, splashPreset: SplashPreset? = nil) -> AddOutcome {
        guard let model else { return .noModel }
        if let error = inference.validationError { return .portRejected(error) }
        if splashPreset != nil && (!loadOnRequest || profile != nil) { return .portRejected("Splash presets require a load-on-request endpoint.") }
        let launchRuntime = profile?.effectiveRuntime ?? (splashPreset != nil ? "splash" : (runtime ?? "mlx_lm"))
        if inference.sharedPrefixCacheRequested && !ServeLaunch.sharedPrefixCacheIsLegal(runtime: launchRuntime, jit: loadOnRequest, hasAPIKey: requireKey, hasSplashPreset: splashPreset != nil, hasServingProfile: profile != nil, options: inference) {
            return .portRejected("Shared prefix cache requires a keyed MLX-LM load-on-request endpoint with a 16–2048 MiB budget and no incompatible options.")
        }
        if let profile, !profile.hasPassedVerification || profile.modelPath != model.item.path {
            return .portRejected("Verify the selected serving profile for this model before adding the endpoint.")
        }
        let text = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = text.isEmpty ? suggestedPort : (Int(text) ?? 0)
        guard ServeView.isUsablePort(port, slots: appHost.endpoint.fleet.slots, servers: occupiedServers, reservedPorts: reservedPorts) else {
            return .portRejected("Choose a port from 1024 to 65535 that no endpoint or server uses.")
        }
        return .review(EndpointChangeReview(model: model, slot: nil, port: port, role: role, runtime: runtime, loadOnRequest: loadOnRequest,
            keepLoaded: keepLoaded, memoryPolicy: memoryPolicy, requireKey: requireKey, memoryWarning: memoryWarning(for: model.item.path),
            unverified: !appHost.isModelVerified(model.item.path), remove: false, inference: inference, profile: profile, splashPreset: splashPreset))
    }

    func review(slot: EndpointSlot, remove: Bool) -> EndpointChangeReview {
        EndpointChangeReview(model: appHost.libraryIndex.model(at: slot.modelPath),
            slot: slot, port: slot.port, role: slot.role, loadOnRequest: slot.usesJIT, keepLoaded: false, requireKey: false,
            memoryWarning: remove ? nil : memoryWarning(for: slot.modelPath),
            unverified: !remove && !appHost.isModelVerified(slot.modelPath), remove: remove)
    }

    /// Reviews moving an endpoint to another model on the same port.
    func reviewSwap(slot: EndpointSlot, to model: LibraryModel) -> EndpointChangeReview {
        EndpointChangeReview(model: model, slot: slot, port: slot.port, role: slot.role, loadOnRequest: slot.usesJIT,
            keepLoaded: false, requireKey: false, memoryWarning: slot.enabled ? memoryWarning(for: model.item.path) : nil,
            unverified: !appHost.isModelVerified(model.item.path), remove: false, swapTo: model)
    }

    private func memoryWarning(for path: String) -> String? {
        guard let verdict = appHost.runFleetVerdict(adding: path) else { return nil }
        if case .fits = verdict { return nil }
        return verdict.summary
    }

    func mayStop(_ slot: EndpointSlot) -> Bool {
        appHost.servedModelChange(identity: slot.modelPath, workbenchManaged: true).allowed
    }

    /// Why this endpoint cannot stop or be removed now; nil when it can.
    func stopRefusal(_ slot: EndpointSlot) -> String? {
        guard mayStop(slot) else {
            return "Finish the operation using this model before stopping or removing its endpoint."
        }
        return nil
    }

    /// Stops the endpoint unless work holds its model; returns the refusal reason.
    func stop(_ slot: EndpointSlot) async -> String? {
        if let refusal = stopRefusal(slot) { return refusal }
        await appHost.endpoint.setSlotEnabled(id: slot.id, false)
        return nil
    }

    /// Rechecks the review before changing the fleet, including after a memory override.
    func confirm(_ review: EndpointChangeReview, overrideMemory: Bool = false) async -> Confirmation {
        let endpoint = appHost.endpoint
        if let slot = review.slot {
            guard endpoint.fleet.slots.contains(slot) else { return .refused("Endpoint changed; review it again.") }
            if review.remove {
                if let refusal = stopRefusal(slot) { return .refused(refusal) }
                await endpoint.removeSlot(id: slot.id)
                return endpoint.lastError.map(Confirmation.refused) ?? .completed
            }
            if let target = review.swapTo {
                if slot.enabled, let refusal = stopRefusal(slot) { return .refused(refusal) }
                guard endpoint.pendingStops[slot.id] == nil else {
                    return .refused("Retry the pending server stop before changing its model.")
                }
                guard ServedModelsSelection.canConfirm(model: target, models: models),
                      ServingRolesPresentation.replacements(for: slot, models: models, slots: endpoint.fleet.slots, query: "")
                          .contains(where: { $0.item.path == target.item.path }) else {
                    return .refused("The model changed; review it again.")
                }
                guard !slot.enabled || review.memoryWarning == memoryWarning(for: target.item.path) else { return .refused("Memory conditions changed; review the endpoint again.") }
                guard review.unverified == !appHost.isModelVerified(target.item.path) else { return .refused("Verification changed; review the endpoint again.") }
                if slot.enabled, !overrideMemory, let hold = memoryHold(for: target.item.path) { return .memoryHold(hold) }
                await endpoint.swapSlot(id: slot.id, to: target.item.path, allowUnverified: review.unverified)
                guard endpoint.fleet.slots.first(where: { $0.id == slot.id })?.modelPath == target.item.path else {
                    return .refused(endpoint.lastError ?? "The endpoint model could not be saved.")
                }
                if !slot.enabled { return .completed }
                if endpoint.pendingStops[slot.id] != nil {
                    return .refused(endpoint.lastError ?? "Retry stopping the previous server.")
                }
                return startResult(slotID: slot.id)
            }
            guard review.memoryWarning == memoryWarning(for: slot.modelPath) else { return .refused("Memory conditions changed; review the endpoint again.") }
            guard review.unverified == !appHost.isModelVerified(slot.modelPath) else { return .refused("Verification changed; review the endpoint again.") }
            if !overrideMemory, let hold = memoryHold(for: slot.modelPath) { return .memoryHold(hold) }
            if slot.role != review.role {
                await endpoint.updateSlot(id: slot.id, modelPath: slot.modelPath, port: slot.port, role: review.role)
                if let error = endpoint.lastError { return .refused(error) }
            }
            if !(endpoint.fleet.slots.first(where: { $0.id == slot.id })?.enabled ?? false) {
                guard await endpoint.setSlotEnabled(id: slot.id, true) else {
                    return .refused(endpoint.lastError ?? "The endpoint could not be enabled.")
                }
            }
            return startResult(slotID: slot.id)
        }
        guard let model = review.model, ServedModelsSelection.canConfirm(model: model, models: models),
              ServedModelsSelection.candidates(models: models, slots: endpoint.fleet.slots, query: "").contains(where: { $0.item.path == model.item.path }),
              ServeView.isUsablePort(review.port, slots: endpoint.fleet.slots, servers: occupiedServers, reservedPorts: reservedPorts),
              review.memoryWarning == memoryWarning(for: model.item.path),
              review.unverified == !appHost.isModelVerified(model.item.path) else {
            return .refused("Model, port or memory conditions changed; review the endpoint again.")
        }
        if !overrideMemory, let hold = memoryHold(for: model.item.path) { return .memoryHold(hold) }
        let policy = review.loadOnRequest
            ? (review.memoryPolicy ?? EndpointMemoryPolicy(idleTimeoutSeconds: 0, keepLoaded: review.keepLoaded,
                                                           minimumHeadroomGB: 2, releaseAfterRequest: !review.keepLoaded))
            : nil
        let slotID = await endpoint.addSlot(modelPath: model.item.path, port: review.port, role: review.role, runtime: review.runtime,
            allowUnverified: review.unverified, loadOnRequest: review.loadOnRequest, memoryPolicy: policy,
            requireAPIKey: review.requireKey, inference: review.inference, profile: review.profile, splashPreset: review.splashPreset)
        guard let slotID else { return .refused(endpoint.lastError ?? "The endpoint could not be saved.") }
        return startResult(slotID: slotID)
    }

    private func memoryHold(for path: String) -> String? {
        guard let verdict = appHost.runFleetVerdict(adding: path), case .wontFit = verdict else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent + ": " + verdict.summary
    }

    private func startResult(slotID: UUID) -> Confirmation {
        let endpoint = appHost.endpoint
        switch endpoint.slotStates[slotID] {
        case .degraded(let reason), .statusUnavailable(let reason):
            return .refused(reason)
        case .modelMismatch(let served, let port):
            return .refused(EndpointState.modelMismatch(servedModel: served, port: port).summary)
        case .running, .waitingForServer:
            return .completed
        default:
            return .refused(endpoint.lastError ?? "The endpoint did not start.")
        }
    }
}

private struct SplashPresetEditor: View {
    let api: WorkbenchAPI
    var existing: SplashPreset? = nil
    let saved: (SplashPreset) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var start = SplashTuning.StartingPoint.balanced
    @State private var tuning: SplashTuning
    @State private var memoryGB: Double?
    @State private var contextTokens: Int?
    @State private var headroomGB: Double
    @State private var residency: EndpointResidency
    @State private var executionWaitSeconds: Double?
    @State private var unloadUnderPressure: Bool
    @State private var busy = false
    @State private var error: String?

    init(api: WorkbenchAPI, existing: SplashPreset? = nil, saved: @escaping (SplashPreset) async -> Void) {
        self.api = api
        self.existing = existing
        self.saved = saved
        _name = State(initialValue: existing?.name ?? "")
        _tuning = State(initialValue: existing?.tuning ?? SplashTuning())
        _memoryGB = State(initialValue: existing?.memoryGB)
        _contextTokens = State(initialValue: existing?.contextTokens)
        _headroomGB = State(initialValue: existing?.headroomGB ?? 2)
        if let existing {
            if existing.releaseAfterRequest == true {
                _residency = State(initialValue: .releaseAfterRequest)
            } else if existing.keepLoaded {
                _residency = State(initialValue: .keepLoaded)
            } else {
                _residency = State(initialValue: .unloadAfterIdle(seconds: existing.idleSeconds))
            }
        } else {
            _residency = State(initialValue: .unloadAfterIdle(seconds: 300))
        }
        _executionWaitSeconds = State(initialValue: existing?.executionWaitSeconds.map(Double.init))
        _unloadUnderPressure = State(initialValue: existing?.unloadUnderPressure ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text(existing == nil ? "New Splash preset" : "Edit Splash preset").font(WorkbenchTypography.cardTitle)
            Form {
                Section {
                    if existing == nil {
                        TextField("Name", text: $name)
                        Picker("Start from", selection: $start) {
                            ForEach(SplashTuning.StartingPoint.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .onChange(of: start) { _, point in
                            tuning = point.tuning
                        }
                        Text(start.detail).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    } else {
                        LabeledContent("Name", value: name)
                    }
                }
                Section {
                    SplashPresetTuningControls(tuning: $tuning, memoryGB: $memoryGB, contextTokens: $contextTokens)
                }
                Section("Residency") {
                    Picker("Residency", selection: Binding(get: { residency.kind }, set: { kind in
                        let currentPolicy = EndpointMemoryPolicy(idleTimeoutSeconds: 300, keepLoaded: false, minimumHeadroomGB: headroomGB)
                        residency = EndpointResidency(kind, from: residency.applied(to: currentPolicy))
                        if case .keepLoaded = residency { unloadUnderPressure = false }
                    })) {
                        ForEach(EndpointResidency.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    if case .unloadAfterIdle(let seconds) = residency {
                        Picker("Idle timeout", selection: Binding(get: { seconds }, set: { value in
                            residency = .unloadAfterIdle(seconds: value)
                        })) {
                            let choices = EndpointResidency.idleChoices + (EndpointResidency.idleChoices.contains(seconds) ? [] : [seconds])
                            ForEach(choices, id: \.self) { Text(EndpointResidency.duration($0)).tag($0) }
                        }
                    }
                    LabeledContent("Headroom reserve") {
                        Picker("Headroom reserve", selection: $headroomGB) {
                            ForEach([0.0, 1.0, 2.0, 4.0, 8.0, 16.0] + ([0.0, 1.0, 2.0, 4.0, 8.0, 16.0].contains(headroomGB) ? [] : [headroomGB]), id: \.self) { value in
                                Text("\(value.formatted()) GB").tag(value)
                            }
                        }.labelsHidden().fixedSize()
                    }
                    ServingOptionalValueRow(title: "Execution wait",
                                            help: "Wait up to this many seconds for host compute before rejecting a queued request (0–3,600 s).",
                                            value: $executionWaitSeconds,
                                            range: 0...3600, step: 30, start: 60, unit: "seconds", unsetText: "Off",
                                            identifier: "splash-preset-execution-wait")
                    Toggle("Unload under memory pressure", isOn: $unloadUnderPressure)
                        .disabled(residency.kind == .keepLoaded)
                }
            }.formStyle(.grouped)
            if let error { InlineMessage(kind: .warning, text: error) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Spacer()
                Button(existing == nil ? "Save preset" : "Update preset") { Task { await save() } }
                    .buttonStyle(.workbenchPrimary).disabled(busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 540, idealHeight: 680)
        .interactiveDismissDisabled(busy)
    }

    private func save() async {
        if let problem = tuning.problem { error = problem; return }
        if let memoryGB, !ServingRuntimeBounds.splashMemoryGB.contains(memoryGB) {
            error = "Memory ceiling must be \(ServingRuntimeText.range(ServingRuntimeBounds.splashMemoryGB, unit: "GB"))."; return
        }
        if let contextTokens, !ServingRuntimeBounds.splashContextTokens.contains(contextTokens) {
            error = "Context limit must be \(ServingRuntimeText.range(ServingRuntimeBounds.splashContextTokens, unit: "tokens"))."; return
        }
        if let wait = executionWaitSeconds, !(0...3600).contains(Int(wait.rounded())) {
            error = "Execution wait must be between 0 and 3,600 seconds."; return
        }
        let policy = residency.applied(to: EndpointMemoryPolicy(idleTimeoutSeconds: 300, keepLoaded: false, minimumHeadroomGB: headroomGB))
        var values: [String: Any] = [
            "min_headroom_gb": headroomGB,
            "idle_timeout": policy.idleTimeoutSeconds,
            "keep_loaded": policy.keepLoaded,
            "unload_under_pressure": policy.keepLoaded ? false : unloadUnderPressure,
        ]
        if policy.releaseAfterRequest == true { values["release_after_request"] = true }
        if let wait = executionWaitSeconds { values["execution_wait_seconds"] = Int(wait.rounded()) }
        if let memoryGB { values["splash_max_memory_gb"] = memoryGB }
        if let contextTokens { values["splash_max_context_tokens"] = contextTokens }
        values.merge(tuning.settings) { _, tuned in tuned }
        guard let preset = SplashPreset(name: name.trimmingCharacters(in: .whitespacesAndNewlines), settings: values) else {
            error = "Set a Splash limit, cache, or decoding option before saving a preset."; return
        }
        busy = true
        defer { busy = false }
        do { try await api.saveSplashPreset(preset, replace: existing != nil); await saved(preset); dismiss() }
        catch { self.error = AppHost.render(error) }
    }
}

private struct EndpointProfileSheet: View {
    let slot: EndpointSlot
    @ObservedObject var endpoint: EndpointSupervisor
    @ObservedObject var profiles: ServingProfileCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var selected: UUID?
    @State private var review: EndpointServingProfileReview?
    @State private var error: String?
    @State private var busy = false
    @State private var creatingProfile = false
    @State private var copyTarget: ServingProfile?

    private var modelProfiles: [ServingProfile] {
        profiles.profiles.filter { $0.modelPath == slot.modelPath }
    }
    private var verifiedChoices: [ServingProfile] {
        modelProfiles.filter(\.hasPassedVerification)
    }
    private var currentSlot: EndpointSlot {
        endpoint.fleet.slots.first { $0.id == slot.id } ?? slot
    }
    private var highlightedProfile: ServingProfile? {
        selected.flatMap { id in modelProfiles.first { $0.id == id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Strata serving profiles").font(WorkbenchTypography.cardTitle)
                Spacer()
                Button("New profile…") { creatingProfile = true }
                    .disabled(busy || profiles.activeID != nil)
            }
            Text("Endpoint on port \(String(currentSlot.port))\(currentSlot.enabled ? " · Running" : " · Stopped")")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            Picker("Profile", selection: $selected) {
                Text("Runtime defaults").tag(Optional<UUID>.none)
                ForEach(modelProfiles) { profile in
                    Text(profile.hasPassedVerification ? profile.name : "\(profile.name) (Unverified)")
                        .tag(Optional(profile.id))
                }
            }.onChange(of: selected) { _, _ in review = nil; error = nil }
            if let profile = highlightedProfile {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("\(profile.options.decodingTitle) · expert memory \(profile.options.expertMemoryGB.map { "\($0.formatted()) GB" } ?? "automatic") · \(profile.options.contextTokens.formatted()) tokens")
                        .font(WorkbenchTypography.secondary)
                    Text(profile.hasPassedVerification ? "Verified for this model and runtime." : "Verification is required before applying this profile.")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(profile.hasPassedVerification ? WorkbenchColor.success : WorkbenchColor.warning)
                    HStack(spacing: WorkbenchSpacing.sm) {
                        Button(profiles.activeID == profile.id ? "Verifying…" : (profile.hasPassedVerification ? "Re-verify" : "Verify profile now")) {
                            Task { await profiles.verify(id: profile.id); error = profiles.lastError }
                        }
                        .disabled(busy || profiles.activeID != nil)
                        Button("Customize copy…") { copyTarget = profile }
                            .disabled(busy || profiles.activeID != nil)
                    }
                    .controlSize(.small)
                }
                .padding(WorkbenchSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            } else {
                Text("Uses the engine's automatic Strata decoding, expert memory, and context defaults.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            if currentSlot.enabled {
                InlineMessage(kind: .info, text: "Stop this endpoint to apply a profile change, then start it again.")
            }
            if review != nil {
                Text("Confirm the launch settings for this stopped endpoint. It will stay stopped until you start it.")
                    .font(WorkbenchTypography.secondary)
            }
            if let error { InlineMessage(kind: .error, text: error) }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if currentSlot.enabled {
                    Button("Stop endpoint") {
                        Task {
                            busy = true
                            await endpoint.setSlotEnabled(id: currentSlot.id, false)
                            error = endpoint.lastError
                            busy = false
                        }
                    }.disabled(busy || endpoint.isChanging)
                } else if let review {
                    Button("Save profile") {
                        Task {
                            busy = true
                            if let profile = review.profile, !verifiedChoices.contains(profile) {
                                error = "The verified profile changed. Review it again."
                                self.review = nil
                            } else if await endpoint.confirmSlotProfile(review) { dismiss() }
                            else { error = endpoint.lastError; self.review = nil }
                            busy = false
                        }
                    }.buttonStyle(.workbenchPrimary).disabled(busy)
                } else {
                    Button("Review change") {
                        Task {
                            busy = true
                            do {
                                let profile = selected.flatMap { id in verifiedChoices.first { $0.id == id } }
                                guard selected == nil || profile != nil else {
                                    throw WorkflowEvidenceError.invalid("Verify the selected profile before applying it.")
                                }
                                review = try await endpoint.previewSlotProfile(slot: currentSlot, profile: profile)
                                error = nil
                            } catch { self.error = AppHost.render(error) }
                            busy = false
                        }
                    }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(busy || (highlightedProfile?.hasPassedVerification == false))
                }
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 500, idealWidth: 540)
        .onAppear {
            let current = endpoint.effectiveSlot(slot).servingProfile?.id
            selected = modelProfiles.contains(where: { $0.id == current }) ? current : nil
        }
        .sheet(isPresented: $creatingProfile) {
            CreateServingProfileSheet(profiles: profiles, modelPath: slot.modelPath) { created in
                selected = created.id
                review = nil
            }
        }
        .sheet(item: $copyTarget) { profile in
            ServingProfileCopySheet(profiles: profiles, profile: profile) { copy in
                selected = copy.id
                review = nil
            }
        }
        .interactiveDismissDisabled(busy || profiles.activeID != nil)
    }
}

private struct SplashPresetApplySheet: View {
    let slot: EndpointSlot
    @ObservedObject var endpoint: EndpointSupervisor
    let api: WorkbenchAPI
    var onEditPreset: ((SplashPreset?) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var presets: [SplashPreset] = []
    @State private var selected = ""
    @State private var review: SplashPresetReview?
    @State private var error: String?
    @State private var busy = false

    private var selectedPreset: SplashPreset? {
        presets.first { $0.name == selected }
    }
    private var isLiveSplash: Bool {
        if case .running = endpoint.slotStates[slot.id] { return slot.enabled }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                Text("Splash preset").font(WorkbenchTypography.cardTitle)
                Spacer()
                if let onEditPreset {
                    if let selectedPreset {
                        Button("Edit…") { dismiss(); onEditPreset(selectedPreset) }
                    }
                    Button("New preset…") { dismiss(); onEditPreset(nil) }
                }
            }
            Text("Endpoint on port \(String(slot.port))").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            Picker("Preset", selection: $selected) {
                Text("Default settings (no preset)").tag("")
                ForEach(presets) { preset in Text(preset.name).tag(preset.name) }
            }.onChange(of: selected) { _, _ in review = nil; error = nil }
            if let preset = selectedPreset {
                Text(preset.summary).font(WorkbenchTypography.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Clears any active Splash preset and uses the endpoint's own residency and memory settings.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            if review != nil {
                Text("The endpoint will restart with these settings. Requests must be idle when you confirm.")
                    .font(WorkbenchTypography.secondary)
            }
            if let error { InlineMessage(kind: .warning, text: error) }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let review {
                    Button("Apply preset") {
                        Task { busy = true; if await endpoint.confirmSplashPreset(review) { dismiss() } else { error = endpoint.lastError }; busy = false }
                    }.buttonStyle(.workbenchPrimary).disabled(busy)
                } else if selected.isEmpty || !isLiveSplash {
                    Button(selected.isEmpty ? "Clear preset" : (slot.enabled ? "Apply & restart" : "Save preset")) {
                        Task {
                            busy = true
                            if await endpoint.setSlotSplashPreset(id: slot.id, preset: selectedPreset) { dismiss() }
                            else { error = endpoint.lastError }
                            busy = false
                        }
                    }.buttonStyle(.workbenchPrimary).disabled(busy || (selected.isEmpty && slot.splashPresetName == nil))
                } else {
                    Button("Review change") { Task { await prepare() } }.buttonStyle(.workbenchPrimary).disabled(busy || selected.isEmpty)
                }
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(minWidth: 480, idealWidth: 520)
        .task {
            do { presets = try await api.splashPresets(); selected = slot.splashPresetName ?? "" }
            catch { self.error = AppHost.render(error) }
        }
    }

    private func prepare() async {
        guard let preset = selectedPreset else { return }
        busy = true; defer { busy = false }
        do { review = try await endpoint.previewSplashPreset(slot: slot, preset: preset); error = nil }
        catch { self.error = AppHost.render(error) }
    }
}

private struct ServeReturnToUseButton: View {
    @ObservedObject var useWorkspace: UseWorkspaceCoordinator
    let action: () async -> Void

    var body: some View {
        Button("Return to Use") { Task { await action() } }
            .disabled(!useWorkspace.canChange)
    }
}

private struct ServeViewLifecycleTaskModifier: ViewModifier {
    let isRouteActive: Bool
    let onTask: () async -> Void
    let onRouteTask: () async -> Void
    let onRouteActiveChanged: (Bool) -> Void
    let onAppear: () -> Void
    let onDisappear: () -> Void

    func body(content: Content) -> some View {
        content
            .task { await onTask() }
            .task(id: isRouteActive) {
                guard isRouteActive else { return }
                await onRouteTask()
            }
            .onChange(of: isRouteActive) { _, active in onRouteActiveChanged(active) }
            .onAppear(perform: onAppear)
            .onDisappear(perform: onDisappear)
    }
}

private struct ServeViewServerSyncModifier: ViewModifier {
    let selectedModelPath: String?
    let servers: [ServerInfo]
    let serversError: String?
    let onSelectedModelChanged: () -> Void
    let onServersChanged: ([ServerInfo]) -> Void
    let onServersErrorChanged: (String?) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: selectedModelPath) { _, _ in onSelectedModelChanged() }
            .onChange(of: servers) { _, value in onServersChanged(value) }
            .onChange(of: serversError) { _, value in onServersErrorChanged(value) }
    }
}

private struct ServeViewFormSyncModifier<Runtime: Equatable, Mode: Equatable>: ViewModifier {
    let selectedSplashPresetName: String
    let newSlotLoadOnRequest: Bool
    let requireAPIKey: Bool
    let inferenceOptions: LocalInferenceOptions
    let runtime: Runtime
    let mode: Mode
    let servingProfile: ServingProfile?
    let portText: String

    let onSplashPresetChanged: (String) -> Void
    let onLoadOnRequestChanged: (Bool) -> Void
    let onRequireAPIKeyChanged: (Bool) -> Void
    let onInferenceOptionsChanged: () -> Void
    let onRuntimeChanged: () -> Void
    let onModeChanged: (Mode) -> Void
    let onServingProfileChanged: () -> Void
    let onPortChanged: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: selectedSplashPresetName) { _, name in onSplashPresetChanged(name) }
            .onChange(of: newSlotLoadOnRequest) { _, enabled in onLoadOnRequestChanged(enabled) }
            .onChange(of: requireAPIKey) { _, required in onRequireAPIKeyChanged(required) }
            .onChange(of: inferenceOptions) { _, _ in onInferenceOptionsChanged() }
            .onChange(of: runtime) { _, _ in onRuntimeChanged() }
            .onChange(of: mode) { _, value in onModeChanged(value) }
            .onChange(of: servingProfile) { _, _ in onServingProfileChanged() }
            .onChange(of: portText) { _, _ in onPortChanged() }
    }
}

private struct ServingPortControl: View {
    let slot: EndpointSlot
    let isDisabled: Bool
    let onReview: (String) -> Void
    @State private var portText: String

    init(slot: EndpointSlot, isDisabled: Bool, onReview: @escaping (String) -> Void) {
        self.slot = slot
        self.isDisabled = isDisabled
        self.onReview = onReview
        _portText = State(initialValue: String(slot.port))
    }

    var body: some View {
        HStack(spacing: WorkbenchSpacing.xxs) {
            TextField("Port", text: $portText).labelsHidden().textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 64)
                .accessibilityLabel("Port").accessibilityIdentifier("serving-endpoint-port")
            Button("Change…") { onReview(portText) }
                .disabled(isDisabled || Int(portText) == slot.port)
        }
        .help(slot.splashPresetName != nil ? "Review the Splash preset before changing this port." : ServingInspectorPresentation.caption(.port))
        .onChange(of: slot.port) { _, port in
            portText = String(port)
        }
    }
}

private struct ServeEndpointToggleButton: View {
    let slot: EndpointSlot
    @ObservedObject var endpoint: EndpointSupervisor
    @ObservedObject var comparison: ComparisonCoordinator
    let mayStop: Bool
    let onStop: () -> Void
    let onStart: () -> Void

    var body: some View {
        Button(slot.enabled ? "Stop server" : "Start server…") {
            if slot.enabled { onStop() }
            else { onStart() }
        }
        .buttonStyle(.workbenchPrimary)
        .disabled(slot.enabled ? !mayStop : (endpoint.isChanging || !comparison.hasLoadedHistory))
        .accessibilityIdentifier("serving-toggle-server")
    }
}

private struct ServeAddEndpointButton: View {
    let title: String
    let helpText: String
    @ObservedObject var comparison: ComparisonCoordinator
    let baseDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.workbenchPrimary)
            .disabled(baseDisabled || !comparison.hasLoadedHistory)
            .help(helpText)
    }
}

private struct ServeProfileActivityGate: ViewModifier {
    @ObservedObject var profiles: ServingProfileCoordinator
    let serveInFlight: Bool

    func body(content: Content) -> some View {
        content.disabled(serveInFlight || profiles.activeID != nil)
    }
}

private struct ServeTryPromptButton: View {
    @ObservedObject var endpointTest: EndpointTestCoordinator
    let server: ServerInfo
    let name: String
    let blocked: Bool
    let onOpen: (EndpointTestPresentation?) -> Void

    var body: some View {
        Button("Try a prompt…") { onOpen(endpointTest.open(server)) }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(!EndpointTestCoordinator.supports(server) || blocked || endpointTest.isSending || endpointTest.presentationID != nil)
            .accessibilityIdentifier("run-try-prompt-\(server.port ?? 0)")
            .accessibilityLabel("Try a prompt with \(name) on port \(String(server.port ?? 0))")
            .help("Send one prompt to this endpoint. Load-on-request endpoints may load the model.")
    }
}

private struct ServeTailnetAddressField: View {
    @ObservedObject var tailnet: TailnetSharingCoordinator
    let port: Int?

    var body: some View {
        if let address = tailnet.sharedAddress(port: port) {
            ServingConnectionField(title: "Tailscale URL", value: address, identifier: "serving-copy-tailnet-url", compact: true)
        }
    }
}

private struct ServeQuickConnectDisclosure: View {
    @ObservedObject var frontDoor: FrontDoorCoordinator
    let target: QuickConnectTarget
    let server: ServerInfo?
    @State private var isExpanded = false

    private var frontDoorTarget: QuickConnectTarget? {
        guard let server,
              let listener = frontDoor.listening,
              let target = QuickConnectTarget.frontDoor(listener, server: server),
              !frontDoor.collisions.contains(where: { $0.modelName == target.modelID }) else { return nil }
        return target
    }

    var body: some View {
        DisclosureGroup("Connection examples", isExpanded: $isExpanded) {
            if isExpanded {
                QuickConnectStrip(target: target, frontDoorTarget: frontDoorTarget)
                    .padding(.top, WorkbenchSpacing.sm)
            }
        }
        .accessibilityIdentifier("serving-connection-examples")
    }
}
