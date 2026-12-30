import SwiftUI

/// The launch choices for the selected model: mode, runtime, port, inference options and Splash preset.
@MainActor @Observable
final class StartNowModel {
    var mode = ServeView.ServeMode.saveEndpoint
    var runtime = "auto"
    var options = LocalInferenceOptions()
    var portText = ""
    var selectedPresetName = ""
    private(set) var presets: [SplashPreset] = []
    private(set) var presetError: String?
    private(set) var openingExisting = false
    private var loadedPresets = false

    private let workflow: ModelWorkflowCoordinator
    private let model: () -> LibraryModel?
    private let chip: () -> String?
    private let isVerifyingProfile: () -> Bool
    private let loadPresetList: () async throws -> [SplashPreset]

    init(workflow: ModelWorkflowCoordinator,
         model: @escaping () -> LibraryModel?,
         chip: @escaping () -> String?,
         isVerifyingProfile: @escaping () -> Bool,
         loadPresetList: @escaping () async throws -> [SplashPreset]) {
        self.workflow = workflow
        self.model = model
        self.chip = chip
        self.isVerifyingProfile = isVerifyingProfile
        self.loadPresetList = loadPresetList
    }

    var selectedModel: LibraryModel? { model() }
    var profile: ServingProfile? { workflow.servingProfile }
    var portInput: RunPortInput { RunPortInput(portText) }
    var selectedPreset: SplashPreset? { presets.first { $0.name == selectedPresetName } }

    var presentation: RunPresentation {
        RunPresentation(
            workflow: workflow.workflow,
            model: selectedModel,
            servers: workflow.servers,
            serveInFlight: workflow.isServeSubmissionInFlight
        )
    }

    var context: ServingInferenceContext {
        let selectedRuntime = (mode == .startNow || runtime != "auto")
            ? runtime
            : ServingInferenceContext.savedEndpointOverride(model: selectedModel, presetSelected: selectedPreset != nil, profile: profile)
        return ServingInferenceContext.resolve(model: selectedModel, override: selectedRuntime, profile: profile, chip: chip())
    }

    var modeCaption: String {
        mode == .startNow ? "Starts one server for this model now."
            : "Keeps a stable port that restarts with Workbench and can load on request."
    }

    var nonServableText: String {
        selectedModel?.item.isCompanion == true
            ? "A vision projector runs only beside its matching base model."
            : "\(selectedModel?.item.task?.type.title ?? "This kind of") models are not served. Use them from the Library inspector."
    }

    /// Whether the launch settings accept a saved Splash preset.
    var acceptsPreset: Bool {
        runtime == "splash" || context.isSplash || ServingInferenceContext.supportsSavedSplashPreset(model: selectedModel, profile: profile)
    }
    var showsPresetPicker: Bool { mode == .saveEndpoint && acceptsPreset }
    var profileNeedsVerification: Bool { profile.map { !$0.hasPassedVerification } ?? false }

    /// Preview and confirm stay off while a launch is in flight or a setting is invalid.
    var isServeBlocked: Bool {
        workflow.isServeSubmissionInFlight || portInput.error != nil
            || options.validationError != nil || profileNeedsVerification || isVerifyingProfile()
    }

    func showsSharedPrefixCache(loadOnRequest: Bool, requireKey: Bool) -> Bool {
        mode == .saveEndpoint && loadOnRequest && requireKey && selectedPreset == nil && profile == nil
            && !context.isStrata && !context.isSplash
    }

    func loadPresets(force: Bool = false) async {
        guard force || !loadedPresets else { return }
        do {
            presets = try await loadPresetList()
            loadedPresets = true
            presetError = nil
        } catch {
            presetError = AppHost.render(error)
        }
    }

    func modelChanged() {
        selectedPresetName = ""
        runtime = "auto"
    }

    func presetChanged(to name: String) {
        if !name.isEmpty { options.sharedPrefixCacheMiB = nil }
        settingsChanged()
    }

    func loadOnRequestChanged(to enabled: Bool) {
        if !enabled { clearLoadOnRequestOptions() }
    }

    func requireKeyChanged(to required: Bool) {
        if !required { options.sharedPrefixCacheMiB = nil }
    }

    func modeChanged(to value: ServeView.ServeMode) {
        if value == .startNow { clearLoadOnRequestOptions() }
        settingsChanged()
    }

    /// Drops options the current runtime cannot use and voids the reviewed launch.
    func settingsChanged() {
        profileChanged()
        workflow.invalidateServePreview()
    }

    func profileChanged() { options = context.normalized(options) }

    private func clearLoadOnRequestOptions() {
        options.clearRequestDefaults()
        options.sharedPrefixCacheMiB = nil
    }

    func preview() {
        let presentation = presentation
        guard portInput.error == nil, presentation.canPreview || !workflow.existingServers.isEmpty else { return }
        if presentation.canPrepareSelection {
            guard let model = selectedModel else { return }
            workflow.prepareServe(model: model)
        }
        guard self.presentation.selectedCompletedModel != nil else { return }
        let port = portInput.port
        let runtime = runtime
        let options = options
        Task { await workflow.previewServe(runtime: runtime, port: port, m5Prefill: options.m5Prefill, promptLookup: options.promptLookup, visionCache: options.visionCache, thinkingOff: options.thinkingOff, maximumTokens: options.maximumTokens) }
    }

    func confirm(onRunning: @escaping () -> Void) {
        guard portInput.error == nil else { return }
        let port = portInput.port
        let runtime = runtime
        let options = options
        Task {
            await workflow.confirmServe(runtime: runtime, port: port, m5Prefill: options.m5Prefill, promptLookup: options.promptLookup, visionCache: options.visionCache, thinkingOff: options.thinkingOff, maximumTokens: options.maximumTokens)
            if workflow.workflow.serveState == .running { onRunning() }
        }
    }

    /// Runs one lookup of an existing endpoint at a time.
    func openExisting(_ open: () async -> Void) async {
        guard !openingExisting else { return }
        openingExisting = true
        defer { openingExisting = false }
        await open()
    }
}

struct StartNowSection: View {
    let appHost: AppHost
    @Bindable var model: StartNowModel
    let newEndpoint: AddEndpointModel
    @ObservedObject var workflow: ModelWorkflowCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    let viewportWidth: CGFloat
    let shownPath: String?
    let present: (ServeView.Panel.Destination) -> Void
    let onReview: (EndpointChangeReview) -> Void
    let onOpenExisting: (ServerInfo) async -> Void
    let onRouteSelection: (AppRoute) -> Void
    @Environment(\.isRouteActive) private var isRouteActive

    private var layout: RunLayout { RunLayout(viewportWidth: viewportWidth) }

    var body: some View {
        let presentation = model.presentation
        WorkbenchSurface() {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                SectionTitle(text: "Endpoint setup")
                if let selected = model.selectedModel { modelHeader(selected) }
                if presentation.canAddEndpoint { modePicker }
                if model.mode == .saveEndpoint && presentation.canAddEndpoint {
                    AddEndpointSection(appHost: appHost, model: newEndpoint, start: model, workflow: workflow, endpoint: endpoint,
                                       layout: layout, presentation: presentation, settings: inferenceSettings,
                                       present: present, onReview: onReview)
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

    private var inferenceSettings: ServeInferenceSettings {
        ServeInferenceSettings(appHost: appHost, model: model, newEndpoint: newEndpoint, workflow: workflow, endpoint: endpoint,
                               shownPath: shownPath, present: present, onRouteSelection: onRouteSelection)
    }

    private var modePicker: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            if viewportWidth >= 560 {
                HStack(spacing: WorkbenchSpacing.sm) { modeSelector; modeCaption }
            } else {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) { modeSelector; modeCaption }
            }
        }
    }

    private var modeSelector: some View {
        Picker("Mode", selection: $model.mode) {
            ForEach(ServeView.ServeMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .fixedSize()
        .accessibilityLabel("Serve mode")
    }

    private var modeCaption: some View {
        Text(model.modeCaption)
            .font(WorkbenchTypography.secondary)
            .foregroundStyle(WorkbenchColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func startNowControls(_ presentation: RunPresentation) -> some View {
        Group {
            switch presentation.stage {
                case .noModel:
                    ServeStateLabel(symbol: "tray", text: "Select a completed, ready MLX model from Library or Activity before running it.")
                    Button("Open Library") { onRouteSelection(.library) }
                        .buttonStyle(.bordered)
                case .nonServable:
                    ServeStateLabel(symbol: "nosign", text: model.nonServableText)
                    Button("Open Library") {
                        if let selectedModel = model.selectedModel { appHost.handoffs.send(LibraryRevealRequest(modelPath: selectedModel.item.path), as: .revealModel) }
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
        if !workflow.existingServers.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("This model is already serving").font(WorkbenchTypography.emphasis)
                Text("The existing endpoint keeps its own settings.").font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                ForEach(Array(workflow.existingServers.enumerated()), id: \.offset) { _, server in
                    HStack {
                        Text("\(server.runtime ?? "Runtime unavailable") · port \(server.port.map(String.init) ?? "—") · Running")
                        Spacer()
                        Button("Open existing endpoint") { Task { await onOpenExisting(server) } }
                            .buttonStyle(.workbenchPrimary).disabled(model.openingExisting)
                            .accessibilityIdentifier("open-existing-endpoint")
                    }
                }
            }.accessibilityIdentifier("existing-serving-endpoints")
        }
        inferenceSettings
        if let error = model.portInput.error {
            Text(error).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.failure)
        }
    }

    @ViewBuilder
    private func stateWords(_ presentation: RunPresentation) -> some View {
        if workflow.existingServers.isEmpty, let words = presentation.stateWords {
            Text(words)
                .font(WorkbenchTypography.label)
                .foregroundStyle(WorkbenchColor.muted)
                .livePulse(presentation.stage == .starting && isRouteActive)
        }
    }

    @ViewBuilder
    private var launchFields: some View {
        let fields = Group {
            Picker("Runtime", selection: $model.runtime) {
                Text("Automatic").tag("auto")
                Text("Text · MLX-LM").tag("mlx_lm")
                Text("Vision · MLX-VLM").tag("mlx-vlm")
                Text("Text · Splash").tag("splash")
                Text("Text · Strata").tag("strata")
            }
            .frame(width: WorkbenchSize.Run.runtimeWidth)
            .disabled(workflow.servingProfile != nil)
            TextField("Port", text: $model.portText, prompt: Text("Optional"))
                .textFieldStyle(.roundedBorder)
                .frame(width: WorkbenchSize.Run.portField)
                .accessibilityLabel("Serving port")
            RunContextControl(
                resources: appHost.resources,
                model: model.selectedModel,
                hardware: appHost.hardwareProfile,
                reserveGB: appHost.config.fitReserveGB
            )
        }
        if layout.isCompact {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { fields }
        } else {
            HStack(spacing: WorkbenchSpacing.sm) { fields }
        }
    }

    @ViewBuilder
    private func serveActions(_ presentation: RunPresentation) -> some View {
        let busy = model.isServeBlocked
        // Exactly one action is armed at a time: preview until the intent is
        // ready to confirm, then confirm.
        if !workflow.existingServers.isEmpty {
            Button("Check again", action: model.preview).buttonStyle(.bordered).disabled(busy || model.openingExisting)
        } else if presentation.canConfirm {
            Button("Preview serve", action: model.preview)
                .buttonStyle(.bordered)
                .disabled(!presentation.canPreview || busy)
            Button("Confirm and run", action: confirm)
                .buttonStyle(.workbenchPrimary)
                .disabled(busy)
        } else if presentation.canPreview {
            Button("Preview serve", action: model.preview)
                .buttonStyle(.workbenchPrimary)
                .disabled(busy)
            Button("Confirm and run", action: confirm)
                .buttonStyle(.bordered)
                .disabled(true)
        } else {
            Button("Preview serve", action: model.preview)
                .buttonStyle(.bordered)
                .disabled(true)
            Button("Confirm and run", action: confirm)
                .buttonStyle(.bordered)
                .disabled(true)
        }
    }

    private func confirm() { model.confirm { onRouteSelection(.activity) } }
}

/// Inference, shared prefix cache, Splash preset and Strata profile settings for the model being set up.
struct ServeInferenceSettings: View {
    let appHost: AppHost
    @Bindable var model: StartNowModel
    let newEndpoint: AddEndpointModel
    @ObservedObject var workflow: ModelWorkflowCoordinator
    @ObservedObject var endpoint: EndpointSupervisor
    let shownPath: String?
    let present: (ServeView.Panel.Destination) -> Void
    let onRouteSelection: (AppRoute) -> Void

    var body: some View {
        ServingInferenceControls(options: $model.options, context: model.context, allowRequestDefaults: model.mode == .saveEndpoint && newEndpoint.loadOnRequest,
                                 showsAcceleration: model.mode != .saveEndpoint, modelPath: model.selectedModel?.item.path)
            .modifier(ServeProfileActivityGate(profiles: appHost.servingProfiles, serveInFlight: workflow.isServeSubmissionInFlight))
        if model.showsSharedPrefixCache(loadOnRequest: newEndpoint.loadOnRequest, requireKey: newEndpoint.requireKey) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Toggle("Shared prefix cache (MLX-LM)", isOn: Binding(
                        get: { model.options.sharedPrefixCacheMiB != nil },
                        set: { enabled in model.options.sharedPrefixCacheMiB = enabled ? 256 : nil }
                    ))
                    .toggleStyle(.checkbox)
                    .disabled(model.options.accelerationRequested || !model.options.systemPrompt.isEmpty)
                    if let mib = model.options.sharedPrefixCacheMiB {
                        Picker("Budget", selection: Binding(
                            get: { mib },
                            set: { model.options.sharedPrefixCacheMiB = $0 }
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
        if model.showsPresetPicker {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Picker("Splash preset", selection: $model.selectedPresetName) {
                        Text("Default settings").tag("")
                        ForEach(model.presets) { preset in Text(preset.name).tag(preset.name) }
                    }
                    if let preset = model.selectedPreset {
                        Button("Edit…") { present(.splashEditor(existing: preset, slotID: nil)) }
                    }
                    Button("New preset…") { present(.splashEditor(existing: nil, slotID: nil)) }
                }
                if let preset = model.selectedPreset {
                    Text(preset.summary).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let presetError = model.presetError { InlineMessage(kind: .warning, text: presetError) }
            }
        }
        if model.context.isStrata {
            ServingProfileControls(profiles: appHost.servingProfiles, workflow: workflow, endpoint: endpoint,
                modelPath: shownPath, onCompare: { setup in
                    guard appHost.comparison.activeRunID == nil, !appHost.comparison.savingPromptSet else {
                        return "Wait for the current comparison or prompt-set save to finish."
                    }
                    appHost.handoffs.send(setup, as: .compareServingProfiles)
                    onRouteSelection(.compare)
                    return nil
                }, onPrepareModel: {
                    if let selectedModel = model.selectedModel { workflow.prepareServe(model: selectedModel) }
                })
        }
        ServingInferenceEvidenceView(rows: workflow.inferenceEvidence)
    }
}
