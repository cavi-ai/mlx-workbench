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
    struct Panel: Identifiable {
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

    @State private var action: EndpointChangeReview?
    @State private var workspaceSelection: String?
    @State private var inventoryFilter = ""
    @State private var inspectorScroll: ServingInspectorPresentation.Section?
    @State private var includesAvailable = false
    @State private var showsServerSetup = false
    @State private var actionError: String?
    @State private var expandedDetails: Set<String> = []
    @State private var revealedModelPath: String?
    @State private var reportedActionError: String?
    @State private var confirmsFleetSetAside = false
    private let onRouteSelection: (AppRoute) -> Void
    private let onEndpointSelection: (String?) -> Void
    @State private var showsSetupOptions = false
    @State private var revealInferenceRevision = UUID()
    @State private var promptPresentation: EndpointTestPresentation?
    @StateObject private var fleetHold: FleetOverrideHold
    private var pendingFleetAction: PendingFleetAction? {
        get { fleetHold.pending }
        nonmutating set { fleetHold.pending = newValue }
    }
    @State private var loginItem: LoginItemModel
    @State private var fleetMemory: FleetMemoryModel
    @State private var start: StartNowModel
    @State private var newEndpoint: AddEndpointModel
    @State private var reviews: EndpointReviewModel
    @State private var status: EndpointStatusModel
    @State private var menu: SlotMenuModel
    @State private var residency: ResidencyModel
    @State private var load: EndpointLoadModel
    @State private var access: EndpointAccessModel
    @State private var connectionBar: ConnectionBarModel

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
        _fleetHold = StateObject(wrappedValue: fleetHold ?? FleetOverrideHold())
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _frontDoor = ObservedObject(wrappedValue: appHost.frontDoor)
        _trainedAdapters = ObservedObject(wrappedValue: appHost.trainedAdapters)
        _loginItem = State(initialValue: LoginItemModel(
            supervisor: appHost.endpoint,
            agentRootPath: { appHost.config.mlxAgentPath.isEmpty ? appHost.vendorAgentPath : appHost.config.mlxAgentPath },
            fleetVerdict: { appHost.loginFleetVerdict() },
            loadPlans: { try await appHost.endpoint.loginItemPlans(api: appHost.api) }))
        _fleetMemory = State(initialValue: FleetMemoryModel(
            supervisor: appHost.endpoint, loadAgentBudget: { try await appHost.api.agentMemoryBudget() }))
        let changes = EndpointChanges(appHost: appHost)
        _start = State(initialValue: StartNowModel(
            workflow: appHost.modelWorkflow,
            model: {
                RunPresentation.shownModelPath(workflow: appHost.modelWorkflow.workflow, selectedModelPath: appHost.selectedModelPath)
                    .flatMap { appHost.library.index.model(at: $0) }
            },
            chip: { appHost.hardwareProfile.chip },
            isVerifyingProfile: { appHost.servingProfiles.activeID != nil },
            loadPresetList: { try await appHost.api.splashPresets() }))
        _newEndpoint = State(initialValue: AddEndpointModel(supervisor: appHost.endpoint, changes: changes))
        _reviews = State(initialValue: EndpointReviewModel(
            supervisor: appHost.endpoint, mayStop: { changes.mayStop($0) },
            liveServers: { appHost.servingInventory.structural.snapshot.liveServers }))
        _status = State(initialValue: EndpointStatusModel(supervisor: appHost.endpoint))
        _menu = State(initialValue: SlotMenuModel(supervisor: appHost.endpoint))
        _residency = State(initialValue: ResidencyModel(supervisor: appHost.endpoint))
        _load = State(initialValue: EndpointLoadModel(supervisor: appHost.endpoint))
        _access = State(initialValue: EndpointAccessModel(supervisor: appHost.endpoint))
        _connectionBar = State(initialValue: ConnectionBarModel(supervisor: appHost.endpoint))
        self.onRouteSelection = onRouteSelection
        self.onEndpointSelection = onEndpointSelection
    }

    // MARK: - State

    private var models: [LibraryModel] { appHost.library.snapshot?.models ?? [] }

    private var effectiveViewportWidth: CGFloat {
        let width = viewport.width > 0 ? viewport.width : (WorkbenchSize.assumedContentWidth + WorkbenchSpacing.pageInset * 2)
        return width - (width >= WorkbenchSize.Serving.splitMinimum ? WorkbenchSize.Serving.sidebar + 1 : 0)
    }

    private var layout: RunLayout { RunLayout(viewportWidth: effectiveViewportWidth) }
    private var innerWidth: CGFloat { layout.innerWidth }
    private var isCompact: Bool { layout.isCompact }
    private var isTwoLine: Bool { layout.isTwoLine }

    var body: some View {
        let structural = appHost.servingInventory.structural
        let allModels = models
        let modelIndex = appHost.library.index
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
            if old != shownPath { start.options = .init() }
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
            panelContent(panel.destination, rows: allRows)
        }
        .sheet(item: $reviews.port) { review in
            EndpointPortSheet(model: reviews, endpoint: endpoint, review: review) { actionError = $0 }
        }
        .sheet(item: gated($action)) { pending in
            EndpointChangeSheet(model: reviews, endpoint: endpoint, pending: pending, presets: start.presets,
                                onCancel: { action = nil }) { review in Task { await apply(review) } }
        }
        .sheet(item: gated($reviews.authentication)) { review in
            EndpointAuthenticationSheet(model: reviews, endpoint: endpoint, review: review) { actionError = $0 }
        }
        .sheet(item: gated($reviews.keyReset)) { review in
            WorkbenchKeyResetSheet(model: reviews, endpoint: endpoint, review: review) { actionError = $0 }
        }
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
            onTask: { await start.loadPresets() },
            onRouteTask: {
                async let discovery: Void = refreshDiscovery()
                await modelWorkflow.refreshServers()
                await discovery
            },
            onRouteActiveChanged: { active in
                if active { focusShownModel(); focusRequestedServer(); applyRequestedRuntime(); reopenPrompt() }
                else { closePrompt() }
            },
            onAppear: newEndpoint.suggestPortIfEmpty,
            onDisappear: closePrompt
        ))
        .modifier(ServeViewServerSyncModifier(
            selectedModelPath: start.selectedModel?.item.path,
            servers: modelWorkflow.servers,
            serversError: modelWorkflow.serversError,
            onSelectedModelChanged: {
                start.modelChanged()
                newEndpoint.role = nil
            },
            onServersChanged: { servers in trainedAdapters.receiveServers(servers, error: modelWorkflow.serversError) },
            onServersErrorChanged: { error in trainedAdapters.receiveServers(modelWorkflow.servers, error: error) }
        ))
        .modifier(ServeViewFormSyncModifier(
            selectedSplashPresetName: start.selectedPresetName,
            newSlotLoadOnRequest: newEndpoint.loadOnRequest,
            requireAPIKey: newEndpoint.requireKey,
            inferenceOptions: start.options,
            runtime: start.runtime,
            mode: start.mode,
            servingProfile: modelWorkflow.servingProfile,
            portText: start.portText,
            onSplashPresetChanged: { name in
                if !name.isEmpty { newEndpoint.loadOnRequest = true }
                start.presetChanged(to: name)
            },
            onLoadOnRequestChanged: start.loadOnRequestChanged,
            onRequireAPIKeyChanged: start.requireKeyChanged,
            onInferenceOptionsChanged: modelWorkflow.invalidateServePreview,
            onRuntimeChanged: start.settingsChanged,
            onModeChanged: start.modeChanged,
            onServingProfileChanged: start.profileChanged,
            onPortChanged: modelWorkflow.invalidateServePreview
        ))
    }

    @ViewBuilder
    private func panelContent(_ destination: Panel.Destination, rows: [ServingRow]) -> some View {
        switch destination {
        case .tailnet(let server):
            TailnetSharingWizard(server: server, coordinator: appHost.tailnetSharing)
        case .sources:
            ServingSourceIssuesSheet(
                endpoint: endpoint, inventory: appHost.servingInventory, rows: rows, models: models,
                onRestart: { slot in
                    panel = nil
                    actionError = nil
                    Task {
                        _ = await endpoint.restartSlot(id: slot.id)
                        actionError = endpoint.lastError
                    }
                },
                onOpenEndpoint: { row in
                    workspaceSelection = row.id
                    showsServerSetup = false
                    panel = nil
                },
                onOpenSources: { panel = nil; onRouteSelection(.sources) },
                onOpenHealth: { panel = nil; onRouteSelection(.health) },
                onDone: { panel = nil })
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
                await start.loadPresets(force: true)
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
                    start.selectedPresetName = preset.name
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
                if let row = selectedRow {
                    ConnectionBarSection(appHost: appHost, model: connectionBar, endpoint: endpoint, frontDoor: frontDoor,
                                         row: row, models: models, viewportWidth: effectiveViewportWidth, actions: sectionActions)
                }
                unreadableFleetNotice
                if let error = visibleActionError(structural: structural),
                   endpoint.fleetLoadProblem == nil || error != endpoint.persistenceError {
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

    private var unreadableFleetNotice: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let problem = endpoint.fleetLoadProblem {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    InlineMessage(kind: .error, text: endpoint.persistenceError ?? problem)
                    Button("Set aside and start empty") { confirmsFleetSetAside = true }
                        .disabled(endpoint.isChanging)
                        .accessibilityIdentifier("serving-set-aside-fleet")
                }
                .padding(WorkbenchSpacing.md)
            } else if let kept = endpoint.fleetFileKeptAs {
                InlineMessage(kind: .info, text: "The unreadable endpoint file was kept as \(kept.lastPathComponent).")
                    .padding(WorkbenchSpacing.md)
                    .accessibilityIdentifier("serving-fleet-kept-as")
            }
        }
        .confirmationDialog("Set the endpoint file aside?", isPresented: $confirmsFleetSetAside, titleVisibility: .visible) {
            Button("Set aside and start empty") {
                actionError = nil
                endpoint.setAsideUnreadableFleet()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("endpoint-fleet.json cannot be read. Workbench keeps it beside the new file as endpoint-fleet.unreadable-<time>.json. Serving starts with no endpoints.")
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
                ReadyModelPicker(catalog: readyModels, version: appHost.library.snapshotVersion,
                                 selectedPath: start.selectedModel?.item.path) { path in
                    guard let model = appHost.library.index.readyEndpoint(at: path) else { return }
                    appHost.selectedModelPath = path
                    modelWorkflow.prepareServe(model: model)
                    showsServerSetup = true
                }
            }
            if start.selectedModel != nil {
                StartNowSection(appHost: appHost, model: start, newEndpoint: newEndpoint, workflow: modelWorkflow, endpoint: endpoint,
                                viewportWidth: effectiveViewportWidth, shownPath: shownPath, present: present,
                                onReview: { action = $0 }, onOpenExisting: openExistingEndpoint, onRouteSelection: onRouteSelection)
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
                    if let name = s.splashPresetName, let existing = start.presets.first(where: { $0.name == name }) {
                        present(.splashEditor(existing: existing, slotID: s.id))
                    } else {
                        present(.splashPreset(s))
                    }
                }
            },
            onManageStrataProfiles: slot.map { s in { present(.profile(s)) } }
        ) { section in
            switch section {
            case .status:
                EndpointStatusSection(appHost: appHost, model: status, menu: menu, endpoint: endpoint, workflow: modelWorkflow,
                                      row: row, rows: rows, models: models, modelIndex: modelIndex, presets: start.presets,
                                      isCompact: isCompact, onPrompt: { promptPresentation = $0 }, actions: sectionActions)
            case .load:
                EndpointLoadSection(appHost: appHost, model: load, residency: residency, fleetMemory: fleetMemory, loginItem: loginItem,
                                    endpoint: endpoint, row: row, modelIndex: modelIndex, context: context, presets: start.presets,
                                    viewportWidth: effectiveViewportWidth, memory: appHost.resources.memory,
                                    contextTokens: appHost.resources.contextTokens, actions: sectionActions)
            case .inference: unmanagedInferenceSection(row)
            case .acceleration: ServingInferenceEvidenceView(rows: unmanagedAcceleration(server))
            case .access:
                EndpointAccessSection(appHost: appHost, model: access, endpoint: endpoint, row: row,
                                      onRouteSelection: onRouteSelection, actions: sectionActions)
            case .tasks: tasksSection(row, modelIndex: modelIndex)
            }
        }
        .id(row.id)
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

    private var sectionActions: EndpointSectionActions {
        EndpointSectionActions(
            present: present,
            report: { actionError = $0 },
            route: onRouteSelection,
            scroll: { inspectorScroll = $0 },
            select: { workspaceSelection = $0 },
            authenticate: prepareAuthentication,
            copyKey: { hash in if let error = reviews.copyKey(hash) { actionError = error } },
            resetWorkbenchKey: prepareWorkbenchKeyReset,
            changePort: { slot, portText in if let error = reviews.reviewPort(slot, portText: portText) { actionError = error } },
            changeModel: changeModel,
            start: { prepare(slot: $0, remove: false) },
            restart: restart,
            remove: reviewServerRemoval
        )
    }

    private func openServerSetup() {
        showsServerSetup = true; workspaceSelection = nil
        actionError = nil
        newEndpoint.begin { showsServerSetup }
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
        start.mode = .startNow
        start.runtime = request.runtime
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

    // MARK: - Endpoints

    private var servingRows: [ServingRow] {
        ServingRows.build(slots: endpoint.fleet.slots, snapshot: appHost.servingInventory.structural.snapshot)
    }

    private func openExistingEndpoint(_ expected: ServerInfo) async {
        await start.openExisting {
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
    }

    private func refreshServing() async {
        await modelWorkflow.refreshServers()
        await appHost.servingInventory.refresh(refreshHosts: true)
        await fleetMemory.refresh()
    }

    private func refreshDiscovery() async {
        if appHost.liveServicesStarted { await appHost.servingInventory.refresh(refreshHosts: false) }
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

    /// Reviews a new endpoint for a role, or gives the role to an unassigned endpoint already holding the model.
    private func chooseModel(for role: ServingRole, _ model: LibraryModel) {
        reviews.rolePresetName = ""
        newEndpoint.assign(role, to: model, report: { actionError = $0 }, onReview: { action = $0 })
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
        if reviews.needsKeySetup(required: required) { present(.keyWizard); return }
        Task {
            if let error = await reviews.reviewAuthentication(slot, required: required) { actionError = error }
        }
    }

    private func prepareWorkbenchKeyReset() {
        Task {
            if let error = await reviews.reviewKeyReset() { actionError = error }
        }
    }

    private func restart(_ slot: EndpointSlot) {
        actionError = nil
        Task {
            _ = await endpoint.recoverSlot(id: slot.id)
            actionError = endpoint.lastError
        }
    }
}
