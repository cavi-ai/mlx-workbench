import SwiftUI

struct ManualWiringDraft: Equatable {
    var model = ""
    var path = ""
    var target = "mlx_lm"

    var request: ManualWiringRequest? {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, !path.isEmpty, !target.isEmpty else { return nil }
        return ManualWiringRequest(model: model, path: path, target: target)
    }
}

struct ManualWiringRequest: Equatable {
    let model: String
    let path: String
    let target: String
}

struct ManualWiringPreview {
    let request: ManualWiringRequest
    let hash: String
    let payload: [String: Any]?
}

@MainActor
final class ManualWiringSession: ObservableObject {
    enum Operation: Equatable { case previewing, applying }

    @Published var draft = ManualWiringDraft() {
        didSet {
            guard draft != oldValue else { return }
            revision += 1
            if preview != nil || operation == .previewing {
                guidance = "Inputs changed. Preview again before confirming."
            }
            preview = nil
            errorMessage = nil
            notice = nil
        }
    }
    @Published private(set) var preview: ManualWiringPreview?
    @Published private(set) var operation: Operation?
    @Published private(set) var errorMessage: String?
    @Published private(set) var notice: String?
    @Published private(set) var guidance: String?
    private var revision = 0
    private let previewOperation: (ManualWiringRequest) async throws -> WireResult
    private let applyOperation: (ManualWiringRequest, String) async throws -> WireResult

    init(preview: @escaping (ManualWiringRequest) async throws -> WireResult,
         apply: @escaping (ManualWiringRequest, String) async throws -> WireResult) {
        previewOperation = preview
        applyOperation = apply
    }

    var isBusy: Bool { operation != nil }
    var canPreview: Bool { !isBusy && draft.request != nil }
    var canConfirm: Bool {
        !isBusy && preview != nil && preview?.request == draft.request
            && preview?.hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    @discardableResult
    func previewWiring() -> Task<Void, Never>? {
        guard canPreview, let request = draft.request else { return nil }
        let revision = revision
        operation = .previewing
        preview = nil
        errorMessage = nil
        notice = nil
        guidance = nil
        return Task {
            defer { operation = nil }
            do {
                let wire = try await previewOperation(request)
                guard self.revision == revision, draft.request == request else { return }
                guard let hash = wire.preview_hash,
                      !hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    errorMessage = "Wiring preview did not include a confirmation hash. Preview again before confirming."
                    return
                }
                preview = ManualWiringPreview(request: request, hash: hash, payload: wire.config)
            } catch {
                guard self.revision == revision else { return }
                errorMessage = "Wiring preview failed: \(AppHost.render(error)) Preview again before confirming."
            }
        }
    }

    @discardableResult
    func confirmWiring() -> Task<Void, Never>? {
        guard canConfirm, let preview else { return nil }
        operation = .applying
        self.preview = nil
        errorMessage = nil
        notice = nil
        guidance = nil
        return Task {
            defer { operation = nil }
            do {
                let wire = try await applyOperation(preview.request, preview.hash)
                switch wire.applied {
                case true?: notice = "Wiring applied."
                case false?: errorMessage = "Wiring was not applied. Review the config file and preview again before confirming."
                case nil: errorMessage = "Wiring application was not confirmed. Check the config file, then preview again before confirming."
                }
            } catch {
                errorMessage = "Wiring failed: \(AppHost.render(error)) Check the config file, then preview again before confirming."
            }
        }
    }
}

// MARK: - WireView
// Preview / apply runtime wiring for a model into a target config.

struct WireView: View {
    let appHost: AppHost
    let fixedServer: ServerInfo?
    @ObservedObject private var endpoint: EndpointSupervisor
    @ObservedObject private var frontDoor: FrontDoorCoordinator
    @ObservedObject private var wiring: WiringCoordinator
    @ObservedObject private var endpointTest: EndpointTestCoordinator
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator
    @Environment(\.isRouteActive) private var isRouteActive
    private let onRouteSelection: (AppRoute) -> Void

    @StateObject private var manual: ManualWiringSession

    @State private var selectedServerID: String?
    @State private var isRefreshingServer = false
    @State private var hasServerStatus = false
    @State private var serverMessage: String?
    @State private var wiredServer: ServerInfo?
    @State private var wiredTransactionID: UUID?
    @State private var capture: WiredWorkflowCapture?
    @State private var importAfterCapture = false
    @State private var isPreparingCapture = false
    @State private var captureError: String?
    @State private var routingError: String?
    @State private var layout = ClientsLayout()
    @State private var showsSetupDoctor = false
    @State private var showsConnectWizard = false
    @State private var connectWizardClient: ServingClient = .opencode
    @State private var promptPresentation: EndpointTestPresentation?
    @State private var credentialMessage: String?

    init(appHost: AppHost, fixedServer: ServerInfo? = nil, onRouteSelection: @escaping (AppRoute) -> Void = { _ in }) {
        self.appHost = appHost
        self.fixedServer = fixedServer
        self.onRouteSelection = onRouteSelection
        if fixedServer != nil {
            _layout = State(initialValue: ClientsLayout(viewportWidth: 0))
        }
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _frontDoor = ObservedObject(wrappedValue: appHost.frontDoor)
        _wiring = ObservedObject(wrappedValue: appHost.wiring)
        _endpointTest = ObservedObject(wrappedValue: appHost.endpointTest)
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _manual = StateObject(wrappedValue: ManualWiringSession(
            preview: { request in
                try await appHost.api.wirePreview(model: request.model, path: request.path, target: request.target)
            },
            apply: { request, hash in
                try await appHost.api.wireApply(model: request.model, path: request.path, previewHash: hash, target: request.target)
            }
        ))
    }

    private var runningServers: [ServerInfo] {
        appHost.modelWorkflow.servers.filter { $0.state?.lowercased() == "running" }
    }

    private var selectedServer: ServerInfo? {
        if let fixedServer {
            return runningServers.first { $0.id == fixedServer.id && $0.pid == fixedServer.pid && $0.startedAt == fixedServer.startedAt }
        }
        return runningServers.first { $0.id == selectedServerID }
    }
    private var selectedEndpoint: WireEndpoint? { selectedServer.flatMap { WireEndpoint(server: $0) } }
    private var hasCurrentClientPreview: Bool { wiring.previewMatches(server: selectedServer) }
    private var resultTransaction: WiringTransaction? {
        wiring.transactions.first { $0.id == wiredTransactionID && $0.rolledBackAt == nil }
    }
    private var wiredTransaction: WiringTransaction? {
        resultTransaction.flatMap { $0.receipts.isEmpty ? nil : $0 }
    }

    private var presentation: ClientsPresentation {
        ClientsPresentation.make(
            installations: wiring.installations,
            readings: wiring.readings,
            servers: appHost.modelWorkflow.servers,
            selectedServerID: selectedServer?.id ?? selectedServerID,
            pendingTargetID: hasCurrentClientPreview ? selectedServer?.id : nil,
            plannedClientIDs: Set(wiring.plans.map(\.clientID)),
            hasServerStatus: hasServerStatus
        )
    }

    private var showsPreview: Bool { !wiring.plans.isEmpty && wiring.previewHash != nil }

    private var prominence: ClientsProminence {
        ClientsProminence.make(
            showsPreview: showsPreview, hasCurrentPreview: hasCurrentClientPreview, showsMeasurement: wiredTransaction != nil
        )
    }

    private var notices: [ClientsNotice] {
        ClientsNotice.make(
            serverMessage: serverMessage, lastError: wiring.lastError, persistenceError: wiring.persistenceError,
            captureError: wiredTransaction != nil ? captureError : nil
        )
    }

    var body: some View {
        Group {
            if fixedServer != nil { clientWiringSection }
            else { standalone }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if fixedServer != nil { layout = ClientsLayout(viewportWidth: width, previous: layout) }
        }
        .task(id: isRouteActive) {
            hasServerStatus = false
            guard isRouteActive else { return }
            await refreshServers()
            openRequestedSetup()
        }
        .onChange(of: appHost.handoffs[.clientSetup]) { _, _ in openRequestedSetup() }
        .sheet(isPresented: $showsSetupDoctor) {
            ClientSetupDoctorView(wiring: wiring, hosts: appHost.modelHosts, workflow: appHost.modelWorkflow,
                selectedServerID: $selectedServerID, refreshClientsAndServers: { await refreshServers(); return serverMessage == nil },
                previewClient: { await previewClients(clientIDs: [$0]) },
                onOpenRun: { onRouteSelection(.run) }, onOpenHealth: { onRouteSelection(.health) })
        }
        .sheet(isPresented: $showsConnectWizard) {
            ClientSetupWizard(appHost: appHost, client: connectWizardClient, server: selectedServer, onRouteSelection: onRouteSelection)
        }
        .sheet(item: $promptPresentation) { presentation in
            EndpointTestSheet(presentation: presentation, coordinator: endpointTest, showActivity: { id in
                promptPresentation = nil
                appHost.handoffs.send(ActivityInferenceRequest(target: .prompt(id)), as: .revealInference)
                onRouteSelection(.activity)
            }, configureClients: {
                promptPresentation = nil
                showsConnectWizard = true
            })
        }
        .sheet(item: $capture, onDismiss: {
            if importAfterCapture { importAfterCapture = false; reviewReport() }
        }) { capture in
            WorkflowCaptureRequestView(models: [capture.model], initialModelPath: capture.model.path,
                environment: appHost.watch.currentFingerprintDescription, endpoint: capture.endpoint,
                initialHarness: capture.harness, onImport: { importAfterCapture = true; self.capture = nil })
        }
    }

    private var standalone: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                    clientWiringSection
                    formSection
                }
                .frame(maxWidth: WorkbenchSize.Clients.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(WorkbenchSpacing.pageInset)
            }
            .defaultScrollAnchor(.top)
            .onChange(of: viewport.size.width, initial: true) { _, width in
                layout = ClientsLayout(viewportWidth: width, previous: layout)
            }
        }
    }

    // MARK: - Cross-client wiring

    private var clientWiringSection: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            boardHeader
            ClientsBoardView(
                presentation: presentation, mode: layout.boardMode,
                isRefreshing: isRefreshingServer, isRouteActive: isRouteActive,
                onOpenRun: { onRouteSelection(.run) },
                onSelectEndpoint: { id in if fixedServer == nil { selectedServerID = id } },
                onConnectClient: { client in
                    connectWizardClient = client
                    showsConnectWizard = true
                },
                onRevealClientConfig: { path in
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                },
                picker: { endpointPicker }
            )
            actionRow
            noticeViews(.actions)
            if showsPreview, let hash = wiring.previewHash { previewSurface(hash: hash) }
            if let transaction = resultTransaction {
                credentialActions(transaction)
                ClientsOutcomeView(
                    result: transaction.resultSummary, hasIssues: !transaction.failures.isEmpty, prominence: prominence,
                    showsMeasurement: wiredTransaction != nil, isPreparing: isPreparingCapture,
                    isMeasureDisabled: isPreparingCapture || isRefreshingServer || wiring.isApplying || wiring.isCheckingServer,
                    onMeasure: { Task { await prepareCapture() } }, onReview: reviewReport
                ) { noticeViews(.measurement) }
            }
        }
    }

    @ViewBuilder
    private func credentialActions(_ transaction: WiringTransaction) -> some View {
        if let server = wiredServer, server.apiKeySHA256 != nil, !transaction.receipts.isEmpty {
            WorkbenchSurface {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    Label("Protected connection", systemImage: "lock.shield").font(WorkbenchTypography.emphasis)
                    ForEach(Array(Set(transaction.receipts.compactMap(\.credentialInstruction))).sorted(), id: \.self) { instruction in
                        Text(instruction).font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        Button("Copy inference key") { Task { await copyInferenceKey(server) } }
                            .accessibilityIdentifier("client-copy-inference-key")
                            .disabled(wiring.isCheckingServer || wiring.isApplying || isRefreshingServer)
                        Button("Try a prompt…") { promptPresentation = endpointTest.open(server) }
                            .disabled(!EndpointTestCoordinator.supports(server) || endpointTest.isSending
                                || endpointTest.presentationID != nil || appHost.occupancy.blocksStop(server))
                    }
                    Text("Copy only into an app you authorize. Clipboard access is temporary; testing may load the model.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    if let credentialMessage { Text(credentialMessage).font(WorkbenchTypography.secondary) }
                }
            }
        }
    }

    private func copyInferenceKey(_ server: ServerInfo) async {
        credentialMessage = nil
        do {
            let key = try await wiring.inferenceKey(server: server, currentServers: {
                guard await appHost.modelWorkflow.refreshServingStatus() else { throw WiringError.serverChanged }
                return appHost.modelWorkflow.servers
            })
            guard isRouteActive, !Task.isCancelled else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(key, forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            guard pasteboard.writeObjects([item]) else { throw CocoaError(.fileWriteUnknown) }
            let change = pasteboard.changeCount
            credentialMessage = "Inference key copied. Clipboard clears after one minute unless replaced."
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(60))
                if pasteboard.changeCount == change { pasteboard.clearContents() }
            }
        } catch { credentialMessage = error.localizedDescription }
    }

    // MARK: Header

    private var refreshButton: some View {
        Button(isRefreshingServer ? "Refreshing…" : "Refresh clients and servers") {
            Task { await refreshServers() }
        }
        .frame(minWidth: WorkbenchSize.Clients.refreshWidth, alignment: .trailing)
        .disabled(isRefreshingServer || wiring.isCheckingServer || wiring.isApplying)
    }

    @ViewBuilder
    private var endpointPicker: some View {
        if fixedServer == nil && !runningServers.isEmpty {
            Picker("Endpoint", selection: $selectedServerID) {
                Text("Choose a running server…").tag(String?.none)
                ForEach(runningServers) { server in
                    Text("\(URL(fileURLWithPath: server.modelIdentity).lastPathComponent)\(server.adapterSummary.map { " · " + $0 } ?? "") :\(server.port.map(String.init) ?? "?")")
                        .tag(String?.some(server.id))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Endpoint")
            .accessibilityIdentifier("client-wiring-endpoint")
            .disabled(isRefreshingServer || wiring.isCheckingServer || wiring.isApplying)
        }
    }

    private var boardHeader: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Client wiring")
                Spacer()
                refreshButton
            }
            Text("Point installed clients at a running local server. Each client's own config is written atomically with backup and rollback.")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
            HStack {
                Button { showsConnectWizard = true } label: {
                    Label("Connect app…", systemImage: "plus")
                }.buttonStyle(.workbenchPrimary).accessibilityIdentifier("open-connect-app-wizard")
                Button { showsSetupDoctor = true } label: {
                    Label("Check existing setup…", systemImage: "stethoscope")
                }.accessibilityIdentifier("open-client-setup-doctor")
            }
            .disabled(isRefreshingServer || wiring.isCheckingServer || wiring.isApplying)
            if let unroutedCount = Optional(endpoint.fleet.slots.filter { $0.enabled && $0.apiKeySHA256 != endpoint.fleet.frontDoor?.apiKeySHA256 }.count),
               unroutedCount > 0 {
                HStack(spacing: WorkbenchSpacing.sm) {
                    InlineMessage(
                        kind: .warning,
                        text: frontDoor.listening?.chatModels.isEmpty == false
                            ? "\(unroutedCount) enabled model\(unroutedCount == 1 ? "" : "s") use separate ports instead of the unified Workbench API."
                            : "Route enabled models through the Workbench API so every app shares one port and loads models on demand."
                    )
                    Button("Route models on Workbench API") {
                        Task {
                            routingError = nil
                            guard await endpoint.routeAllEndpointsThroughWorkbenchAPI() else {
                                routingError = endpoint.lastError
                                return
                            }
                            await frontDoor.startProtected(using: endpoint)
                            routingError = frontDoor.error
                            await refreshServers()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(endpoint.isChanging || frontDoor.busy)
                    .accessibilityIdentifier("clients-route-workbench-api")
                }
            }
            if let error = routingError {
                InlineMessage(kind: .error, text: error)
            }
            noticeViews(.header)
        }
    }

    @ViewBuilder
    private func noticeViews(_ slot: ClientsNotice.Slot) -> some View {
        ForEach(notices.filter { $0.slot == slot }) { notice in
            if notice.isError {
                ErrorBanner(text: notice.text)
            } else {
                Text(notice.text).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        if layout.wrapsActions {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { wiringActions }
        } else {
            HStack(spacing: WorkbenchSpacing.xs) { wiringActions }
        }
    }

    // MARK: Preview

    @ViewBuilder
    private func previewSurface(hash: String) -> some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                if layout.wrapsPreviewHeader {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                        SectionTitle(text: "Wiring preview")
                        staleWarning
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.sm) {
                        SectionTitle(text: "Wiring preview")
                        staleWarning
                    }
                }
                if let reviewed = wiring.reviewedEndpoint {
                    Text(reviewed.modelName)
                        .font(WorkbenchTypography.emphasis)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("client-wiring-reviewed-model")
                    Text(reviewed.baseURL)
                        .font(WorkbenchTypography.value)
                        .foregroundStyle(WorkbenchColor.muted)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("client-wiring-reviewed-endpoint")
                }
                if wiring.reviewedEndpoint?.apiKeySHA256 != nil {
                    Label("API-key protected", systemImage: "lock.shield")
                        .font(WorkbenchTypography.secondary)
                        .accessibilityIdentifier("client-wiring-protected")
                    Text("Only the inference key is shared. Resetting it affects every app connected to this endpoint.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
                ForEach(wiring.plans) { plan in
                    if let instruction = plan.credentialInstruction {
                        Text(instruction).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                    }
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                            ForEach(Array(plan.redactedDiff.enumerated()), id: \.offset) { _, line in
                                Text(diffText(line))
                                    .font(WorkbenchTypography.value)
                                    .foregroundStyle(diffColor(line.kind))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.top, WorkbenchSpacing.xxs)
                    } label: {
                        planLabel(plan)
                    }
                }
                Button("Confirm client wiring") {
                    if let server = selectedServer {
                        Task { @MainActor in
                            let transaction = await wiring.confirm(server: server, previewHash: hash, currentServers: {
                                guard await appHost.modelWorkflow.refreshServingStatus() else {
                                    throw WorkflowEvidenceError.invalid("Could not establish current server status.")
                                }
                                return appHost.modelWorkflow.servers
                            })
                            if let transaction {
                                wiredServer = server
                                wiredTransactionID = transaction.id
                                captureError = nil
                            } else {
                                clearWiringResult()
                            }
                        }
                    }
                }
                .clientsProminence(prominence.confirm)
                .disabled(wiring.isApplying || wiring.isCheckingServer || isRefreshingServer || !hasCurrentClientPreview)
                .help(hasCurrentClientPreview ? "Apply the reviewed changes to the listed client configs." : "Preview the selected endpoint before confirming.")
            }
        }
    }

    @ViewBuilder
    private var staleWarning: some View {
        if !hasCurrentClientPreview {
            Label("Endpoint changed. Preview client wiring again.", systemImage: "arrow.clockwise")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.warning)
        }
    }

    @ViewBuilder
    private func planLabel(_ plan: ClientEditPlan) -> some View {
        if layout.wrapsPreviewHeader {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                Text(plan.displayName).font(WorkbenchTypography.emphasis)
                Text(plan.summary).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                if plan.rewritesFile {
                    Text("reformats file").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                }
            }
        } else {
            HStack {
                Text(plan.displayName).font(WorkbenchTypography.emphasis)
                if plan.rewritesFile {
                    Text("reformats file").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                }
                Spacer()
                Text(plan.summary).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
        }
    }

    private func prepareCapture() async {
        guard !isPreparingCapture, let wiredServer, let transaction = wiredTransaction else { return }
        isPreparingCapture = true
        defer { isPreparingCapture = false }
        do {
            guard await appHost.modelWorkflow.refreshServingStatus() else {
                throw WorkflowEvidenceError.invalid("Server status unavailable. Refresh before measuring this workflow.")
            }
            guard isRouteActive, let currentTransaction = wiredTransaction, currentTransaction.id == transaction.id else { return }
            let models = (appHost.library.snapshot?.models ?? []).filter { $0.readiness == .ready }
                .map { WorkflowCaptureModel(path: $0.item.path, name: $0.displayName, signature: $0.item.signature) }
            capture = try WiredWorkflowCapture.make(reviewedServer: wiredServer, currentServers: appHost.modelWorkflow.servers,
                transaction: currentTransaction, models: models)
            captureError = nil
        } catch { captureError = AppHost.render(error) }
    }

    private func reviewReport() {
        appHost.handoffs.send(WorkflowReportImportRequest(), as: .importWorkflowReport)
        onRouteSelection(.compare)
    }

    @ViewBuilder
    private var wiringActions: some View {
        clientPreviewButton.clientsProminence(prominence.preview)
        if wiring.rollbackAvailable {
            Button("Roll back last wiring") {
                wiring.rollback()
                clearWiringResult()
            }
                .buttonStyle(.bordered).disabled(wiring.isApplying || wiring.isCheckingServer || isRefreshingServer)
        }
    }

    private var clientPreviewButton: some View {
        Button(hasCurrentClientPreview ? "Refresh preview" : "Preview client wiring") {
            Task { await previewClients() }
        }
        .disabled(selectedEndpoint == nil || isRefreshingServer || wiring.isCheckingServer || wiring.isApplying || wiring.installations.allSatisfy(\.advisoryOnly))
        .help("Review proposed client config changes before applying them.")
    }

    private func openRequestedSetup() {
        guard isRouteActive, appHost.handoffs.take(.clientSetup) != nil else { return }
        showsSetupDoctor = true
    }

    @discardableResult
    private func previewClients(clientIDs: Set<String>? = nil) async -> Bool {
        guard !isRefreshingServer, !wiring.isCheckingServer, !wiring.isApplying else { return false }
        clearWiringResult()
        let chosen = selectedServer
        await refreshServers()
        guard isRouteActive, let chosen, let current = selectedServer,
              ClientWiringSelection.sameServer(chosen, current) else {
            serverMessage = "Selected server stopped or changed. Choose a running server and preview again."
            return false
        }
        await wiring.preview(server: current, clientIDs: clientIDs)
        return !wiring.plans.isEmpty
    }

    private func clearWiringResult() {
        wiredTransactionID = nil
        wiredServer = nil
        captureError = nil
    }

    private func readConfigs() async {
        if isRouteActive { await wiring.refreshReadings() }
    }

    private func readServingStatus() async -> Bool {
        let ok = await appHost.modelWorkflow.refreshServingStatus()
        hasServerStatus = true
        return ok
    }

    private func refreshServers() async {
        guard !isRefreshingServer else { return }
        isRefreshingServer = true
        defer { isRefreshingServer = false }
        let status = await ClientsRefresh.run(readConfigs: { await readConfigs() }, readStatus: { await readServingStatus() })
        guard status else {
            selectedServerID = nil; serverMessage = "Server status unavailable. Refresh before previewing client wiring."
            return
        }
        guard isRouteActive else { return }
        serverMessage = nil
        if let request = appHost.handoffs[.wireClient] {
            let matching = ClientWiringSelection.matchingServers(request: request, servers: runningServers)
            selectedServerID = matching.count == 1 ? matching[0].id : nil
            if matching.isEmpty {
                serverMessage = request.expectedServer == nil
                    ? "The chosen model is not running. Start it in Serving, then refresh here."
                    : "The selected server changed or stopped. Refresh Serving and choose Connect app again."
            }
            else if matching.count > 1 { serverMessage = "The chosen model has multiple running endpoints. Choose the port to wire." }
            appHost.handoffs.finish(request, as: .wireClient)
        } else if !runningServers.contains(where: { $0.id == selectedServerID }) { selectedServerID = nil }
        if let fixedServer { selectedServerID = selectedServer?.id; if selectedServer == nil { serverMessage = "This server changed or stopped. Select its current endpoint before connecting apps." } }
    }

    private func diffText(_ line: DiffLine) -> String {
        switch line.kind {
        case .context: return "  \(line.text)"
        case .added: return "+ \(line.text)"
        case .removed: return "- \(line.text)"
        }
    }

    private func diffColor(_ kind: DiffLineKind) -> Color {
        switch kind {
        case .context: return WorkbenchColor.ink
        case .added: return WorkbenchColor.success
        case .removed: return WorkbenchColor.failure
        }
    }

    @ViewBuilder
    private var manualWireControls: some View {
        Picker("Target runtime", selection: $manual.draft.target) {
            Text("mlx_lm").tag("mlx_lm")
            Text("mlx-vlm").tag("mlx-vlm")
            Text("ollama").tag("ollama")
            Text("lmstudio").tag("lmstudio")
            Text("litellm").tag("litellm")
        }
        .frame(maxWidth: 180, alignment: .leading)
        .accessibilityLabel("Target runtime")
        .accessibilityIdentifier("manual-wire-target")
        .disabled(manual.operation == .applying)
        manualPreviewButton.clientsProminence(manual.preview == nil)
    }

    private var manualPreviewButton: some View {
        Button("Preview Wire") { manual.previewWiring() }
            .disabled(!manual.canPreview)
            .help("Review the model, config file and target runtime before writing this file.")
            .accessibilityIdentifier("manual-wire-preview")
    }

    private var formSection: some View {
        // Cross-client wiring above is the supported path; manual wiring stays collapsed.
        DisclosureGroup {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Text("Model repo id").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
                    TextField("Model repo id", text: $manual.draft.model)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Model repo id")
                        .accessibilityIdentifier("manual-wire-model")
                        .disabled(manual.operation == .applying)
                }
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                    Text("Config file path").font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
                    HStack(spacing: WorkbenchSpacing.xs) {
                        TextField("Config file path", text: $manual.draft.path)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Config file path")
                            .accessibilityIdentifier("manual-wire-path")
                            .disabled(manual.operation == .applying)
                        Button("Choose…") { chooseManualConfigFile() }
                            .disabled(manual.operation == .applying)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: WorkbenchSpacing.xs) { manualWireControls }
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { manualWireControls }
                }
                if let operation = manual.operation {
                    ProgressView(operation == .previewing ? "Previewing wiring…" : "Applying wiring…")
                        .font(WorkbenchTypography.secondary)
                        .accessibilityIdentifier("manual-wire-progress")
                }
                if let guidance = manual.guidance {
                    Label(guidance, systemImage: "arrow.clockwise")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                if let preview = manual.preview { manualReview(preview) }
                if let error = manual.errorMessage {
                    ErrorBanner(text: error).accessibilityIdentifier("manual-wire-result")
                }
                if let notice = manual.notice {
                    Label(notice, systemImage: "checkmark.circle")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.success)
                        .accessibilityIdentifier("manual-wire-result")
                }
            }
            .padding(.top, WorkbenchSpacing.xs)
        } label: {
            Text("Advanced: manual single-file wiring")
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.muted)
        }
    }

    private func chooseManualConfigFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if !manual.draft.path.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: manual.draft.path).deletingLastPathComponent()
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            manual.draft.path = url.path
        }
    }

    private func manualReview(_ preview: ManualWiringPreview) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            SectionTitle(text: "Manual wiring review")
            reviewedValue("Model repo id", value: preview.request.model, id: "manual-wire-reviewed-model")
            reviewedValue("Config file", value: preview.request.path, id: "manual-wire-reviewed-path")
            reviewedValue("Target runtime", value: preview.request.target, id: "manual-wire-reviewed-target")
            Button("Confirm manual wiring") { manual.confirmWiring() }
                .buttonStyle(.workbenchPrimary)
                .disabled(!manual.canConfirm)
                .help("Write the reviewed model and target runtime to the reviewed config file.")
                .accessibilityIdentifier("manual-wire-confirm")
            if let payload = preview.payload {
                RawJSONDisclosure("Raw wiring payload", value: payload)
            }
        }
        .formSection {}
    }

    private func reviewedValue(_ label: String, value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text(label).font(WorkbenchTypography.label).foregroundStyle(WorkbenchColor.muted)
            Text(value)
                .font(WorkbenchTypography.value)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .accessibilityLabel(label + ": " + value)
                .accessibilityIdentifier(id)
        }
    }
}
