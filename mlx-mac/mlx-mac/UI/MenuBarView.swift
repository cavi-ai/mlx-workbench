import AppKit
import SwiftUI

// MARK: - MenuBarView
//
// Cached local serving observations and the same rows and actions as Run.

enum MenuBarStatusTone: Equatable {
    case healthy
    case active
    case warning
    case attention
    case idle

    var color: Color {
        switch self {
        case .healthy: WorkbenchColor.success
        case .active, .warning: WorkbenchColor.warning
        case .attention: WorkbenchColor.failure
        case .idle: WorkbenchColor.muted
        }
    }

    var isPulsing: Bool { self == .active }
}

struct MenuBarView: View {
    let appHost: AppHost
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var endpoint: EndpointSupervisor
    @ObservedObject private var comparison: ComparisonCoordinator
    @ObservedObject private var servedTasks: ServedTaskSessions
    @ObservedObject private var useWorkspace: UseWorkspaceCoordinator
    @ObservedObject private var inventory: ServingInventoryCoordinator
    @ObservedObject private var tailnet: TailnetSharingCoordinator
    @ObservedObject private var frontDoor: FrontDoorCoordinator
    @ObservedObject private var resources: SystemResourceMonitor
    @AppStorage(AppRoute.selectionStorageKey) private var selectedRouteID = AppRoute.library.rawValue
    @State private var showsOtherServers = true
    @State private var copiedKey: String?

    init(appHost: AppHost) {
        self.appHost = appHost
        _servedTasks = ObservedObject(wrappedValue: appHost.servedTasks)
        _useWorkspace = ObservedObject(wrappedValue: appHost.useWorkspace)
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _comparison = ObservedObject(wrappedValue: appHost.comparison)
        _inventory = ObservedObject(wrappedValue: appHost.servingInventory)
        _tailnet = ObservedObject(wrappedValue: appHost.tailnetSharing)
        _frontDoor = ObservedObject(wrappedValue: appHost.frontDoor)
        _resources = ObservedObject(wrappedValue: appHost.resources)
    }

    var body: some View {
        let models = appHost.librarySnapshot?.models ?? []
        let rows = ServingWorkspacePresentation.rows(ServingRows.build(slots: endpoint.fleet.slots, snapshot: inventory.snapshot), includeAvailable: false)
        let sections = MenuBarPresentation.sections(slots: endpoint.fleet.slots, rows: rows)
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            headerSection()
            workbenchAPIRow()
            rolesSection(sections.roles, models: models)
            tailscaleRow()
            reviewOrErrorSection()
            otherServersSection(sections.others, models: models)
            footerDock()
        }
        .padding(WorkbenchSpacing.md)
        .frame(width: WorkbenchSize.MenuBar.width, alignment: .leading)
        .workbenchCanvas()
        .task {
            if appHost.liveServicesStarted { await inventory.refresh(refreshHosts: true) }
        }
        .onDisappear { inventory.cancelReview(surface: .menuBar) }
    }

    private func copy(_ value: String, key: String) {
        ServedModelsSelection.copy(value)
        copiedKey = key
        Task {
            try? await Task.sleep(for: .milliseconds(1500))
            if copiedKey == key { copiedKey = nil }
        }
    }

    // MARK: - Header & Memory

    @ViewBuilder
    private func headerSection() -> some View {
        let fleetTone = MenuBarPresentation.fleetTone(slots: endpoint.fleet.slots, states: endpoint.slotStates)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(spacing: WorkbenchSpacing.sm) {
                Image(systemName: "cpu")
                    .font(WorkbenchTypography.emphasis)
                    .foregroundStyle(WorkbenchColor.accent)
                    .frame(width: WorkbenchSize.MenuBar.iconChip, height: WorkbenchSize.MenuBar.iconChip)
                    .background(WorkbenchColor.accent.opacity(.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                    Text("MLX Workbench")
                        .font(WorkbenchTypography.cardTitle)
                        .foregroundStyle(WorkbenchColor.ink)
                    HStack(spacing: WorkbenchSpacing.xxs) {
                        Circle()
                            .fill(fleetTone.color)
                            .frame(width: WorkbenchSize.MenuBar.statusDot, height: WorkbenchSize.MenuBar.statusDot)
                            .livePulse(fleetTone.isPulsing)
                            .accessibilityHidden(true)
                        Text(MenuBarPresentation.fleetSummary(slots: endpoint.fleet.slots, states: endpoint.slotStates))
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                }
                Spacer(minLength: WorkbenchSpacing.xs)
                Button {
                    Task { await inventory.refresh(refreshHosts: true, fresh: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.ink)
                        .frame(width: WorkbenchSize.MenuBar.iconChip, height: WorkbenchSize.MenuBar.iconChip)
                        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Refresh local services")
                .accessibilityLabel("Refresh local services")
                .disabled(inventory.isRefreshing)
            }
            memoryHeadroomCard()
        }
    }

    @ViewBuilder
    private func memoryHeadroomCard() -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            if let memory = resources.memory {
                let low = memory.availableBytes < FitAdvisor.reserveBytes
                let tone = low ? WorkbenchColor.warning : WorkbenchColor.accent
                HStack(spacing: WorkbenchSpacing.xs) {
                    Image(systemName: "memorychip")
                        .font(WorkbenchTypography.label)
                        .foregroundStyle(tone)
                    Text(String(format: "%.1f GB available", Double(memory.availableBytes) / 1e9))
                        .font(WorkbenchTypography.secondaryTabular)
                        .foregroundStyle(low ? WorkbenchColor.warning : WorkbenchColor.ink)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Text(String(format: "of %.0f GB", Double(memory.totalBytes) / 1e9))
                        .font(WorkbenchTypography.metadata.monospacedDigit())
                        .foregroundStyle(WorkbenchColor.muted)
                }
                ProgressView(value: Double(memory.unavailableBytes), total: max(1, Double(memory.totalBytes)))
                    .progressViewStyle(.linear)
                    .tint(tone)
            } else {
                Text("System headroom unavailable")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
            }
        }
        .padding(.horizontal, WorkbenchSpacing.sm)
        .padding(.vertical, WorkbenchSpacing.xs)
        .background(WorkbenchColor.surface, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous)
                .strokeBorder(WorkbenchColor.hairline, lineWidth: WorkbenchSpacing.hairline)
        }
    }

    // MARK: - Roles & Endpoints

    @ViewBuilder
    private func rolesSection(_ roles: [ServingRolesPresentation.RoleRow], models: [LibraryModel]) -> some View {
        if !roles.isEmpty {
            let cards = VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                ForEach(roles) { item in
                    roleRow(item, models: models)
                }
            }
            if roles.count > 4 {
                ScrollView { cards }
                    .frame(maxHeight: WorkbenchSize.MenuBar.maxRolesHeight)
            } else {
                cards
            }
        }
    }

    /// The shared Workbench API address and its quick toggle and copy actions.
    @ViewBuilder
    private func workbenchAPIRow() -> some View {
        let settings = endpoint.fleet.frontDoor
        let row = ServingRolesPresentation.workbenchAPIRow(settings: settings, isRunning: frontDoor.isRunning, slots: endpoint.fleet.slots)
        if row.isRunning || row.isConfigured || !endpoint.fleet.slots.isEmpty {
            let tone: MenuBarStatusTone = row.isRunning ? .healthy : (frontDoor.busy ? .active : .idle)
            let stateLabel = row.isRunning ? "Running" : (settings == nil ? "Open loopback" : "Stopped")
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(WorkbenchTypography.label)
                        .foregroundStyle(WorkbenchColor.accent)
                        .frame(width: WorkbenchSize.MenuBar.smallIconChip, height: WorkbenchSize.MenuBar.smallIconChip)
                        .background(WorkbenchColor.accent.opacity(.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text(row.title)
                            .font(WorkbenchTypography.emphasis)
                            .foregroundStyle(WorkbenchColor.ink)
                        Text(row.address)
                            .font(WorkbenchTypography.compactValue)
                            .foregroundStyle(WorkbenchColor.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: WorkbenchSpacing.xs)
                    statusCapsule(text: stateLabel, tone: tone)
                }
                HStack(spacing: WorkbenchSpacing.xs) {
                    if row.isRunning {
                        MenuBarChipButton(title: "Stop", systemImage: "stop.fill", tint: WorkbenchColor.failure) {
                            Task { await frontDoor.stop() }
                        }
                        .disabled(frontDoor.busy)
                    } else {
                        MenuBarChipButton(title: "Start", systemImage: "play.fill", tint: WorkbenchColor.success) {
                            Task {
                                await frontDoor.start(
                                    port: settings?.port ?? FrontDoorEditor.defaultPort,
                                    apiKeySHA256: settings?.apiKeySHA256
                                )
                            }
                        }
                        .disabled(frontDoor.busy || endpoint.isChanging)
                    }
                    MenuBarChipButton(
                        title: copiedKey == "front-door" ? "Copied" : "Copy URL",
                        systemImage: copiedKey == "front-door" ? "checkmark" : "doc.on.doc",
                        tint: copiedKey == "front-door" ? WorkbenchColor.success : nil
                    ) {
                        copy(row.address, key: "front-door")
                    }
                    .accessibilityLabel(row.copyAddressTitle)
                    .help(row.copyAddressTitle)
                    Spacer(minLength: 0)
                }
            }
            .padding(WorkbenchSpacing.sm)
            .background(WorkbenchColor.surface, in: RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
                    .strokeBorder(row.isRunning ? WorkbenchColor.success.opacity(.stroke) : WorkbenchColor.hairline, lineWidth: WorkbenchSpacing.hairline)
            }
            .accessibilityIdentifier("serving-menu-workbench-api")
        }
    }

    @ViewBuilder
    private func tailscaleRow() -> some View {
        if let address = tailnet.sharedAddress(port: tailnet.status?.endpointPort) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Label("Tailscale share", systemImage: "network")
                        .font(WorkbenchTypography.emphasis)
                        .foregroundStyle(WorkbenchColor.speechTone)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    statusCapsule(text: "Active", tone: .healthy)
                }
                Text(address)
                    .font(WorkbenchTypography.compactValue)
                    .foregroundStyle(WorkbenchColor.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: WorkbenchSpacing.xs) {
                    MenuBarChipButton(
                        title: copiedKey == "tailscale" ? "Copied" : "Copy Tailscale URL",
                        systemImage: copiedKey == "tailscale" ? "checkmark" : "doc.on.doc",
                        tint: copiedKey == "tailscale" ? WorkbenchColor.success : WorkbenchColor.speechTone
                    ) {
                        copy(address, key: "tailscale")
                    }
                    MenuBarChipButton(title: "Stop sharing", systemImage: "xmark.circle", tint: WorkbenchColor.failure) {
                        Task { await tailnet.stop() }
                    }
                    .disabled(tailnet.busy)
                    Spacer(minLength: 0)
                }
            }
            .padding(WorkbenchSpacing.sm)
            .background(WorkbenchColor.speechTone.opacity(.wash), in: RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
                    .strokeBorder(WorkbenchColor.speechTone.opacity(.stroke), lineWidth: WorkbenchSpacing.hairline)
            }
            .accessibilityIdentifier("serving-menu-tailscale")
        }
    }

    /// One role: symbol badge, title, port chip, color-coded status capsule, model, reason hint, and action chips.
    @ViewBuilder
    private func roleRow(_ item: ServingRolesPresentation.RoleRow, models: [LibraryModel]) -> some View {
        if let slot = item.slot {
            let service = ServingInventoryPresentation.service(for: slot, in: inventory.snapshot)
            let row = ServingRow.endpoint(slot: slot, server: nil, service: service)
            let tone = MenuBarPresentation.statusTone(for: row, states: endpoint.slotStates)
            let roleColor = MenuBarPresentation.roleTone(item.role)
            let isAttention = tone == .attention
            let reason = ServingWorkspacePresentation.attentionReason(row, states: endpoint.slotStates)
            let isDegraded: Bool = {
                if case .degraded = endpoint.slotStates[slot.id] { return true }
                return false
            }()
            let unifiedPort = frontDoor.listening?.port ?? endpoint.fleet.frontDoor?.port ?? FrontDoorEditor.defaultPort
            let effectivePort = (slot.apiKeySHA256 == endpoint.fleet.frontDoor?.apiKeySHA256) ? unifiedPort : slot.port
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Button { openManager(rowID: "endpoint-\(slot.id.uuidString)") } label: {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        HStack(spacing: WorkbenchSpacing.xs) {
                            Image(systemName: item.role.symbolName)
                                .font(WorkbenchTypography.label)
                                .foregroundStyle(roleColor)
                                .frame(width: WorkbenchSize.MenuBar.smallIconChip, height: WorkbenchSize.MenuBar.smallIconChip)
                                .background(roleColor.opacity(.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous))
                                .accessibilityHidden(true)
                            Text(item.title)
                                .font(WorkbenchTypography.emphasis)
                                .foregroundStyle(WorkbenchColor.ink)
                                .lineLimit(1)
                            Text(":\(effectivePort)")
                                .font(WorkbenchTypography.compactValue)
                                .foregroundStyle(WorkbenchColor.muted)
                                .padding(.horizontal, WorkbenchSpacing.xxs)
                                .padding(.vertical, WorkbenchSpacing.xxxs)
                                .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous))
                            Spacer(minLength: WorkbenchSpacing.xs)
                            statusCapsule(
                                text: ServingWorkspacePresentation.compactStatus(row, states: endpoint.slotStates),
                                tone: tone
                            )
                        }
                        Text(MenuBarPresentation.modelName(slot.modelPath, models: models))
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(slot.modelPath)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let reason {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.failure)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(reason)
                }

                HStack(spacing: WorkbenchSpacing.xs) {
                    let urlKey = "url-\(slot.id)"
                    let copyAddress = "http://127.0.0.1:\(effectivePort)/v1"
                    MenuBarChipButton(
                        title: copiedKey == urlKey ? "Copied" : "Copy URL",
                        systemImage: copiedKey == urlKey ? "checkmark" : "doc.on.doc",
                        tint: copiedKey == urlKey ? WorkbenchColor.success : nil
                    ) {
                        copy(copyAddress, key: urlKey)
                    }
                    if let connection = ServedModelsSelection.connection(
                        slot: slot,
                        state: endpoint.slotStates[slot.id],
                        server: service?.stale == false ? service?.server : nil
                    ) {
                        let idKey = "id-\(slot.id)"
                        MenuBarChipButton(
                            title: copiedKey == idKey ? "Copied" : "Copy ID",
                            systemImage: copiedKey == idKey ? "checkmark" : "tag",
                            tint: copiedKey == idKey ? WorkbenchColor.success : nil
                        ) {
                            copy(connection.modelName, key: idKey)
                        }
                    }
                    if isDegraded {
                        MenuBarChipButton(title: "Restart", systemImage: "arrow.clockwise", tint: WorkbenchColor.accent) {
                            Task { _ = await endpoint.recoverSlot(id: slot.id) }
                        }
                        .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
                    }
                    if let service, service.canUnload, service.residency == .loaded {
                        MenuBarChipButton(title: "Unload", systemImage: "arrow.down.circle", tint: WorkbenchColor.warning) {
                            prepare(.unload, service: service)
                        }
                        .disabled(inventory.isChanging || !inventory.mayChange(service))
                    } else if slot.enabled {
                        MenuBarChipButton(title: "Stop", systemImage: "stop.fill", tint: WorkbenchColor.failure) {
                            Task {
                                guard appHost.servedModelChange(identity: slot.modelPath, workbenchManaged: true).allowed else { return }
                                await endpoint.setSlotEnabled(id: slot.id, false)
                            }
                        }
                        .disabled(!appHost.servedModelChange(identity: slot.modelPath, workbenchManaged: true).allowed)
                    } else {
                        MenuBarChipButton(title: "Start", systemImage: "play.fill", tint: WorkbenchColor.success) {
                            openManager(rowID: "endpoint-\(slot.id.uuidString)")
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(WorkbenchSpacing.sm)
            .background(
                isAttention ? WorkbenchColor.failure.opacity(.wash) : WorkbenchColor.surface,
                in: RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
                    .strokeBorder(
                        isAttention ? WorkbenchColor.failure.opacity(.stroke) : WorkbenchColor.hairline,
                        lineWidth: WorkbenchSpacing.hairline
                    )
            }
            .accessibilityIdentifier("serving-menu-role-\(item.role.rawValue)")
        }
    }

    // MARK: - Inline Review, Errors & Other Servers

    @ViewBuilder
    private func reviewOrErrorSection() -> some View {
        if let review = inventory.actionReview, review.surface == .menuBar {
            WorkbenchSurface(.tinted, padding: WorkbenchSpacing.sm) {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text(review.action.title)
                        .font(WorkbenchTypography.emphasis)
                        .foregroundStyle(WorkbenchColor.ink)
                    Text(review.service.name)
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.ink)
                    Text(ServingInventoryPresentation.actionNote(review.action))
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    ErrorBanner(text: inventory.actionError(for: .menuBar))
                    HStack {
                        Button("Cancel") { inventory.cancelReview(surface: .menuBar) }
                            .disabled(inventory.isChanging)
                        Spacer()
                        Button(review.action == .stop ? "Stop" : "Unload") { Task { await inventory.confirm(surface: .menuBar) } }
                            .buttonStyle(.workbenchPrimary)
                            .disabled(inventory.isChanging || !inventory.mayChange(review.service))
                    }
                }
            }
        } else if let error = inventory.actionError(for: .menuBar) {
            ErrorBanner(text: error)
        }
        if let error = endpoint.lastError {
            InlineMessage(kind: .warning, text: error)
        }
    }

    @ViewBuilder
    private func otherServersSection(_ others: [ServingRow], models: [LibraryModel]) -> some View {
        if !others.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                DisclosureGroup(MenuBarPresentation.otherServersTitle(count: others.count), isExpanded: $showsOtherServers) {
                    if others.count > 5 {
                        ScrollView { modelActions(rows: others, models: models) }
                            .frame(height: WorkbenchSize.MenuBar.otherServersHeight)
                    } else {
                        modelActions(rows: others, models: models)
                    }
                }
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.ink)
                .accessibilityIdentifier("serving-menu-other-servers")
            }
            .padding(WorkbenchSpacing.sm)
            .background(WorkbenchColor.surface, in: RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchRadius.surface, style: .continuous)
                    .strokeBorder(WorkbenchColor.hairline, lineWidth: WorkbenchSpacing.hairline)
            }
        }
    }

    @ViewBuilder
    private func modelActions(rows: [ServingRow], models: [LibraryModel]) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            ForEach(rows) { row in
                let tone = MenuBarPresentation.statusTone(for: row, states: endpoint.slotStates)
                let title = MenuBarPresentation.rowName(row, models: models)
                HStack(spacing: WorkbenchSpacing.xs) {
                    Circle()
                        .fill(tone.color)
                        .frame(width: WorkbenchSize.MenuBar.statusDot, height: WorkbenchSize.MenuBar.statusDot)
                        .livePulse(tone.isPulsing)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                        Text(title)
                            .font(WorkbenchTypography.secondary)
                            .foregroundStyle(WorkbenchColor.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(MenuBarPresentation.rowStatus(row, states: endpoint.slotStates))
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(tone == .attention ? WorkbenchColor.failure : WorkbenchColor.muted)
                            .lineLimit(1)
                    }
                    .help(title)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Menu {
                        switch row {
                        case .endpoint(let slot, _, let service):
                            Text(ServingWorkspacePresentation.status(row, states: endpoint.slotStates))
                            Text("MLX Workbench")
                            Button(slot.enabled ? "Stop" : "Start…") {
                                if slot.enabled {
                                    Task {
                                        guard appHost.servedModelChange(identity: slot.modelPath, workbenchManaged: true).allowed else { return }
                                        await endpoint.setSlotEnabled(id: slot.id, false)
                                    }
                                } else { openManager(rowID: row.id) }
                            }.disabled(slot.enabled
                                ? !appHost.servedModelChange(identity: slot.modelPath, workbenchManaged: true).allowed
                                : (endpoint.isChanging || !comparison.hasLoadedHistory || appHost.occupancy.blocksStop(modelIdentity: slot.modelPath)))
                            if let service, service.canUnload {
                                Button("Unload model…") { prepare(.unload, service: service) }
                                    .disabled(inventory.isChanging || !inventory.mayChange(service))
                            }
                            Button("Copy base URL") { ServedModelsSelection.copy("http://127.0.0.1:\(slot.port)/v1") }
                            tailnetItems(port: slot.port)
                            if let connection = ServedModelsSelection.connection(slot: slot, state: endpoint.slotStates[slot.id],
                                                                                 server: ServingWorkspacePresentation.server(row)) {
                                Button("Copy model ID") { ServedModelsSelection.copy(connection.modelName) }
                            }
                        case .server(let server, let service):
                            Text(server.residencySummary)
                            if let service, service.canUnload || service.canStop {
                                if service.canUnload {
                                    Button(ServingInventoryPresentation.unloadTitle(for: service)) { prepare(.unload, service: service) }
                                        .disabled(inventory.isChanging || !inventory.mayChange(service))
                                }
                                if service.canStop {
                                    Button("Stop server…") { prepare(.stop, service: service) }
                                        .disabled(inventory.isChanging || !inventory.mayChange(service))
                                }
                            } else {
                                Button("Open Serving") { openManager(rowID: row.id) }
                            }
                            if let port = server.port {
                                Button("Copy base URL") { ServedModelsSelection.copy("http://127.0.0.1:\(port)/v1") }
                            }
                            tailnetItems(port: server.port)
                            Button("Copy model ID") { ServedModelsSelection.copy(server.modelIdentity) }
                        case .service(let service):
                            Text(service.statusText)
                            if let endpoint = service.baseURL { Text(endpoint) }
                            if let path = service.modelPath { Text(path) }
                            else { Text("Model/cache path not reported") }
                            if service.canUnload {
                                Button(ServingInventoryPresentation.unloadTitle(for: service)) { prepare(.unload, service: service) }
                                    .disabled(inventory.isChanging || !inventory.mayChange(service))
                            }
                            if service.canStop {
                                Button("Stop server…") { prepare(.stop, service: service) }
                                    .disabled(inventory.isChanging || !inventory.mayChange(service))
                            }
                            if let endpoint = service.baseURL {
                                Button("Copy base URL") { ServedModelsSelection.copy(endpoint) }
                            }
                            if service.server != nil || service.hostedModel != nil {
                                Button("Copy model ID") { ServedModelsSelection.copy(service.modelID) }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(WorkbenchColor.muted)
                            .accessibilityLabel("Actions")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
                .accessibilityIdentifier("serving-menu-endpoint-\(row.id)")
            }
        }
        .padding(.top, WorkbenchSpacing.xxs)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Footer Dock

    @ViewBuilder
    private func footerDock() -> some View {
        let issueCount = inventory.snapshot.sourceErrors.count
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(spacing: WorkbenchSpacing.xs) {
                MenuBarNavButton(title: "Serving", systemImage: "server.rack") {
                    openManager()
                }
                MenuBarNavButton(
                    title: issueCount > 0 ? "Doctor (\(issueCount))" : "Doctor",
                    systemImage: issueCount > 0 ? "exclamationmark.triangle.fill" : "stethoscope",
                    tint: issueCount > 0 ? WorkbenchColor.warning : nil
                ) {
                    openManager(showDoctor: true)
                }
                .help(issueCount > 0 ? ServingWorkspacePresentation.sourceIssueTitle(issueCount) : "Check local server connections.")
                MenuBarNavButton(title: "Monitor", systemImage: "waveform.path.ecg") {
                    selectedRouteID = AppRoute.monitor.rawValue
                    openApp()
                }
                MenuBarNavButton(title: "Settings", systemImage: "gearshape") {
                    selectedRouteID = AppRoute.settings.rawValue
                    openApp()
                }
            }
            HStack(spacing: WorkbenchSpacing.xs) {
                Button { openApp() } label: {
                    Label("Open Workbench", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.workbenchPrimary)
                .accessibilityLabel("Open MLX Workbench")

                Button { NSApp.terminate(nil) } label: {
                    Label("Quit", systemImage: "power")
                        .foregroundStyle(WorkbenchColor.muted)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Quit MLX Workbench")
                .keyboardShortcut("q")
            }
        }
    }

    // MARK: - Subviews

    private func statusCapsule(text: String, tone: MenuBarStatusTone) -> some View {
        HStack(spacing: WorkbenchSpacing.xxs) {
            Circle()
                .fill(tone.color)
                .frame(width: WorkbenchSize.MenuBar.statusDot, height: WorkbenchSize.MenuBar.statusDot)
                .livePulse(tone.isPulsing)
                .accessibilityHidden(true)
            Text(text)
                .font(WorkbenchTypography.label)
                .foregroundStyle(tone.color)
                .lineLimit(1)
        }
        .padding(.horizontal, WorkbenchSpacing.xs)
        .padding(.vertical, WorkbenchSpacing.xxxs)
        .background(
            tone == .idle ? WorkbenchColor.well : tone.color.opacity(.fill),
            in: Capsule()
        )
    }

    /// The Tailscale address and stop action for the endpoint this app shares on `port`.
    @ViewBuilder
    private func tailnetItems(port: Int?) -> some View {
        if let address = tailnet.sharedAddress(port: port) {
            Text("Shared via Tailscale")
            Button("Copy Tailscale URL") { ServedModelsSelection.copy(address) }
            Button("Stop sharing") { Task { await tailnet.stop() } }.disabled(tailnet.busy)
        }
    }

    private func openManager(rowID: String? = nil, showDoctor: Bool = false) {
        appHost.handoffs.send(ServingFocusRequest(rowID: rowID, showDoctor: showDoctor), as: .openServing)
        selectedRouteID = AppRoute.run.rawValue
        openApp()
    }

    /// Opens the main window on Run; a window already presenting a sheet keeps it, so the review waits.
    private func prepare(_ action: ServingActionKind, service: ServingServiceObservation) {
        if action == .unload, service.isWorkbenchManaged {
            Task { await inventory.prepare(action, service: service, surface: .menuBar) }
            return
        }
        selectedRouteID = AppRoute.run.rawValue
        openApp()
        guard !NSApp.windows.contains(where: { $0.attachedSheet != nil }) else { return }
        Task { await inventory.prepare(action, service: service) }
    }

    private func openApp() {
        openWindow(id: ServedModelsWindow.mainID)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct MenuBarChipButton: View {
    let title: String
    let systemImage: String
    var tint: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(WorkbenchTypography.label)
                .foregroundStyle(tint ?? WorkbenchColor.ink)
                .padding(.horizontal, WorkbenchSpacing.xs)
                .padding(.vertical, WorkbenchSpacing.xxs)
                .background(
                    tint.map { $0.opacity(.fill) } ?? WorkbenchColor.well,
                    in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct MenuBarNavButton: View {
    let title: String
    let systemImage: String
    var tint: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: WorkbenchSpacing.xxs) {
                Image(systemName: systemImage)
                    .font(WorkbenchTypography.label)
                    .foregroundStyle(tint ?? WorkbenchColor.muted)
                Text(title)
                    .font(WorkbenchTypography.label)
                    .foregroundStyle(tint ?? WorkbenchColor.ink)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xs)
            .background(
                tint.map { $0.opacity(.fill) } ?? WorkbenchColor.well,
                in: RoundedRectangle(cornerRadius: WorkbenchRadius.control, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }
}

enum WorkbenchMenuBarItem {
    static let title = "MLX Workbench"
    static let systemImage = "cpu"
    static let storageKey = "showsWorkbenchMenuBarItem"

    /// Writes only a changed value; returns whether it wrote. An absent key reads as shown.
    static func store(_ shown: Bool, in defaults: UserDefaults) -> Bool {
        guard shown != (defaults.object(forKey: storageKey) as? Bool ?? true) else { return false }
        defaults.set(shown, forKey: storageKey)
        return true
    }
}

/// Strings and tones the menu draws; pure so no file-system lookup happens during rendering.
enum MenuBarPresentation {
    static func roleTone(_ role: ServingRole) -> Color {
        switch role {
        case .general, .coding, .reasoning, .embedding, .classification:
            WorkbenchColor.chatTone
        case .vision:
            WorkbenchColor.visionTone
        case .voice, .transcription:
            WorkbenchColor.speechTone
        case .image, .video:
            WorkbenchColor.imageTone
        case .music, .mesh:
            WorkbenchColor.creativeTone
        }
    }

    static func statusTone(for row: ServingRow, states: [UUID: EndpointState]) -> MenuBarStatusTone {
        if ServingWorkspacePresentation.removalPending(row) { return .warning }
        if case .endpoint(let slot, _, _) = row {
            switch states[slot.id] {
            case .degraded, .modelMismatch: return .attention
            case .statusUnavailable: return .warning
            case .starting, .waitingForServer: return .active
            case .disabled: return .idle
            case .running, nil:
                if !slot.enabled { return .idle }
            }
        }
        if ServingWorkspacePresentation.attentionReason(row, states: states) != nil { return .attention }
        if let server = ServingWorkspacePresentation.server(row),
           server.modelState == "loading" || server.modelState == "unloading" {
            return .active
        }
        if ServingWorkspacePresentation.isRunning(row) { return .healthy }
        return .idle
    }

    static func fleetTone(slots: [EndpointSlot], states: [UUID: EndpointState]) -> MenuBarStatusTone {
        let enabled = slots.filter { $0.enabled && !$0.modelPath.isEmpty }
        guard !enabled.isEmpty else { return .idle }
        var sawActive = false
        var sawHealthy = false
        for slot in enabled {
            switch states[slot.id] {
            case .degraded, .modelMismatch: return .attention
            case .starting, .waitingForServer, .statusUnavailable: sawActive = true
            case .running: sawHealthy = true
            case .disabled, nil: break
            }
        }
        if sawActive { return .active }
        if sawHealthy { return .healthy }
        return .idle
    }

    /// The last path component, without resolving the path; an empty path reads "No model".
    static func modelName(_ path: String, models: [LibraryModel] = []) -> String {
        if let model = models.first(where: { $0.item.path == path || $0.outputPaths.contains(path) }) { return model.displayName }
        return path.isEmpty ? "No model" : NSString(string: path).lastPathComponent
    }

    static func rowName(_ row: ServingRow, models: [LibraryModel] = []) -> String {
        if let server = ServingWorkspacePresentation.server(row) {
            let repo = server.repo.flatMap { $0.hasPrefix("/") || $0.hasPrefix("~") ? nil : readableName($0) }
            let path = server.path ?? server.modelIdentity
            if let name = repo ?? HFRepoID.forPath(path) ?? readableName(modelName(path, models: models)), name != "No model" {
                return name + (server.adapterSummary.map { " · " + $0 } ?? "")
            }
            return "Model name unavailable"
        }
        return readableName(ServingWorkspacePresentation.name(row, models: models)) ?? "Model name unavailable"
    }

    private static func readableName(_ value: String) -> String? {
        let bytes = value.utf8
        let isDigest = [40, 64].contains(bytes.count) && bytes.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
        return value.isEmpty || isDigest ? nil : value
    }

    static func rowStatus(_ row: ServingRow, states: [UUID: EndpointState]) -> String {
        let status = ServingWorkspacePresentation.compactStatus(row, states: states)
        switch row {
        case .endpoint(let slot, _, _): return ":\(slot.port) · " + status
        case .server(let server, _):
            return [server.port.map { ":\($0)" }, status].compactMap { $0 }.joined(separator: " · ")
        case .service(let service):
            let port = service.baseURL.flatMap { URLComponents(string: $0)?.port }.map { ":\($0)" }
            return [service.providerName, port, status].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// Assigned roles get top-level rows; role-less slots and servers outside the fleet go under "Other servers".
    struct Sections {
        let roles: [ServingRolesPresentation.RoleRow]
        let others: [ServingRow]
    }

    static func sections(slots: [EndpointSlot], rows: [ServingRow]) -> Sections {
        let roles = ServingRolesPresentation.roleRows(slots: slots, rows: rows).filter(\.isAssigned)
        let shown = Set(roles.compactMap { $0.slot?.id })
        let others = rows.filter { row in
            if case .endpoint(let slot, _, _) = row { return !shown.contains(slot.id) }
            return true
        }
        return Sections(roles: roles, others: others)
    }

    static func otherServersTitle(count: Int) -> String { "Other local servers (\(count))" }

    static func availability(_ slot: EndpointSlot, state: EndpointState?, residency: String?) -> String {
        guard slot.enabled else { return "Stopped" }
        switch state {
        case .running:
            return slot.usesJIT ? "Available · \(residency ?? "residency unknown")" : "Running"
        case .some(let state): return state.summary
        case nil: return "Checking status…"
        }
    }

    /// The icon for the enabled slots; the header and the status item share it.
    static func fleetIcon(slots: [EndpointSlot], states: [UUID: EndpointState]) -> String {
        EndpointIcon.name(forStates: slots.filter(\.enabled).compactMap { states[$0.id] })
    }

    /// The menu item for one slot: the action it performs, then the model and port.
    static func slotTitle(_ slot: EndpointSlot) -> String {
        "\(slot.enabled ? "Stop" : "Start") \(modelName(slot.modelPath)) · :\(slot.port)"
    }

    static func fleetSummary(slots: [EndpointSlot], states: [UUID: EndpointState]) -> String {
        let enabled = slots.filter { $0.enabled && !$0.modelPath.isEmpty }
        guard !enabled.isEmpty else { return "No Workbench endpoints enabled" }
        let running = enabled.filter { slot in
            if case .running = states[slot.id] { return true }
            return false
        }.count
        let noun = enabled.count == 1 ? "endpoint" : "endpoints"
        return "\(running) of \(enabled.count) \(noun) running"
    }
}

/// Menu-bar icon reflects endpoint state at a glance.
enum EndpointIcon {
    static func name(for state: EndpointState) -> String {
        switch state {
        case .running: return "bolt.fill"
        case .starting, .waitingForServer: return "bolt.horizontal"
        case .degraded, .modelMismatch, .statusUnavailable: return "exclamationmark.triangle"
        case .disabled: return "bolt.slash"
        }
    }

    /// Fleet aggregate: the worst state wins (degraded > starting > running
    /// > idle), so the icon never hides a problem behind a healthy slot.
    static func name(forStates states: [EndpointState]) -> String {
        var sawStarting = false
        var sawRunning = false
        for state in states {
            switch state {
            case .degraded, .modelMismatch, .statusUnavailable: return "exclamationmark.triangle"
            case .starting, .waitingForServer: sawStarting = true
            case .running: sawRunning = true
            case .disabled: break
            }
        }
        if sawStarting { return "bolt.horizontal" }
        if sawRunning { return "bolt.fill" }
        return "bolt.slash"
    }
}
