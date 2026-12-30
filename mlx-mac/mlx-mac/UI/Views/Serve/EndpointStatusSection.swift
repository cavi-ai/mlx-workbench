import SwiftUI

/// Decides the selected endpoint's roles, attention text and capacity badges.
@MainActor @Observable
final class EndpointStatusModel {
    private let supervisor: EndpointSupervisor

    init(supervisor: EndpointSupervisor) { self.supervisor = supervisor }

    /// Roles this endpoint can take: free or its own, and fit for its model.
    func assignableRoles(_ slot: EndpointSlot, model: LibraryModel?) -> [ServingRole] {
        ServingRole.allCases.filter { role in
            let freeOrSame = !supervisor.fleet.slots.contains { $0.id != slot.id && $0.role == role }
            let accepted = model.map { ServingRolesPresentation.accepts(role, $0) } ?? true
            return freeOrSame && accepted
        }
    }

    func chooseRole(_ role: ServingRole?, for slot: EndpointSlot, report: @escaping (String?) -> Void) {
        guard role != slot.role else { return }
        report(nil)
        Task {
            await supervisor.updateSlot(id: slot.id, modelPath: slot.modelPath, port: slot.port, role: role)
            report(supervisor.lastError)
        }
    }

    func nextStep(_ row: ServingRow) -> String {
        if case .endpoint(let slot, _, _) = row, case .degraded = supervisor.slotStates[slot.id] {
            return ServingWorkspacePresentation.degradedNextStep
        }
        return ServingWorkspacePresentation.attentionNextStep
    }

    func apiDescription(_ server: ServerInfo) -> String {
        server.runtime == "tasks" ? "Typed task API · /v1/tasks" : server.jit == true ? "OpenAI Chat Completions · Responses · Anthropic Messages" : "OpenAI Chat Completions"
    }

    /// Context, cache and queue settings in effect; the server's report wins over the preset's.
    func badges(slot: EndpointSlot?, server: ServerInfo?, presets: [SplashPreset]) -> [String] {
        let preset = slot?.splashPresetName.flatMap { name in presets.first { $0.name == name } }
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
    }

    /// The ready Library model this server can chat with or run tasks for.
    func usableModel(_ server: ServerInfo, models: [LibraryModel]) -> LibraryModel? {
        guard let model = models.first(where: { $0.readiness == .ready && UseChatClient.matches(server, modelPath: $0.item.path) }),
              !UseMode.modes(for: model).isEmpty else { return nil }
        return model
    }
}

struct EndpointStatusSection: View {
    let appHost: AppHost
    let model: EndpointStatusModel
    let menu: SlotMenuModel
    @ObservedObject var endpoint: EndpointSupervisor
    @ObservedObject var workflow: ModelWorkflowCoordinator
    let row: ServingRow
    let rows: [ServingRow]
    let models: [LibraryModel]
    let modelIndex: LibraryModelIndex
    let presets: [SplashPreset]
    let isCompact: Bool
    let onPrompt: (EndpointTestPresentation?) -> Void
    let actions: EndpointSectionActions
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        let structural = appHost.servingInventory.structural
        let server = ServingWorkspacePresentation.server(row)
        let name = ServingWorkspacePresentation.name(row, models: models)
        let providerRole = ServingWorkspacePresentation.provider(row)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if case .endpoint(let slot, _, _) = row {
                let assignableRoles = model.assignableRoles(slot, model: modelIndex.model(at: slot.modelPath))
                LabeledContent("Role") {
                    Picker("Role", selection: Binding<ServingRole?>(
                        get: { slot.role },
                        set: { newRole in model.chooseRole(newRole, for: slot, report: actions.report) }
                    )) {
                        Text("Unassigned").tag(ServingRole?.none)
                        ForEach(assignableRoles) { candidateRole in
                            Text(candidateRole.title).tag(Optional(candidateRole))
                        }
                    }
                    .labelsHidden()
                    .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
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
                        badges(server: server)
                        if let reason = ServingWorkspacePresentation.attentionReason(row, states: endpoint.slotStates) {
                            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                                Label {
                                    Text(reason + " " + model.nextStep(row))
                                        .textSelection(.enabled)
                                } icon: {
                                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WorkbenchColor.failure)
                                }
                                .font(WorkbenchTypography.secondary)
                                .accessibilityIdentifier("serving-attention-reason")
                                if case .endpoint(let slot, _, _) = row {
                                    ServingRecoveryActions(
                                        slot: slot,
                                        reason: reason,
                                        logPath: server?.logPath ?? endpoint.lastLogPath(for: slot.id),
                                        endpoint: endpoint,
                                        onError: { actions.report($0) },
                                        onOpenHealth: { actions.route(.health) },
                                        onRemove: { actions.remove(slot) }
                                    )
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
                            Button("Retry removal…") { actions.remove(slot) }
                                .disabled(endpoint.isChanging)
                                .accessibilityIdentifier("serving-retry-removal")
                        } else {
                            SlotMenuSection(model: menu, endpoint: endpoint, inventory: appHost.servingInventory, slot: slot, server: server,
                                            service: service, name: name, includeCopyURL: isCompact,
                                            onShowInLibrary: modelIndex.model(at: slot.modelPath) == nil ? nil : { showInLibrary(slot.modelPath) },
                                            actions: actions)
                            Button(role: .destructive) { actions.remove(slot) } label: {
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
                    HStack(spacing: WorkbenchSpacing.sm) { promptButtons(server, name: name) }
                }
            }
            ServingSiblingEndpoints(row: row, rows: rows) { actions.select($0) }
            connection
        }
    }

    @ViewBuilder
    private var connection: some View {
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
                Text(model.apiDescription(server))
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
            if let server, server.runtime == "splash" {
                SplashContextRows(server: server, isActive: isRouteActive)
                if case .endpoint(let slot, _, _) = row,
                   let presetName = slot.splashPresetName,
                   let preset = presets.first(where: { $0.name == presetName }) {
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
                        Button("Review Splash launch…") { actions.present(.splashPreset(slot)) }
                            .disabled(endpoint.pendingStops[slot.id] != nil)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func badges(server: ServerInfo?) -> some View {
        let slot: EndpointSlot? = {
            if case .endpoint(let s, _, _) = row { return s }
            return nil
        }()
        let badges = model.badges(slot: slot, server: server, presets: presets)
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

    private func showInLibrary(_ path: String) {
        appHost.selectedModelPath = path
        appHost.handoffs.send(LibraryRevealRequest(modelPath: path), as: .revealModel)
        actions.route(.library)
    }

    @ViewBuilder
    private func useButton(_ server: ServerInfo) -> some View {
        if let usable = model.usableModel(server, models: models) {
            Button("Use…") {
                appHost.handoffs.send(UseModelRequest(modelPath: usable.item.path, server: server), as: .useModel)
                actions.route(.use)
            }.buttonStyle(.bordered).controlSize(.small)
                .disabled(workflow.serversError != nil)
                .accessibilityIdentifier("run-use-model-\(server.port ?? 0)")
        }
    }

    @ViewBuilder
    private func taskButton(_ server: ServerInfo) -> some View {
        if (try? ServedTaskOrigin(server: server)) != nil,
           modelIndex.containsReadyResolvedPath(server.path) {
            Button("Run a task…") { actions.scroll(.tasks) }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(workflow.serversError != nil)
                .accessibilityIdentifier("run-model-task-\(server.port ?? 0)")
        }
    }

    @ViewBuilder
    private func promptButtons(_ server: ServerInfo, name: String) -> some View {
        useButton(server)
        taskButton(server)
        if EndpointTestCoordinator.supports(server) {
            ServeTryPromptButton(
                endpointTest: appHost.endpointTest,
                server: server,
                name: name,
                blocked: workflow.serversError != nil || appHost.occupancy.blocksStop(server)
            ) { presentation in
                onPrompt(presentation)
            }
        }
        if WireEndpoint(server: server) != nil {
            Button("Connect app…") {
                actions.present(.clientSetup(server))
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(workflow.serversError != nil)
            .accessibilityIdentifier("run-configure-clients-\(server.port ?? 0)")
            .accessibilityLabel("Connect an app to \(name) on port \(server.port ?? 0)")
        }
    }
}
