import SwiftUI

/// The new endpoint form: role, residency, port and key, and the review they prepare.
@MainActor @Observable
final class AddEndpointModel {
    var role: ServingRole?
    var residency: EndpointResidency = .unloadAfterIdle(seconds: EndpointResidency.defaultIdleSeconds)
    var loadOnRequest = true
    var requireKey = true
    var portText = ""
    private(set) var portError: String?

    private let supervisor: EndpointSupervisor
    private let changes: EndpointChanges
    private let freePort: () async -> Int

    init(supervisor: EndpointSupervisor, changes: EndpointChanges, freePort: (() async -> Int)? = nil) {
        self.supervisor = supervisor
        self.changes = changes
        self.freePort = freePort ?? { await supervisor.allocateFreeInternalPort() }
    }

    var isFleetFull: Bool { supervisor.fleet.slots.count >= EndpointFleetConfig.maxSlots }

    /// Smallest internal port not claimed by any slot or the Workbench API.
    var suggestedPort: Int {
        var used = Set(supervisor.fleet.slots.map(\.port))
        if let doorPort = supervisor.fleet.frontDoor?.port { used.insert(doorPort) }
        return (49152...60999).first(where: { !used.contains($0) }) ?? EndpointConfig.defaultPort
    }

    /// Roles this model can fill that no endpoint holds.
    func availableRoles(for model: LibraryModel?) -> [ServingRole] {
        guard let model else { return [] }
        return ServingRole.allCases.filter { role in
            !supervisor.fleet.slots.contains { $0.role == role } && ServingRolesPresentation.accepts(role, model)
        }
    }

    func isUnverified(_ model: LibraryModel?) -> Bool {
        model.map { !changes.appHost.isModelVerified($0.item.path) } ?? false
    }

    func isAddBlocked(_ presentation: RunPresentation, start: StartNowModel) -> Bool {
        !presentation.canAddEndpoint || supervisor.isChanging || start.options.validationError != nil || start.profileNeedsVerification
    }

    func residencyHelp(presetSelected: Bool) -> String {
        presetSelected
            ? "Residency is controlled by the selected Splash preset."
            : "Release weights after each request, unload after idle time, or keep weights resident."
    }

    func chooseResidency(_ kind: EndpointResidency.Kind) {
        residency = EndpointResidency(kind, from: residency.applied(to: .automatic))
    }

    func roleChanged() { portText = String(suggestedPort) }
    func portEdited() { portError = nil }
    func suggestPortIfEmpty() {
        if portText.isEmpty { portText = String(suggestedPort) }
    }

    /// Starts a fresh form. The first free port replaces the suggestion unless the port was edited or the form closed.
    @discardableResult
    func begin(isOpen: @escaping () -> Bool) -> Task<Void, Never> {
        requireKey = supervisor.fleet.frontDoor != nil
        let initial = suggestedPort
        portText = String(initial)
        portError = nil
        return Task {
            let free = await freePort()
            if isOpen(), portText == String(initial) {
                portText = String(free)
            }
        }
    }

    /// The change to review for the form as filled in; a rejected port sets `portError` instead.
    func prepare(start: StartNowModel) -> EndpointChangeReview? {
        let keepLoaded: Bool
        if case .keepLoaded = residency { keepLoaded = true } else { keepLoaded = false }
        let explicitPolicy = loadOnRequest && (start.runtime == "splash" ? start.selectedPreset == nil : true)
            ? residency.applied(to: .automatic)
            : nil
        switch changes.reviewAdd(model: start.selectedModel, portText: portText, suggestedPort: suggestedPort, role: role,
                                 runtime: start.runtime == "auto" ? nil : start.runtime, loadOnRequest: loadOnRequest, keepLoaded: keepLoaded,
                                 memoryPolicy: explicitPolicy, requireKey: requireKey, inference: start.options,
                                 profile: start.profile, splashPreset: start.acceptsPreset ? start.selectedPreset : nil) {
        case .noModel, .chooseRole: return nil
        case .portRejected(let message): portError = message; return nil
        case .review(let review): portError = nil; return review
        }
    }

    /// Gives the role to an unassigned endpoint already holding this model, else reviews a new endpoint on a free port.
    @discardableResult
    func assign(_ role: ServingRole, to model: LibraryModel, report: @escaping (String?) -> Void,
                onReview: @escaping (EndpointChangeReview) -> Void) -> Task<Void, Never> {
        if let existing = supervisor.fleet.slots.first(where: { $0.role == nil && ServedModelsSelection.matches($0, model: model) }) {
            report(nil)
            return Task {
                await supervisor.updateSlot(id: existing.id, modelPath: existing.modelPath, port: existing.port, role: role)
                report(supervisor.lastError)
            }
        }
        return Task {
            let port = await freePort()
            switch changes.reviewAdd(model: model, portText: "", suggestedPort: port, role: role,
                                     loadOnRequest: true, keepLoaded: false, requireKey: supervisor.fleet.frontDoor != nil) {
            case .noModel, .chooseRole: return
            case .portRejected(let message): report(message)
            case .review(let review): report(nil); onReview(review)
            }
        }
    }
}

struct AddEndpointSection: View {
    let appHost: AppHost
    @Bindable var model: AddEndpointModel
    @Bindable var start: StartNowModel
    @ObservedObject var workflow: ModelWorkflowCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    let layout: RunLayout
    let presentation: RunPresentation
    let settings: ServeInferenceSettings
    let present: (ServeView.Panel.Destination) -> Void
    let onReview: (EndpointChangeReview) -> Void

    var body: some View {
        if model.isFleetFull {
            ServeStateLabel(symbol: "square.stack.3d.up.slash", text: "Endpoint cap reached (\(EndpointFleetConfig.maxSlots)). Remove one to add another.")
        } else {
            let unverified = model.isUnverified(start.selectedModel)
            setupControls
            if unverified {
                InlineMessage(kind: .warning, text: "This model has not passed verification. Confirm only if you intend to serve it unverified.")
            }
            HStack(spacing: WorkbenchSpacing.xs) {
                Spacer(minLength: WorkbenchSpacing.xs)
                ServeAddEndpointButton(
                    title: unverified ? "Add unverified endpoint…" : "Add endpoint…",
                    helpText: presentation.addEndpointBlockedReason ?? "Review and add the model shown above as a saved endpoint.",
                    comparison: appHost.comparison,
                    baseDisabled: model.isAddBlocked(presentation, start: start)
                ) {
                    if let review = model.prepare(start: start) { onReview(review) }
                }
            }
        }
    }

    @ViewBuilder
    private var setupControls: some View {
        if layout.fitsSetupColumns {
            HStack(alignment: .top, spacing: WorkbenchSpacing.lg) {
                loadColumn.frame(width: RunLayout.loadColumnWidth, alignment: .topLeading)
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) { settings }
                    .frame(minWidth: RunLayout.inferenceColumnMinimum, maxWidth: 620, alignment: .topLeading)
            }
        } else {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                loadColumn
                settings
            }
        }
    }

    /// Load and server settings for a new endpoint, then the runtime's experimental features.
    private var loadColumn: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            loadCard
            ServingExperimentalCard(
                options: $start.options,
                context: start.context,
                activeSplashPresetName: start.selectedPreset?.name,
                activeStrataProfileName: workflow.servingProfile?.name,
                onEditSplashPreset: start.showsPresetPicker ? {
                    present(.splashEditor(existing: start.selectedPreset, slotID: nil))
                } : nil
            )
            .modifier(ServeProfileActivityGate(profiles: appHost.servingProfiles, serveInFlight: workflow.isServeSubmissionInFlight))
        }
    }

    private var loadCard: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Label("Load & identity", systemImage: "memorychip").font(WorkbenchTypography.cardTitle)
            LabeledContent("Runtime") {
                Picker("Runtime", selection: $start.runtime) {
                    Text("Automatic").tag("auto")
                    Text("Splash").tag("splash")
                    Text("MLX-LM").tag("mlx_lm")
                    Text("MLX-VLM").tag("mlx-vlm")
                    Text("Strata").tag("strata")
                }
                .labelsHidden()
                .disabled(workflow.servingProfile != nil)
                .accessibilityIdentifier("serve-new-slot-runtime")
            }
            let availableRoles = model.availableRoles(for: start.selectedModel)
            if !availableRoles.isEmpty {
                LabeledContent("Role") {
                    Picker("Role", selection: $model.role) {
                        Text("Unassigned").tag(ServingRole?.none)
                        ForEach(availableRoles) { role in
                            Text(role.title).tag(Optional(role))
                        }
                    }
                    .labelsHidden()
                    .onChange(of: model.role) { _, _ in
                        model.roleChanged()
                    }
                    .accessibilityIdentifier("serve-new-slot-role")
                }
            }
            let apiPort = endpoint.fleet.frontDoor?.port ?? ServingRole.workbenchAPIDefaultPort
            Text("Served via Workbench API (http://127.0.0.1:\(apiPort)/v1)")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
            DisclosureGroup("Internal backend port") {
                portField
            }
            .font(WorkbenchTypography.secondary)
            if let portError = model.portError {
                Text(portError).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
            }
            loadToggle
            if model.loadOnRequest {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    Text("Residency").font(WorkbenchTypography.label)
                    Picker("Residency", selection: Binding(get: { model.residency.kind }, set: { kind in
                        model.chooseResidency(kind)
                    })) {
                        ForEach(EndpointResidency.Kind.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("serve-model-residency")
                    if case .unloadAfterIdle(let seconds) = model.residency {
                        Picker("Idle unload", selection: Binding(get: { seconds }, set: { value in
                            model.residency = .unloadAfterIdle(seconds: value)
                        })) {
                            ForEach(EndpointResidency.idleChoices, id: \.self) { Text(EndpointResidency.duration($0)).tag($0) }
                        }
                        .labelsHidden()
                    }
                }
                .disabled(start.selectedPreset != nil)
                .help(model.residencyHelp(presetSelected: start.selectedPreset != nil))
            }
            Toggle("Require API key", isOn: $model.requireKey)
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("serve-model-authentication")
                .help("Only clients with this key can use inference. The endpoint stays on loopback; the key is saved in Keychain when you confirm.")
        }
        .padding(WorkbenchSpacing.md)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
    }

    @ViewBuilder
    private var portField: some View {
        LabeledContent("Port") {
            TextField("Port", text: $model.portText)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: WorkbenchSize.Run.portField)
                .onChange(of: model.portText) { _, _ in model.portEdited() }
        }
    }

    private var loadToggle: some View {
        Toggle("Load on request", isOn: $model.loadOnRequest)
            .toggleStyle(.checkbox)
            .frame(minWidth: WorkbenchSize.Run.loadToggle, alignment: .leading)
            .help("Start a reachable endpoint now; load the selected local model on the first inference request.")
    }
}
