import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct UseWorkspaceView: View {
    let appHost: AppHost
    let onRouteSelection: (AppRoute) -> Void
    @ObservedObject private var coordinator: UseWorkspaceCoordinator
    @ObservedObject private var workflow: ModelWorkflowCoordinator
    @ObservedObject private var servedTasks: ServedTaskSessions
    @Environment(\.isRouteActive) private var isRouteActive
    @FocusState private var messageFocused: Bool
    @State private var showHistory = false
    @State private var sidebarHidden = false
    @State private var preferredHistoryWidth: CGFloat = WorkbenchSize.Use.historyIdealWidth
    @State private var preferredContextWidth: CGFloat = WorkbenchSize.Use.contextIdealWidth
    @State private var showSettings = false
    @State private var requestSettingsDraft: UseRequestSettingsDraft?
    @State private var saveRequestDefaults = false
    private struct Review: Identifiable {
        let id = UUID()
        let document: LocalTextDocument
        let sessionID: UUID
        let server: ServerInfo
    }
    @State private var review: Review?
    @State private var filePanelPresented = false
    @State private var refreshingServers = false
    @State private var showChatServer = false
    @State private var chatServerSessionID: UUID?
    @State private var chatServerReview: EndpointChangeReview?
    @State private var chatServerError: String?
    /// The unserved model whose chat role is being chosen.
    @State private var chatServerRoleModel: LibraryModel?
    @State private var chatServerBusy = false
    @State private var chatServerHold: String?
    @State private var startingChatInline = false
    @State private var inlineStartError: String?
    @State private var sessionSearch = ""
    @State private var showModelChooserSheet = false
    @State private var libraryIndexCache = UseLibraryIndexCache()
    private var controlsPresented: Bool { showHistory || showSettings || filePanelPresented || review != nil || showChatServer }

    init(appHost: AppHost, onRouteSelection: @escaping (AppRoute) -> Void) {
        self.appHost = appHost; self.onRouteSelection = onRouteSelection
        _coordinator = ObservedObject(wrappedValue: appHost.useWorkspace)
        _workflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
        _servedTasks = ObservedObject(wrappedValue: appHost.servedTasks)
    }
    private var libraryIndex: UseLibraryIndex { libraryIndexCache.index(for: appHost.library.snapshot) }
    private func endpointIsLive(_ server: ServerInfo) -> Bool {
        workflow.servers.contains { $0.sameProcess(as: server) && $0.state == "running" }
    }
    private func sendBlockReason(_ session: UseSession, index: UseLibraryIndex) -> String? {
        guard session.mode == .chat else { return nil }
        if let serversError = workflow.serversError { return serversError }
        guard index.model(for: session.modelPath) != nil else { return nil }
        if let endpoint = session.endpoint, !endpointIsLive(endpoint) {
            return "\(index.displayName(for: session))'s server is disconnected. Start it or choose another running server."
        }
        guard session.endpoint == nil else { return nil }
        return "\(index.displayName(for: session)) is not running. Choose a server, or set one up. Your message stays here."
    }
    private func adoptSelectedLibraryName() async {
        guard let session = coordinator.selected, let model = libraryIndex.model(for: session.modelPath) else { return }
        await coordinator.adoptLibraryName(model.displayName, modelPath: model.item.path)
    }
    private var choices: [UseConnectionChoice] {
        guard let session = coordinator.selected else { return [] }
        var choices: [String: UseConnectionChoice] = [:]
        for server in workflow.servers where UseChatClient.supports(server) && UseChatClient.matches(server, modelPath: session.modelPath) {
            let choice = UseConnectionChoice(server); choices[choice.id] = choice
        }
        if let server = session.endpoint { let choice = UseConnectionChoice(server); choices[choice.id] = choice }
        return choices.values.sorted { ($0.server.port ?? 0, $0.id) < ($1.server.port ?? 0, $1.id) }
    }

    var body: some View {
        let index = libraryIndex
        GeometryReader { geometry in
            let layout = UseWorkspaceLayout.columns(
                forWidth: geometry.size.width,
                mode: coordinator.selected?.mode, hasSessions: !coordinator.sessions.isEmpty
            )
            let widths = UseWorkspaceLayout.resolveWidths(
                availableWidth: geometry.size.width,
                columns: layout,
                sidebarHidden: sidebarHidden,
                preferredHistory: preferredHistoryWidth,
                preferredContext: preferredContextWidth
            )
            HStack(spacing: 0) {
                if widths.history > 0 {
                    history(index, inSheet: false)
                        .frame(width: widths.history, height: geometry.size.height, alignment: .topLeading)
                        .clipped()
                    UsePaneResizeHandle(
                        width: $preferredHistoryWidth,
                        range: WorkbenchSize.Use.historyMinWidth...widths.maxHistory,
                        defaultWidth: WorkbenchSize.Use.historyIdealWidth,
                        edge: .leading
                    )
                }
                VStack(spacing: 0) {
                    header(showHistoryButton: layout.showHistoryButton, showSidebarToggle: layout.showHistory, showContext: layout.showContext, index: index)
                    Divider()
                    if let session = coordinator.selected {
                        if session.mode == .chat { chat(session, index: index) }
                        else { tasks(session, index: index) }
                    } else if !coordinator.hasLoaded && coordinator.error == nil {
                        ProgressView("Opening work sessions…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if index.usable.isEmpty {
                        emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        UseModelChooser(models: index.usable, choose: { model in
                            Task { await create(model) }
                        }, openLibrary: { onRouteSelection(.library) })
                        .disabled(!coordinator.canChange)
                    }
                }
                .frame(width: widths.main, height: geometry.size.height, alignment: .topLeading)
                .clipped()
                if widths.context > 0, let session = coordinator.selected {
                    UsePaneResizeHandle(
                        width: $preferredContextWidth,
                        range: WorkbenchSize.Use.contextMinWidth...widths.maxContext,
                        defaultWidth: WorkbenchSize.Use.contextIdealWidth,
                        edge: .trailing
                    )
                    modelContext(session, index: index)
                        .frame(width: widths.context, height: geometry.size.height, alignment: .topLeading)
                        .background(WorkbenchColor.sidebar)
                        .clipped()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .task(id: "\(isRouteActive):\(appHost.handoffs[.useModel]?.id.uuidString ?? ""):\(appHost.library.snapshot?.models.count ?? 0):\(coordinator.isSending)") {
            guard isRouteActive else { return }
            await coordinator.load()
            await servedTasks.load()
            if !coordinator.isSending { await refreshServers() }
            await consumeHandoff()
            await adoptSelectedLibraryName()
        }
        .onChange(of: controlsPresented, initial: true) { _, value in coordinator.isPresentingPanel = value }
        .onChange(of: coordinator.selected?.id) { _, _ in discardRequestSettingsDraft() }
        .onChange(of: coordinator.selected?.settings) { _, _ in requestSettingsDraft = nil }
        .onChange(of: isRouteActive) { _, active in
            if !active { Task { do { try await coordinator.flushDraft() } catch { coordinator.showError(error) } } }
        }
        .sheet(item: $review) { item in
            SourceReview(document: item.document, sessionID: item.sessionID, server: item.server, coordinator: coordinator)
        }
        .sheet(isPresented: gated($showHistory)) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                HStack { Text("Work sessions").font(WorkbenchTypography.title); Spacer(); Button("Done") { showHistory = false } }
                history(libraryIndex, inSheet: true)
            }.padding(WorkbenchSpacing.md)
                .frame(width: WorkbenchSize.Use.settingsWidth, height: WorkbenchSize.Use.historyHeight)
        }
        .sheet(isPresented: gated($showSettings), onDismiss: discardRequestSettingsDraft) {
            if let session = coordinator.selected {
                UseSettingsSheet(settings: session.settings, draft: requestSettingsBinding(session),
                                 makeDefault: $saveRequestDefaults, coordinator: coordinator) {
                    showSettings = false
                    openServingReview(session, index: libraryIndex)
                }
                .id(session.id)
            }
        }
        .sheet(isPresented: gated($showModelChooserSheet)) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                HStack {
                    Text("New session").font(WorkbenchTypography.cardTitle)
                    Spacer()
                    Button("Cancel") { showModelChooserSheet = false }.keyboardShortcut(.cancelAction)
                }
                UseModelChooser(models: libraryIndex.usable, choose: { model in
                    showModelChooserSheet = false
                    Task { await create(model) }
                }, openLibrary: {
                    showModelChooserSheet = false
                    onRouteSelection(.library)
                })
            }
            .padding(WorkbenchSpacing.lg)
            .frame(minWidth: 520, idealWidth: 600, minHeight: 420, idealHeight: 520)
        }
        .sheet(isPresented: gated($showChatServer)) { chatServerSheet }

    }

    private func header(showHistoryButton: Bool, showSidebarToggle: Bool, showContext: Bool, index: UseLibraryIndex) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack(spacing: WorkbenchSpacing.sm) {
                if showSidebarToggle {
                    Button { sidebarHidden.toggle() } label: { Image(systemName: "sidebar.leading") }
                        .accessibilityLabel(sidebarHidden ? "Show sessions" : "Hide sessions")
                        .help(sidebarHidden ? "Show work sessions" : "Hide work sessions")
                        .accessibilityIdentifier("use-sidebar-toggle")
                } else if showHistoryButton {
                    Button { showHistory = true } label: { Image(systemName: "clock.arrow.circlepath") }
                        .accessibilityLabel("Work sessions").accessibilityIdentifier("use-history")
                }
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        if let session = coordinator.selected {
                            modelSwitcherMenu(session: session, index: index, compactTitle: true)
                            StatusBadge(status: WorkbenchStatus(
                                label: session.mode == .chat ? "Chat" : (index.model(for: session.modelPath)?.item.task?.type.title ?? "Tasks"),
                                tone: .information,
                                isLive: false
                            ))
                        } else {
                            Text("Choose a model")
                                .font(WorkbenchTypography.inspectorTitle)
                                .lineLimit(1)
                        }
                    }
                    if !showContext, let session = coordinator.selected {
                        let modelName = index.displayName(for: session)
                        if !session.title.localizedCaseInsensitiveContains(modelName) {
                            Text(modelName)
                                .font(WorkbenchTypography.secondary)
                                .foregroundStyle(WorkbenchColor.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                Spacer(minLength: WorkbenchSpacing.xs)
                if coordinator.selected != nil { newMenu(index) }
                if coordinator.selected?.mode == .chat {
                    if !showContext {
                        Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                            .accessibilityLabel("Request settings").accessibilityIdentifier("use-settings")
                            .disabled(!coordinator.canChange)
                    }
                    Menu {
                        Button("Export Markdown…") { export(json: false) }
                        Button("Export JSON…") { export(json: true) }
                    } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Export conversation").accessibilityIdentifier("use-export")
                }
                LocalChatButton(compact: coordinator.selected != nil, servers: workflow.servers)
                    .disabled(!coordinator.canChange)
            }
            if !showContext, let session = coordinator.selected, session.mode == .chat {
                connection(session, index: index)
            }
            if let error = coordinator.error {
                HStack(alignment: .top, spacing: WorkbenchSpacing.xs) {
                    Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.warning)
                        .textSelection(.enabled).accessibilityIdentifier("use-error")
                    if coordinator.hasUnsavedChanges { Button("Save again") { Task { await coordinator.retrySave() } } }
                    if !coordinator.hasLoaded { Button("Retry") { Task { await coordinator.load() } } }
                }
            }
        }
        .padding(WorkbenchSpacing.md)
    }
    private func newMenu(_ index: UseLibraryIndex) -> some View {
        Menu {
            if !index.usable.isEmpty {
                Button("Choose model…") { showModelChooserSheet = true }
                Divider()
            }
            ForEach(index.usable, id: \.item.path) { model in
                Button(model.displayName) { Task { await create(model) } }
            }
            if let path = coordinator.selected?.modelPath, let model = index.model(for: path),
               UseMode.modes(for: model).count > 1, coordinator.selected?.mode == .chat {
                Divider()
                Button("New model task") { Task { await create(model, mode: .tasks) } }
            }
            if index.usable.isEmpty { Button("Open Library") { onRouteSelection(.library) } }
        } label: { Label("New", systemImage: "square.and.pencil") }
        .disabled(!coordinator.canChange)
        .accessibilityIdentifier("use-new")
    }
    private func history(_ index: UseLibraryIndex, inSheet: Bool = false) -> some View {
        let term = sessionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredSessions = term.isEmpty ? coordinator.sessions : coordinator.sessions.filter { session in
            session.title.localizedCaseInsensitiveContains(term)
                || index.displayName(for: session).localizedCaseInsensitiveContains(term)
        }
        let showFilter = coordinator.sessions.count > 3 || !term.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            if !inSheet {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Text("Sessions")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.muted)
                    Spacer()
                    Text("\(coordinator.sessions.count)")
                        .font(WorkbenchTypography.metadata)
                        .monospacedDigit()
                        .foregroundStyle(WorkbenchColor.muted)
                }
                .padding(.horizontal, WorkbenchSpacing.md)
                .padding(.top, WorkbenchSpacing.sm)
                .padding(.bottom, WorkbenchSpacing.xs)
            }
            if showFilter {
                HStack(spacing: WorkbenchSpacing.xs) {
                    TextField("Filter sessions", text: $sessionSearch)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    if !sessionSearch.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { sessionSearch = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, WorkbenchSpacing.sm)
                .padding(.bottom, WorkbenchSpacing.xs)
            }
            if !inSheet {
                Divider()
            }
            List(selection: Binding(get: { coordinator.selected?.id }, set: { id in
                guard let id else { return }
                Task {
                    do {
                        try await coordinator.select(id: id)
                        showHistory = false
                        inlineStartError = nil
                        await adoptSelectedLibraryName()
                    } catch { coordinator.showError(error) }
                }
            })) {
                ForEach(filteredSessions) { session in
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        Text(session.title)
                            .font(WorkbenchTypography.emphasis)
                            .lineLimit(2)
                            .truncationMode(.tail)
                        Label(index.displayName(for: session), systemImage: session.mode == .chat ? "bubble.left" : "tray.full")
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tag(session.id)
                    .padding(.vertical, WorkbenchSpacing.xxs)
                    .accessibilityIdentifier("use-session-\(session.id)")
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .disabled(!coordinator.canChange)
            .accessibilityIdentifier("use-session-list")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(inSheet ? Color.clear : WorkbenchColor.sidebar)
    }
    private var emptyState: some View {
        ContentUnavailableView {
            Label("Work with your models", systemImage: "bubble.left.and.bubble.right")
        } description: {
            Text("Choose a ready model to keep a conversation or run a model task.")
        } actions: {
            Button("Open Library") { onRouteSelection(.library) }
        }
    }
    private func connection(_ session: UseSession, index: UseLibraryIndex) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: WorkbenchSpacing.sm) {
                endpointPicker(session)
                refreshServersButton
                if session.endpoint != nil { manageServer(session, index: index) }
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.sm) { endpointPicker(session); refreshServersButton }
                if session.endpoint != nil { manageServer(session, index: index) }
            }
        }
    }
    private func modelContext(_ session: UseSession, index: UseLibraryIndex) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                Text("Model").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                modelSwitcherMenu(session: session, index: index, compactTitle: false)
                endpointPicker(session)
                HStack(spacing: WorkbenchSpacing.sm) {
                    refreshServersButton
                    if session.endpoint != nil { manageServer(session, index: index) }
                }
                Divider()
                Text("Request settings").font(WorkbenchTypography.emphasis)
                UseRequestSettingsEditor(
                    savedSettings: session.settings,
                    draft: requestSettingsBinding(session),
                    makeDefault: $saveRequestDefaults,
                    coordinator: coordinator,
                    onOpenServing: session.endpoint != nil ? { openServingReview(session, index: index) } : nil
                )
                .id(session.id)
                .disabled(!coordinator.canChange)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(WorkbenchSpacing.md)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityIdentifier("use-model-context")
    }

    private func requestSettingsBinding(_ session: UseSession) -> Binding<UseRequestSettingsDraft> {
        Binding(get: { requestSettingsDraft ?? UseRequestSettingsDraft(session.settings) },
                set: { requestSettingsDraft = $0 })
    }

    private func discardRequestSettingsDraft() {
        requestSettingsDraft = nil
        saveRequestDefaults = false
    }

    private var refreshServersButton: some View {
        Button { Task { await refreshServers() } } label: { Image(systemName: "arrow.clockwise") }
            .accessibilityLabel("Refresh servers").accessibilityIdentifier("use-refresh-servers")
            .disabled(coordinator.isSending || refreshingServers)
    }
    private func refreshServers() async {
        guard !refreshingServers else { return }
        refreshingServers = true
        defer { refreshingServers = false }
        await workflow.refreshServers()
    }
    private func endpointPicker(_ session: UseSession) -> some View {
        Picker("Server", selection: Binding(get: { session.endpoint.map { UseConnectionChoice($0).id } ?? "" }, set: { id in
            Task {
                do {
                    try await coordinator.setEndpoint(choices.first(where: { $0.id == id })?.server)
                    inlineStartError = nil
                } catch { coordinator.showError(error) }
            }
        })) {
            Text("Choose a server").tag("")
            ForEach(choices) { choice in
                let current = workflow.servers.contains { $0.sameProcess(as: choice.server) && $0.state == "running" }
                Text(":\(String(choice.server.port ?? 0)) · \(current ? "Running" : "Disconnected")\(choice.server.apiKeySHA256 == nil ? "" : " · API key")\(choice.server.adapterPath == nil ? "" : " · Adapter")").tag(choice.id)
            }
        }.disabled(!coordinator.canChange).accessibilityIdentifier("use-endpoint")
    }
    private func manageServer(_ session: UseSession, index: UseLibraryIndex) -> some View {
        Button(session.endpoint == nil ? "Start server…" : "Manage server…") {
            if session.endpoint == nil, let model = index.model(for: session.modelPath) {
                openChatServer(model, sessionID: session.id)
            } else {
                openServingReview(session, index: index)
            }
        }.disabled(coordinator.isSending || chatServerBusy).accessibilityIdentifier("use-manage-server")
    }
    private func openServingReview(_ session: UseSession, index: UseLibraryIndex) {
        appHost.selectedModelPath = session.modelPath
        if let model = index.model(for: session.modelPath) { appHost.modelWorkflow.prepareServe(model: model) }
        appHost.handoffs.send(UseServerReviewRequest(sessionID: session.id, modelPath: session.modelPath), as: .returnToUse)
        onRouteSelection(.run)
    }
    private func openChatServer(_ model: LibraryModel, sessionID: UUID) {
        chatServerSessionID = sessionID
        chatServerError = nil
        chatServerHold = nil
        chatServerRoleModel = nil
        switch UseChatServerSetup.review(model: model, appHost: appHost) {
        case .review(let review):
            chatServerReview = review
            showChatServer = true
        case .chooseRole(let model):
            chatServerReview = nil
            chatServerRoleModel = model
            showChatServer = true
        case .portRejected(let message):
            chatServerReview = nil
            chatServerError = message
            showChatServer = true
        case .noModel:
            break
        }
    }
    private var chatServerSheet: some View {
        let name = chatServerReview?.model?.displayName ?? chatServerRoleModel?.displayName
            ?? coordinator.selected.map { libraryIndex.displayName(for: $0) } ?? "This model"
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Start \(name)").font(WorkbenchTypography.cardTitle)
            if chatServerReview == nil, let roleModel = chatServerRoleModel {
                Text("Choose the chat role this model serves.").fixedSize(horizontal: false, vertical: true)
                ForEach(UseChatServerSetup.roleChoices(for: roleModel, appHost: appHost)) { choice in
                    Button {
                        switch UseChatServerSetup.review(model: roleModel, role: choice.role, appHost: appHost) {
                        case .review(let review): chatServerReview = review; chatServerError = nil
                        case .portRejected(let message): chatServerError = message
                        case .chooseRole, .noModel: break
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                            Text("\(choice.role.title) · :\(String(choice.port))")
                            if let replaced = choice.replacesName {
                                Text("Replaces \(replaced)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.disabled(chatServerBusy).accessibilityIdentifier("use-role-\(choice.role.rawValue)")
                }
            }
            if let review = chatServerReview {
                Text(review.swapTo != nil
                    ? "Replace \(review.slot.map { UseChatServerSetup.modelName(for: $0, appHost: appHost) } ?? "the current model") on 127.0.0.1:\(review.port) with \(name). The endpoint keeps its role and settings."
                    : review.slot == nil
                    ? "This chat stays open. The server listens on 127.0.0.1:\(review.port), loads on the first message, and releases the weights afterward."
                    : "Start the saved server on 127.0.0.1:\(review.port) with its current settings.")
                    .fixedSize(horizontal: false, vertical: true)
                if review.unverified {
                    InlineMessage(kind: .warning, text: "This model has not passed verification. Confirm only if you intend to serve it unverified.")
                }
                if let warning = review.memoryWarning {
                    InlineMessage(kind: .warning, text: warning)
                }
            }
            if let chatServerError { InlineMessage(kind: .error, text: chatServerError) }
            if let hold = chatServerHold {
                InlineMessage(kind: .warning, text: "Fleet memory: \(hold). Start anyway?")
            }
            if chatServerBusy { ProgressView("Starting server…").controlSize(.small) }
            HStack {
                if chatServerReview != nil && chatServerRoleModel != nil {
                    Button("Back") {
                        chatServerReview = nil
                        chatServerError = nil
                        chatServerHold = nil
                    }.disabled(chatServerBusy)
                }
                Button(chatServerBusy ? "Close" : "Cancel") { showChatServer = false }.keyboardShortcut(.cancelAction)
                Spacer()
                if let session = coordinator.selected, session.id == chatServerSessionID {
                    Button("More settings…") {
                        showChatServer = false
                        openServingReview(session, index: libraryIndex)
                    }.disabled(chatServerBusy)
                }
                if let review = chatServerReview, let sessionID = chatServerSessionID {
                    Button(chatServerHold == nil ? (review.swapTo != nil ? (review.unverified ? "Change to unverified model" : "Change model") : review.unverified ? "Start unverified server" : "Start server") : "Start anyway") {
                        let overrideMemory = chatServerHold != nil
                        Task { await confirmChatServer(review, sessionID: sessionID, overrideMemory: overrideMemory) }
                    }.buttonStyle(.workbenchPrimary).disabled(chatServerBusy || appHost.endpoint.isChanging)
                }
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(width: 460)
        .accessibilityIdentifier("use-start-server")
    }
    private func startAndChat(_ model: LibraryModel, sessionID: UUID) async {
        guard !startingChatInline, !chatServerBusy else { return }
        inlineStartError = nil
        switch UseChatServerSetup.inlineDirectReview(model: model, appHost: appHost) {
        case .ready(let review):
            startingChatInline = true
            defer { startingChatInline = false }
            let outcome = await confirmAndBindChatServer(review, sessionID: sessionID, overrideMemory: false)
            switch outcome {
            case .completed:
                inlineStartError = nil
            case .memoryHold(let summary):
                chatServerSessionID = sessionID
                chatServerReview = review
                chatServerRoleModel = nil
                chatServerError = nil
                chatServerHold = summary
                showChatServer = true
            case .refused(let message):
                inlineStartError = message
            }
        case .requiresSheet:
            openChatServer(model, sessionID: sessionID)
        }
    }

    private enum InlineStartOutcome: Equatable {
        case completed
        case memoryHold(String)
        case refused(String)
    }

    private func confirmAndBindChatServer(_ review: EndpointChangeReview, sessionID: UUID, overrideMemory: Bool) async -> InlineStartOutcome {
        let result = await EndpointChanges(appHost: appHost).confirm(review, overrideMemory: overrideMemory)
        if result == .completed { await workflow.refreshServers() }
        switch result {
        case .memoryHold(let summary):
            return .memoryHold(summary)
        case .refused(let message):
            return .refused(message)
        case .completed:
            guard let session = coordinator.selected, session.id == sessionID else { return .completed }
            let candidates = workflow.servers.filter { UseChatClient.matches($0, modelPath: session.modelPath) && UseChatClient.supports($0) }
            let startedServer = candidates.first(where: {
                $0.port == review.port && $0.matchesUnadaptedModel(review.swapTo?.item.path ?? review.slot?.modelPath ?? session.modelPath)
                    && $0.apiKeySHA256 == review.slot?.apiKeySHA256 && ($0.jit == true) == review.loadOnRequest
            })
            guard workflow.serversError == nil, let server = startedServer else {
                return .refused(workflow.serversError ?? "Serving did not report a running Chat connection for this endpoint. Check its status in Serving.")
            }
            do { try await coordinator.setEndpoint(server, forSessionID: sessionID) }
            catch { return .refused(AppHost.render(error)) }
            return .completed
        }
    }

    private func confirmChatServer(_ review: EndpointChangeReview, sessionID: UUID, overrideMemory: Bool) async {
        guard !chatServerBusy, showChatServer, let session = coordinator.selected, session.id == sessionID else { return }
        chatServerBusy = true
        defer { chatServerBusy = false }
        chatServerError = nil
        chatServerHold = nil
        let outcome = await confirmAndBindChatServer(review, sessionID: sessionID, overrideMemory: overrideMemory)
        guard showChatServer, coordinator.selected?.id == sessionID else { return }
        switch outcome {
        case .memoryHold(let summary):
            chatServerHold = summary
        case .refused(let message):
            chatServerError = message
            updateChatServerReview(modelPath: session.modelPath)
        case .completed:
            inlineStartError = nil
            showChatServer = false
        }
    }
    private func updateChatServerReview(modelPath: String) {
        chatServerReview = nil
        chatServerRoleModel = nil
        guard let model = libraryIndex.model(for: modelPath) else { return }
        switch UseChatServerSetup.review(model: model, appHost: appHost) {
        case .review(let review): chatServerReview = review
        case .chooseRole(let model): chatServerRoleModel = model
        case .portRejected, .noModel: break
        }
    }
    private func chat(_ session: UseSession, index: UseLibraryIndex) -> some View {
        VStack(spacing: 0) {
            if session.turns.isEmpty {
                Spacer(minLength: 0)
            } else {
                transcript(session, modelName: index.displayName(for: session))
            }
            composer(session, index: index)
            if session.turns.isEmpty {
                Spacer(minLength: 0)
            }
        }
    }
    private func transcript(_ session: UseSession, modelName: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: WorkbenchSpacing.xl) {
                    ForEach(session.turns) { turn in
                        let isLast = session.turns.last?.id == turn.id
                        if turn.state == .sending {
                            UseStreamingTurnRow(
                                baseTurn: turn,
                                stream: coordinator.stream,
                                modelName: modelName,
                                isLast: isLast,
                                canRetry: coordinator.canChange
                            ) { coordinator.retryLastTurn() }
                        } else {
                            UseTurnView(
                                turn: turn,
                                modelName: modelName,
                                isLast: isLast,
                                canRetry: coordinator.canChange
                            ) { coordinator.retryLastTurn() }
                        }
                    }
                    Color.clear.frame(height: WorkbenchSpacing.hairline).id("use-tail")
                }
                .frame(maxWidth: WorkbenchSize.Use.readingWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(WorkbenchSpacing.md)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: session.id) { _, _ in proxy.scrollTo("use-tail", anchor: .bottom) }
            .accessibilityIdentifier("use-transcript")
        }
    }
    private func composer(_ session: UseSession, index: UseLibraryIndex) -> some View {
        let selected = index.model(for: session.modelPath)
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if let source = session.draftSource {
                SourceReferenceView(source: source, server: session.endpoint, detach: {
                    Task {
                        do { try await coordinator.setSource(nil, sessionID: session.id) }
                        catch { coordinator.showError(error) }
                    }
                })
            }
            if !session.draftImages.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        ForEach(session.draftImages) { image in
                            HStack(spacing: WorkbenchSpacing.xs) {
                                Label(image.name, systemImage: "photo").lineLimit(1)
                                Button { Task { await coordinator.removeImage(image) } } label: { Image(systemName: "xmark.circle.fill") }
                                    .accessibilityLabel("Remove " + image.name)
                            }.font(WorkbenchTypography.secondary)
                        }
                    }
                }.disabled(!coordinator.canChange)
            }
            UseComposerEditorView(
                composer: coordinator.composer,
                messageFocused: $messageFocused,
                isDisabled: coordinator.isSending || coordinator.isChanging,
                isSending: coordinator.isSending
            ) { coordinator.updateDraft($0) }
            if let startError = inlineStartError {
                HStack(spacing: WorkbenchSpacing.xs) {
                    InlineMessage(kind: .error, text: startError)
                    Button("Dismiss") { inlineStartError = nil }
                        .controlSize(.small)
                }
                .accessibilityIdentifier("use-start-error")
            } else if let reason = sendBlockReason(session, index: index) {
                Text(reason).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("use-send-reason")
            }
            actionRow(session, index: index, hasModel: selected != nil)
        }
        .padding(WorkbenchSpacing.sm)
        .background(WorkbenchColor.surface, in: RoundedRectangle(cornerRadius: WorkbenchRadius.surface))
        .overlay {
            RoundedRectangle(cornerRadius: WorkbenchRadius.surface)
                .strokeBorder(messageFocused ? WorkbenchColor.action : WorkbenchColor.hairline)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: WorkbenchSize.Use.readingWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(WorkbenchSpacing.md)
    }
    private func actionRow(_ session: UseSession, index: UseLibraryIndex, hasModel: Bool) -> some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            let hasLiveEndpoint = session.endpoint.map(endpointIsLive) ?? false
            if !hasModel {
                HStack(spacing: WorkbenchSpacing.xs) {
                    modelSwitcherMenu(session: session, index: index, overrideTitle: "Choose model…")
                    Button("Find model in Library") { onRouteSelection(.library) }
                }
            } else if session.endpoint == nil || !hasLiveEndpoint {
                HStack(spacing: WorkbenchSpacing.xs) {
                    if let model = index.model(for: session.modelPath) {
                        Button {
                            Task { await startAndChat(model, sessionID: session.id) }
                        } label: {
                            if startingChatInline {
                                HStack(spacing: WorkbenchSpacing.xxs) {
                                    ProgressView().controlSize(.small)
                                    Text("Starting server…")
                                }
                            } else {
                                Text("Start & Chat")
                            }
                        }
                        .buttonStyle(.workbenchPrimary)
                        .disabled(coordinator.isSending || chatServerBusy || startingChatInline || appHost.endpoint.isChanging)
                        .accessibilityIdentifier("use-start-and-chat")
                    }
                    manageServer(session, index: index)
                    modelSwitcherMenu(session: session, index: index, overrideTitle: "Switch model…")
                }
            } else if UseChatClient.supportsImages(session.endpoint) {
                Button { chooseImage() } label: { Label("Image", systemImage: "photo.badge.plus") }
                    .disabled(!coordinator.canChange || session.draftImages.count >= 4)
                    .accessibilityIdentifier("use-add-image")
            }
            if hasModel, hasLiveEndpoint, let server = session.endpoint {
                Button { chooseSource(session.id, server: server) } label: {
                    Label(session.draftSource == nil ? "Text or PDF" : "Replace text", systemImage: "doc.plaintext")
                }
                .disabled(!coordinator.canChange || controlsPresented)
                .help("Review lines from a text, Markdown or PDF file")
                .accessibilityIdentifier("use-add-text")
            }
            Spacer(minLength: 0)
            if coordinator.isSending {
                Button {
                    coordinator.stop()
                } label: { Label("Stop waiting", systemImage: "stop.fill") }
                    .accessibilityIdentifier("use-stop")
            } else {
                Button {
                    coordinator.send()
                } label: { Label("Send", systemImage: "arrow.up") }
                .buttonStyle(.workbenchPrimary)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Send message (⌘Return)")
                .disabled(!isRouteActive || !coordinator.canSend || !hasModel || workflow.serversError != nil || !hasLiveEndpoint)
                .accessibilityIdentifier("use-send")
            }
        }
    }
    @ViewBuilder
    private func tasks(_ session: UseSession, index: UseLibraryIndex) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                if let model = index.model(for: session.modelPath) {
                    if UseMode.modes(for: model).count > 1 {
                        Button("New chat with this model") { Task { await create(model, mode: .chat) } }
                    }
                    TaskDestinationPanel(appHost: appHost, model: model,
                        initialOrigin: session.endpoint.flatMap { try? ServedTaskOrigin(server: $0) },
                        onEngineSetup: { onRouteSelection(.health) },
                        onDestinationChange: { try await coordinator.setEndpoint($0?.server) },
                        wideLayout: true)
                        .id(session.id)
                } else {
                    Text("This model is unavailable. Recorded jobs and their verified artifacts remain inspectable.")
                        .font(WorkbenchTypography.body)
                    if let endpoint = session.endpoint {
                        if let origin = try? ServedTaskOrigin(server: endpoint), let tasks = servedTasks.coordinator(for: origin) {
                            UseTaskHistory(coordinator: tasks, modelPath: session.modelPath)
                        }
                    } else { UseTaskHistory(coordinator: appHost.inferenceTasks, modelPath: session.modelPath) }
                }
            }.padding(WorkbenchSpacing.md)
        }
    }
    private func create(_ model: LibraryModel, mode: UseMode? = nil) async {
        do {
            let mode = mode ?? UseMode.modes(for: model).first ?? .tasks
            let servers = workflow.servers.filter { server in
                guard UseChatClient.matches(server, modelPath: model.item.path) else { return false }
                return mode == .chat ? UseChatClient.supports(server) : (try? ServedTaskOrigin(server: server)) != nil
            }
            try await coordinator.create(modelPath: model.item.path, modelName: model.displayName, mode: mode,
                                         endpoint: servers.count == 1 ? servers.first : nil)
        } catch { coordinator.showError(error) }
    }

    private func switchToModel(_ model: LibraryModel) async {
        let preferredMode = coordinator.selected?.mode
        let available = UseMode.modes(for: model)
        let mode = (preferredMode.flatMap { available.contains($0) ? $0 : nil }) ?? available.first ?? .tasks
        let servers = workflow.servers.filter { server in
            guard UseChatClient.matches(server, modelPath: model.item.path) else { return false }
            return mode == .chat ? UseChatClient.supports(server) : (try? ServedTaskOrigin(server: server)) != nil
        }
        let chosen = servers.first(where: { $0.state == "running" }) ?? (servers.count == 1 ? servers.first : nil)
        do {
            try await coordinator.switchModel(to: model, mode: mode, endpoint: chosen)
            inlineStartError = nil
        } catch { coordinator.showError(error) }
    }

    private func modelSwitcherMenu(session: UseSession, index: UseLibraryIndex, compactTitle: Bool = false, overrideTitle: String? = nil) -> some View {
        let title = overrideTitle ?? (compactTitle ? session.title : index.displayName(for: session))
        let runningPairs: [(model: LibraryModel, port: Int?)] = index.usable.compactMap { model in
            let running = workflow.servers.first {
                $0.state == "running" && UseChatClient.supports($0) && UseChatClient.matches($0, modelPath: model.item.path)
            }
            return running.map { (model, $0.port) }
        }
        let runningPaths = Set(runningPairs.map { $0.model.item.path })
        let otherModels = index.usable.filter { !runningPaths.contains($0.item.path) }
        return Menu {
            if !runningPairs.isEmpty {
                Section("Running servers") {
                    ForEach(runningPairs, id: \.model.item.path) { pair in
                        Button {
                            Task { await switchToModel(pair.model) }
                        } label: {
                            let suffix = pair.port.map { " · :\($0)" } ?? ""
                            let active = Quarantine.resolve(pair.model.item.path) == Quarantine.resolve(session.modelPath)
                            Label("\(pair.model.displayName)\(suffix)", systemImage: active ? "checkmark.circle.fill" : "bolt.circle.fill")
                        }
                    }
                }
            }
            if !otherModels.isEmpty {
                Section("Ready models") {
                    ForEach(otherModels, id: \.item.path) { model in
                        Button {
                            Task { await switchToModel(model) }
                        } label: {
                            if Quarantine.resolve(model.item.path) == Quarantine.resolve(session.modelPath) {
                                Label(model.displayName, systemImage: "checkmark")
                            } else {
                                Text(model.displayName)
                            }
                        }
                    }
                }
            }
            Divider()
            Button("Browse all models…") { showModelChooserSheet = true }
            if index.usable.isEmpty {
                Button("Open Library") { onRouteSelection(.library) }
            }
        } label: {
            if overrideTitle != nil {
                Label(title, systemImage: "arrow.triangle.2.circlepath")
            } else {
                HStack(spacing: WorkbenchSpacing.xxs) {
                    Text(title)
                        .font(compactTitle ? WorkbenchTypography.inspectorTitle : WorkbenchTypography.emphasis)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
            }
        }
        .disabled(!coordinator.canChange)
        .help("Switch the active model")
        .accessibilityIdentifier(overrideTitle != nil ? "use-switch-model" : "use-model-switcher")
    }
    private func consumeHandoff() async {
        guard let request = appHost.handoffs[.useModel], coordinator.hasLoaded, appHost.library.snapshot != nil else { return }
        guard let model = libraryIndex.model(for: request.modelPath) else {
            coordinator.showError(UseSessionError.modelUnavailable)
            appHost.handoffs.finish(request, as: .useModel)
            return
        }
        do {
            if coordinator.sessions.contains(where: { Quarantine.resolve($0.modelPath) == Quarantine.resolve(model.item.path) }) || request.server != nil {
                try await coordinator.open(model: model, server: request.server)
            } else { await create(model) }
            appHost.handoffs.finish(request, as: .useModel)
        } catch { coordinator.showError(error) }
    }
    private func gated(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { isRouteActive && binding.wrappedValue }, set: { binding.wrappedValue = $0 })
    }
    private func chooseSource(_ id: UUID, server: ServerInfo) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["txt", "md", "markdown", "pdf"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.resolvesAliases = false
        filePanelPresented = true
        panel.begin { response in
            Task {
                defer { filePanelPresented = false }
                guard response == .OK, let url = panel.url else { return }
                do {
                    let document = try await LocalTextDocument.open(url)
                    guard isRouteActive, coordinator.selected?.id == id,
                          coordinator.selected?.endpoint.map(LocalTextSource.identity) == LocalTextSource.identity(server) else {
                        throw LocalTextError.destination
                    }
                    review = Review(document: document, sessionID: id, server: server)
                } catch { coordinator.showError(error) }
            }
        }
    }
    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        filePanelPresented = true
        panel.begin { response in
            filePanelPresented = false
            if response == .OK, let url = panel.url { Task { await coordinator.addImage(url) } }
        }
    }
    private func export(json: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = json ? [.json] : [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "conversation." + (json ? "json" : "md")
        filePanelPresented = true
        panel.begin { response in
            filePanelPresented = false
            if response == .OK, let url = panel.url {
                Task { do { try await coordinator.export(to: url, json: json) } catch { coordinator.showError(error) } }
            }
        }
    }
}

struct UseLibraryIndex {
    let usable: [LibraryModel]
    private let byPath: [String: LibraryModel]

    init(_ models: [LibraryModel]) {
        var usable: [LibraryModel] = []
        var byPath: [String: LibraryModel] = [:]
        usable.reserveCapacity(models.count)
        byPath.reserveCapacity(models.count)
        for model in models where !UseMode.modes(for: model).isEmpty {
            usable.append(model)
            let key = HFRepoID.serveIdentity(for: model.item.path)
            if byPath[key] == nil { byPath[key] = model }
        }
        self.usable = usable
        self.byPath = byPath
    }

    func model(for path: String) -> LibraryModel? {
        byPath[HFRepoID.serveIdentity(for: path)]
    }

    func displayName(for session: UseSession) -> String {
        model(for: session.modelPath)?.displayName ?? session.modelName
    }
}

@MainActor
private final class UseLibraryIndexCache {
    private struct SnapshotKey: Equatable {
        let generatedAt: Date?
        let modelPaths: [String]
    }

    private var hasCached = false
    private var lastKey: SnapshotKey?
    private var cachedIndex = UseLibraryIndex([])

    func index(for snapshot: LibrarySnapshot?) -> UseLibraryIndex {
        let key = snapshot.map { SnapshotKey(generatedAt: $0.generatedAt, modelPaths: $0.models.map(\.item.path)) }
        if hasCached, lastKey == key {
            return cachedIndex
        }
        let built = UseLibraryIndex(snapshot?.models ?? [])
        hasCached = true
        lastKey = key
        cachedIndex = built
        return built
    }
}

private struct UseComposerEditorView: View {
    @ObservedObject var composer: UseWorkspaceCoordinator.ComposerState
    var messageFocused: FocusState<Bool>.Binding
    let isDisabled: Bool
    let isSending: Bool
    let onUpdate: (String) -> Void

    var body: some View {
        TextEditor(text: Binding(get: { composer.text }, set: { onUpdate($0) }))
            .font(WorkbenchTypography.body)
            .scrollContentBackground(.hidden)
            .frame(minHeight: WorkbenchSize.Use.composerMinimum, maxHeight: 180)
            .fixedSize(horizontal: false, vertical: true)
            .focused(messageFocused)
            .overlay(alignment: .topLeading) {
                if composer.text.isEmpty && !isSending {
                    Text("Write a message…")
                        .font(WorkbenchTypography.body)
                        .foregroundStyle(WorkbenchColor.muted)
                        .padding(.horizontal, WorkbenchSpacing.xxs)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("Message").accessibilityIdentifier("use-message")
            .disabled(isDisabled)
    }
}

private struct UseStreamingTurnRow: View {
    let baseTurn: UseTurn
    @ObservedObject var stream: UseWorkspaceCoordinator.StreamState
    let modelName: String
    let isLast: Bool
    let canRetry: Bool
    let onRetry: () -> Void

    var body: some View {
        var turn = baseTurn
        if stream.turnID == baseTurn.id {
            turn.answer = stream.answer
            turn.reasoning = stream.reasoning
        }
        return UseTurnView(
            turn: turn,
            modelName: modelName,
            isLast: isLast,
            canRetry: canRetry,
            onRetry: onRetry
        )
    }
}

/// Reviews an existing Chat endpoint or a new load-on-request server.
enum UseChatServerSetup {
    @MainActor
    static func review(model: LibraryModel, appHost: AppHost) -> EndpointChanges.AddOutcome {
        let changes = EndpointChanges(appHost: appHost)
        let saved = appHost.endpoint.fleet.slots.filter { ServedModelsSelection.matches($0, model: model) }
        if !saved.isEmpty {
            let matching = saved.filter { !$0.isTrainedAdapter && $0.modelPath == model.item.path }
            guard matching.count == 1, let slot = matching.first else {
                return .portRejected("Open More settings to choose a saved endpoint for this model.")
            }
            return .review(changes.review(slot: slot, remove: false))
        }
        return .chooseRole(model)
    }

    /// Returns an immediate inline start review only when there is a single unblocked saved endpoint
    /// without verification or memory warnings; role choices, conflicts, and warnings stay in `chatServerSheet`.
    enum InlineDirectReview {
        case ready(EndpointChangeReview)
        case requiresSheet
    }

    @MainActor
    static func inlineDirectReview(model: LibraryModel, appHost: AppHost) -> InlineDirectReview {
        guard case .review(let review) = review(model: model, appHost: appHost),
              !review.unverified,
              review.memoryWarning == nil,
              review.swapTo == nil else {
            return .requiresSheet
        }
        return .ready(review)
    }

    struct RoleChoice: Identifiable {
        let role: ServingRole
        let port: Int
        /// Display name of the model a taken role's endpoint would stop serving.
        let replacesName: String?
        var id: ServingRole { role }
    }

    /// One choice per chat role, on the role's endpoint port.
    @MainActor
    static func roleChoices(for model: LibraryModel, appHost: AppHost) -> [RoleChoice] {
        let fleet = appHost.endpoint.fleet
        return ServingRole.allCases.filter { $0.isChat && ServingRolesPresentation.accepts($0, model) }.map { role in
            RoleChoice(role: role, port: fleet.port(for: role),
                       replacesName: fleet.slot(for: role).map { modelName(for: $0, appHost: appHost) })
        }
    }

    /// Library display name of the model an endpoint serves.
    @MainActor
    static func modelName(for slot: EndpointSlot, appHost: AppHost) -> String {
        let models = appHost.library.snapshot?.models ?? []
        return models.first { $0.item.path == slot.modelPath || $0.outputPaths.contains(slot.modelPath) }?.displayName
            ?? URL(fileURLWithPath: slot.modelPath).lastPathComponent
    }

    /// Reviews the model on a free role's port, or swaps it into a taken role's endpoint.
    @MainActor
    static func review(model: LibraryModel, role: ServingRole, appHost: AppHost) -> EndpointChanges.AddOutcome {
        let changes = EndpointChanges(appHost: appHost)
        if let slot = appHost.endpoint.fleet.slot(for: role) {
            return .review(changes.reviewSwap(slot: slot, to: model))
        }
        if let existing = appHost.endpoint.fleet.slots.first(where: { $0.role == nil && ServedModelsSelection.matches($0, model: model) }) {
            return .review(EndpointChangeReview(model: model, slot: existing, port: existing.port, role: role,
                                                loadOnRequest: existing.usesJIT, keepLoaded: false, requireKey: false,
                                                memoryWarning: nil, unverified: !appHost.isModelVerified(model.item.path), remove: false))
        }
        let reserved = appHost.endpoint.fleet.frontDoor.map { Set([$0.port]) } ?? []
        let preferred = appHost.endpoint.fleet.port(for: role)
        guard ServeView.isUsablePort(preferred, slots: appHost.endpoint.fleet.slots, servers: changes.occupiedServers, reservedPorts: reserved) else {
            return .portRejected("Port \(preferred) is in use. Open More settings to choose a port.")
        }
        return changes.reviewAdd(model: model, portText: "", suggestedPort: preferred, role: role,
                                 loadOnRequest: true, keepLoaded: false, requireKey: false)
    }
}

private struct UseModelChooser: View {
    let models: [LibraryModel]
    let choose: (LibraryModel) -> Void
    let openLibrary: () -> Void
    @State private var query = ""

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let choices = term.isEmpty ? models : models.filter {
            $0.displayName.localizedCaseInsensitiveContains(term) || $0.item.path.localizedCaseInsensitiveContains(term)
        }
        VStack(spacing: WorkbenchSpacing.md) {
            HStack {
                TextField("Find a ready model", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("use-model-search")
                    .onSubmit { if choices.count == 1, let only = choices.first { choose(only) } }
                Button("Open Library", action: openLibrary)
            }
            if choices.isEmpty {
                ContentUnavailableView {
                    Label("No matching models", systemImage: "magnifyingglass")
                } actions: {
                    Button("Clear search") { query = "" }
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(choices, id: \.item.path) { model in
                            Button { choose(model) } label: {
                                HStack(spacing: WorkbenchSpacing.md) {
                                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                                        Text(model.displayName).font(WorkbenchTypography.emphasis)
                                        Text(model.item.path).font(WorkbenchTypography.metadata)
                                            .foregroundStyle(WorkbenchColor.muted).truncationMode(.middle)
                                    }
                                    .lineLimit(1)
                                    Spacer()
                                    Text(UseMode.modes(for: model).first?.title ?? "Use")
                                    Image(systemName: "chevron.right").foregroundStyle(WorkbenchColor.muted)
                                }
                                .padding(.vertical, WorkbenchSpacing.sm)
                                .padding(.horizontal, WorkbenchSpacing.xs)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(model.item.path)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(WorkbenchSpacing.md)
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct UsePaneResizeHandle: View {
    enum Edge {
        case leading
        case trailing
    }

    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let defaultWidth: CGFloat
    let edge: Edge

    @State private var dragStartWidth: CGFloat?
    @State private var isHovering = false

    private var isActive: Bool {
        isHovering || dragStartWidth != nil
    }

    var body: some View {
        Rectangle()
            .fill(isActive ? WorkbenchColor.accent : WorkbenchColor.hairline)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let baseline = dragStartWidth ?? min(max(width, range.lowerBound), range.upperBound)
                        if dragStartWidth == nil {
                            dragStartWidth = baseline
                        }
                        let delta = edge == .leading ? value.translation.width : -value.translation.width
                        width = min(max(baseline + delta, range.lowerBound), range.upperBound)
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                    }
            )
            .onTapGesture(count: 2) {
                width = min(max(defaultWidth, range.lowerBound), range.upperBound)
            }
            .onHover { hovering in
                guard hovering != isHovering else { return }
                isHovering = hovering
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .onDisappear {
                if isHovering {
                    isHovering = false
                    NSCursor.pop()
                }
            }
    }
}

/// Column visibility and deterministic sizing policy for `UseWorkspaceView`.
enum UseWorkspaceLayout {
    struct Columns: Equatable {
        let showHistory: Bool
        let showContext: Bool
        let showHistoryButton: Bool
    }

    struct ColumnWidths: Equatable {
        let history: CGFloat
        let main: CGFloat
        let context: CGFloat
        let maxHistory: CGFloat
        let maxContext: CGFloat
        let dividerWidth: CGFloat
    }

    static func columns(forWidth width: CGFloat, mode: UseMode?, hasSessions: Bool = true) -> Columns {
        let wide = width >= WorkbenchSize.Use.historyBreakpoint
        let showContext = width >= WorkbenchSize.Use.historyBreakpoint + 280 && mode == .chat
        return Columns(showHistory: wide && hasSessions, showContext: showContext, showHistoryButton: !wide && hasSessions)
    }

    static func resolveWidths(
        availableWidth: CGFloat,
        columns: Columns,
        sidebarHidden: Bool,
        preferredHistory: CGFloat,
        preferredContext: CGFloat,
        dividerThickness: CGFloat = 1
    ) -> ColumnWidths {
        let showHistory = columns.showHistory && !sidebarHidden
        let showContext = columns.showContext
        let dividerTotal = (showHistory ? dividerThickness : 0) + (showContext ? dividerThickness : 0)
        let usable = max(0, availableWidth - dividerTotal)
        let minMain = WorkbenchSize.Use.taskComposerMinWidth

        var historyWidth = showHistory
            ? min(max(preferredHistory, WorkbenchSize.Use.historyMinWidth), WorkbenchSize.Use.historyMaxWidth)
            : 0
        var contextWidth = showContext
            ? min(max(preferredContext, WorkbenchSize.Use.contextMinWidth), WorkbenchSize.Use.contextMaxWidth)
            : 0

        var deficit = (historyWidth + contextWidth + minMain) - usable
        if deficit > 0, showContext {
            let shrink = min(deficit, contextWidth - WorkbenchSize.Use.contextMinWidth)
            contextWidth -= shrink
            deficit -= shrink
        }
        if deficit > 0, showHistory {
            let shrink = min(deficit, historyWidth - WorkbenchSize.Use.historyMinWidth)
            historyWidth -= shrink
            deficit -= shrink
        }

        let maxHistory = showHistory
            ? max(WorkbenchSize.Use.historyMinWidth, min(WorkbenchSize.Use.historyMaxWidth, usable - minMain - contextWidth))
            : 0
        let maxContext = showContext
            ? max(WorkbenchSize.Use.contextMinWidth, min(WorkbenchSize.Use.contextMaxWidth, usable - minMain - historyWidth))
            : 0
        let mainWidth = max(0, usable - historyWidth - contextWidth)

        return ColumnWidths(
            history: historyWidth,
            main: mainWidth,
            context: contextWidth,
            maxHistory: maxHistory,
            maxContext: maxContext,
            dividerWidth: dividerTotal
        )
    }
}
