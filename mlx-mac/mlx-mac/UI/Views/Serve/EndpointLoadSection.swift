import SwiftUI

/// Decides the selected endpoint's runtime, Splash preset and Strata profile rows, and applies their changes.
@MainActor @Observable
final class EndpointLoadModel {
    private let supervisor: EndpointSupervisor

    init(supervisor: EndpointSupervisor) { self.supervisor = supervisor }

    func runtimeHelp(_ runtime: String) -> String {
        ServingInspectorPresentation.caption(.runtime)
            + (runtime == "auto" ? " The engine picks it when the endpoint starts." : "")
    }

    func usesStrata(_ slot: EndpointSlot, context: ServingInferenceContext) -> Bool {
        slot.splashPresetName == nil && (context.isStrata || slot.servingProfile != nil)
    }

    func activePreset(_ slot: EndpointSlot, presets: [SplashPreset]) -> SplashPreset? {
        slot.splashPresetName.flatMap { name in presets.first { $0.name == name } }
    }

    func profileNeedsVerification(_ slot: EndpointSlot) -> Bool {
        slot.servingProfile.map { !$0.hasPassedVerification || $0.modelPath != slot.modelPath } ?? false
    }

    func chooseRuntime(_ runtime: String, for slot: EndpointSlot, report: @escaping (String?) -> Void) {
        report(nil)
        Task {
            _ = await supervisor.updateSlotRuntime(id: slot.id, runtime: runtime == "auto" ? nil : runtime)
            report(supervisor.lastError)
        }
    }

    /// Applies the preset named `name`, or none when empty. A running Splash server needs `review` first.
    func choosePreset(_ name: String, for slot: EndpointSlot, server: ServerInfo?, presets: [SplashPreset],
                      report: @escaping (String?) -> Void, review: () -> Void) {
        guard name != (slot.splashPresetName ?? "") else { return }
        report(nil)
        let preset = presets.first { $0.name == name }
        guard name.isEmpty || preset != nil else { return }
        if preset != nil, case .running = supervisor.slotStates[slot.id], server?.runtime == "splash" {
            review()
            return
        }
        Task {
            _ = await supervisor.setSlotSplashPreset(id: slot.id, preset: preset)
            report(supervisor.lastError)
        }
    }

    func setLoadOnRequest(_ enabled: Bool, for slot: EndpointSlot) {
        Task { await supervisor.setSlotLoadOnRequest(id: slot.id, enabled) }
    }
}

/// Runtime and headroom, loading, residency, memory check and execution wait; fleet actions share one footer row.
struct EndpointLoadSection: View {
    let appHost: AppHost
    let model: EndpointLoadModel
    let residency: ResidencyModel
    let fleetMemory: FleetMemoryModel
    let loginItem: LoginItemModel
    @ObservedObject var endpoint: EndpointSupervisor
    let row: ServingRow
    let modelIndex: LibraryModelIndex
    let context: ServingInferenceContext
    let presets: [SplashPreset]
    let viewportWidth: CGFloat
    let memory: MemorySnapshot?
    let contextTokens: Int
    let actions: EndpointSectionActions

    var body: some View {
        let structural = appHost.servingInventory.structural
        let server = ServingWorkspacePresentation.server(row)
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.md) {
            if case .endpoint(let slot, _, _) = row, !slot.isTrainedAdapter {
                LabeledContent("Runtime") {
                    Picker("Runtime", selection: Binding(
                        get: { slot.runtime ?? "auto" },
                        set: { selected in
                            model.chooseRuntime(selected, for: slot, report: actions.report)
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
                    .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
                    .accessibilityIdentifier("serving-slot-runtime-picker")
                }
                .help(model.runtimeHelp(slot.runtime ?? "auto"))
            } else {
                LabeledContent("Runtime") { Text(ServingWorkspacePresentation.runtimeTitle(context.runtime) ?? "Chosen at start") }
                    .help(model.runtimeHelp(context.runtime))
            }
            ServingSystemHeadroom(resources: appHost.resources).lineLimit(1).fixedSize()
        }
        if case .endpoint(let slot, _, _) = row, ServeSlotRules.usesSplash(slot, server: server) {
            let activePreset = model.activePreset(slot, presets: presets)
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                LabeledContent("Splash preset") {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Picker("Splash preset", selection: Binding(
                            get: { slot.splashPresetName ?? "" },
                            set: { chosen in
                                model.choosePreset(chosen, for: slot, server: server, presets: presets, report: actions.report) {
                                    actions.present(.splashPreset(slot))
                                }
                            }
                        )) {
                            Text("Default settings").tag("")
                            ForEach(presets) { preset in Text(preset.name).tag(preset.name) }
                            if let name = slot.splashPresetName, !presets.contains(where: { $0.name == name }) {
                                Text(name).tag(name)
                            }
                        }
                        .labelsHidden().fixedSize()
                        .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
                        if let activePreset {
                            Button("Edit…") { actions.present(.splashEditor(existing: activePreset, slotID: slot.id)) }
                                .buttonStyle(.bordered).controlSize(.small)
                                .accessibilityIdentifier("serving-edit-splash-preset")
                        }
                        Button("New…") { actions.present(.splashEditor(existing: nil, slotID: slot.id)) }
                            .buttonStyle(.bordered).controlSize(.small)
                            .accessibilityIdentifier("serving-new-splash-preset")
                        Button("Presets…") { actions.present(.splashPreset(slot)) }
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
        if case .endpoint(let slot, _, _) = row, model.usesStrata(slot, context: context) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                LabeledContent("Strata profile") {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Text(slot.servingProfile?.name ?? "Runtime defaults").lineLimit(1)
                        if model.profileNeedsVerification(slot) {
                            Text("Needs verification").foregroundStyle(WorkbenchColor.failure)
                        }
                        Button(slot.servingProfile == nil ? "Choose / create…" : "Manage profiles…") { actions.present(.profile(slot)) }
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
                    model.setLoadOnRequest(value, for: slot)
                })).toggleStyle(.checkbox).disabled(endpoint.isChanging)
            }
            .help(ServingInspectorPresentation.caption(.loadOnRequest))
            if slot.usesJIT {
                ResidencySection(model: residency, endpoint: endpoint, slot: slot, presets: presets, viewportWidth: viewportWidth,
                                 present: actions.present, report: actions.report)
            }
        }
        FleetMemorySection(model: fleetMemory, endpoint: endpoint, modelIndex: modelIndex, snapshot: structural.snapshot,
                           presets: presets, memory: memory, contextTokens: contextTokens, reserveGB: appHost.config.fitReserveGB)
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
                Button("Review memory policy…") { actions.present(.memory(slot)) }
                    .disabled(endpoint.isUnloading || slot.splashPresetName != nil)
                    .accessibilityIdentifier("endpoint-memory-review")
            }
            let selectedRouterSlotID: UUID? = if case .endpoint(let slot, _, _) = row { slot.id } else { nil }
            Button("Fleet router…") { actions.present(.router(selectedSlotID: selectedRouterSlotID)) }
                .help("Export fleet-router.yaml for all running role endpoints across your serving fleet.")
            LoginItemSection(model: loginItem, endpoint: endpoint)
        }
        .controlSize(.small)
    }
}
