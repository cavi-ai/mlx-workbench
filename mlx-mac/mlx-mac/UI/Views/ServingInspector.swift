import AppKit
import SwiftUI

/// The valid loopback port range for an endpoint.
enum ServingPortBounds {
    static let range = 1...65535
}

/// Section list and one-line captions for the Serving inspector. Ranges come from `LocalInferenceBounds`.
enum ServingInspectorPresentation {
    enum Section: String, CaseIterable, Identifiable {
        case status, load, inference, acceleration, access, tasks
        var id: String { rawValue }
        var title: String {
            switch self {
            case .acceleration: return "Runtime options"
            case .access: return "Server"
            default: return rawValue.capitalized
            }
        }
    }

    /// One case per `LocalInferenceOptions` field surfaced in Serving controls.
    enum Field: String, CaseIterable {
        case m5Prefill, promptLookup, visionCache, thinkingOff, maximumTokens, systemPrompt, temperature, topP, topK, minP, repetitionPenalty, presencePenalty, frequencyPenalty, seed, sharedPrefixCacheMiB, sharedPrefixScheduling, ssdMoEExpertMemoryGB, visionPrefixCacheGiB, splashMaxMemoryGB, splashMaxContextTokens, splashTuning
    }

    enum Control: String, CaseIterable {
        case runtime, splashPreset, loadOnRequest, memoryPolicy, idleUnload, keepLoaded, releaseAfterRequest, port, requireKey
    }

    /// Chat roles (and an unassigned endpoint) tune inference; typed roles run tasks.
    static func sections(for role: ServingRole?, typedTasks: Bool = false) -> [Section] {
        let chat = !typedTasks && (role?.isChat ?? true)
        return chat ? [.status, .load, .inference, .acceleration, .access] : [.status, .load, .access, .tasks]
    }

    enum RecoveryAction: String, Equatable, CaseIterable {
        case switchToSplash, restart, disable, revealLog, openHealth, remove

        var title: String {
            switch self {
            case .switchToSplash: return "Switch to Splash & restart"
            case .restart: return "Restart server"
            case .disable: return "Disable"
            case .revealLog: return "Reveal log"
            case .openHealth: return "Open Health"
            case .remove: return "Remove…"
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .switchToSplash: return "serving-switch-splash"
            case .restart: return "serving-restart-server"
            case .disable: return "serving-disable-server"
            case .revealLog: return "serving-reveal-log"
            case .openHealth: return "serving-open-health"
            case .remove: return "serving-attention-remove-server"
            }
        }

        var isPrimary: Bool {
            switch self {
            case .switchToSplash, .restart, .disable: return true
            case .revealLog, .openHealth, .remove: return false
            }
        }
    }

    static func needsBackendHelp(_ reason: String) -> Bool {
        reason.localizedCaseInsensitiveContains("backend")
            || reason.localizedCaseInsensitiveContains("architecture")
            || reason.localizedCaseInsensitiveContains("unsupported")
    }

    /// Recovery commands for a failed or attention slot. Empty when the row is healthy.
    static func recoveryActions(slot: EndpointSlot, reason: String?, logPath: String?) -> [RecoveryAction] {
        guard let reason, !reason.isEmpty else { return [] }
        var actions: [RecoveryAction] = []
        let backendHelp = needsBackendHelp(reason)
        if backendHelp && !slot.isTrainedAdapter && slot.runtime != "splash" {
            actions.append(.switchToSplash)
        }
        actions.append(.restart)
        if slot.enabled { actions.append(.disable) }
        if logPath != nil { actions.append(.revealLog) }
        if backendHelp { actions.append(.openHealth) }
        actions.append(.remove)
        return actions
    }

    /// Plain-English explanation shown on hover; it ends with the accepted range.
    static func caption(_ field: Field) -> String {
        typealias Bounds = LocalInferenceBounds
        switch field {
        case .m5Prefill: return "M5 prompt processing: reads long prompts faster on an Apple M5 with Q4 models. Other models use the standard path."
        case .promptLookup: return "Prompt lookup decoding: copies matching text from the prompt instead of writing it word by word, which speeds up code edits and rewrites. Requests run one at a time."
        case .visionCache: return "Image feature reuse: remembers what the model saw in an image, so follow-up questions about the same image answer faster."
        case .thinkingOff: return "Reasoning: whether the model thinks step by step before it answers. Off answers sooner and shorter, on models whose chat template supports it."
        case .maximumTokens: return "Max response tokens: how long an answer can get when a client sets no limit. A token is about three quarters of a word. Range \(Bounds.text(Bounds.maximumTokens))."
        case .systemPrompt: return "System prompt: standing instructions the model reads before every conversation, used when a client sends none. Up to \(Bounds.systemPromptBytesText) UTF-8 bytes."
        case .temperature: return "Temperature: how adventurous word choice is. Lower gives focused, repeatable answers; higher gives more varied ones. Used when a client sends none; range \(Bounds.text(Bounds.temperature))."
        case .topP: return "Top-p: keeps only the most likely next words whose chances add up to this share. Lower is safer; 1 keeps every option. Used when a client sends none; range \(Bounds.text(Bounds.topP))."
        case .topK: return "Top-k: limits candidate tokens at each step to the k highest-scoring choices. 0 disables top-k filtering. Range \(Bounds.text(Bounds.topK))."
        case .minP: return "Min-p: drops unlikely tokens whose probability falls below this fraction of the top token's probability. Helps keep high-temperature sampling coherent. Range \(Bounds.text(Bounds.minP))."
        case .repetitionPenalty: return "Repetition penalty: penalizes tokens that already appeared in the prompt or reply. 1 disables penalty; higher values discourage loops. Range \(Bounds.text(Bounds.repetitionPenalty))."
        case .presencePenalty: return "Presence penalty: subtracts a flat score from any token that has already appeared at least once, encouraging new topics. Range \(Bounds.text(Bounds.presencePenalty))."
        case .frequencyPenalty: return "Frequency penalty: penalizes tokens proportionally to how often they have already appeared, curbing verbatim repetition. Range \(Bounds.text(Bounds.frequencyPenalty))."
        case .seed: return "Seed: fixes pseudo-random sampling when supported by the runtime for repeatable outputs. Range \(Bounds.text(Bounds.seed))."
        case .sharedPrefixCacheMiB: return "Shared prefix cache: remembers the start of prompts that repeat, such as one long system prompt, so keyed MLX-LM endpoints answer sooner. Budget \(Bounds.text(Bounds.sharedPrefixCacheMiB)) MiB."
        case .sharedPrefixScheduling: return ServingRuntimeHelp.prefixScheduling
        case .ssdMoEExpertMemoryGB: return ServingRuntimeHelp.ssdMoEExpertMemory
        case .visionPrefixCacheGiB: return ServingRuntimeHelp.visionPrefixCache
        case .splashMaxMemoryGB: return ServingRuntimeHelp.memoryCeiling
        case .splashMaxContextTokens: return ServingRuntimeHelp.contextLimit
        case .splashTuning: return ServingRuntimeHelp.splash
        }
    }

    /// Inference edits differ from what the endpoint serves with (its options resolved against the model default).
    static func hasUnsavedEdits(_ options: LocalInferenceOptions, effective slot: EndpointSlot) -> Bool {
        options != slot.inferenceOptions
    }

    static func caption(_ control: Control) -> String {
        switch control {
        case .runtime: return "Engine that serves this model; changing it restarts the endpoint."
        case .splashPreset: return "Splash launch and memory settings; review a preset to change them."
        case .loadOnRequest: return "Keeps the endpoint reachable without resident weights; changing it restarts the endpoint."
        case .memoryPolicy: return "Checks free memory before loading; estimates can differ from actual use."
        case .idleUnload: return "Unloads the weights after this long without requests."
        case .keepLoaded: return "Prevents the automatic unload after the first request; manual unload stays available."
        case .releaseAfterRequest: return "Unloads the weights after every request."
        case .port: return "Loopback port from \(ServingPortBounds.range.lowerBound) to \(ServingPortBounds.range.upperBound); stop the server to change it."
        case .requireKey: return "Requires an API key on every request; stop the server to change it."
        }
    }

    struct ColumnPlan: Equatable {
        let leading: [Section]
        let trailing: [Section]
    }

    /// Packs body sections greedily across two columns using approximate heights
    /// so heavy sections (`Load` and `Inference`) sit side-by-side instead of
    /// leaving a void below a lone `Server` card.
    static func balancedColumns(for sections: [Section], isRunning: Bool) -> ColumnPlan {
        let body = sections.filter { $0 != .status && $0 != .acceleration }
        guard !body.isEmpty else { return ColumnPlan(leading: [], trailing: []) }
        func weight(_ section: Section) -> Int {
            switch section {
            case .load: return 6
            case .inference: return 6
            case .tasks: return 6
            case .access: return isRunning ? 4 : 2
            case .status, .acceleration: return 2
            }
        }
        var leading: [Section] = []
        var trailing: [Section] = []
        var leadingWeight = 0
        var trailingWeight = 0
        let ordered = body.enumerated().sorted { lhs, rhs in
            let wl = weight(lhs.element), wr = weight(rhs.element)
            return wl == wr ? lhs.offset < rhs.offset : wl > wr
        }.map(\.element)
        for section in ordered {
            if leadingWeight <= trailingWeight {
                leading.append(section)
                leadingWeight += weight(section)
            } else {
                trailing.append(section)
                trailingWeight += weight(section)
            }
        }
        return ColumnPlan(leading: leading, trailing: trailing)
    }
}

/// How long a load-on-request endpoint keeps its weights, as one choice over `EndpointMemoryPolicy`.
enum EndpointResidency: Hashable {
    case releaseAfterRequest, keepLoaded, unloadAfterIdle(seconds: Int)

    enum Kind: String, CaseIterable, Identifiable {
        case releaseAfterRequest, keepLoaded, unloadAfterIdle
        var id: String { rawValue }
        var title: String {
            switch self {
            case .releaseAfterRequest: return "Release weights after each request"
            case .keepLoaded: return "Keep loaded"
            case .unloadAfterIdle: return "Unload after idle"
            }
        }
    }

    static let idleChoices = [0, 60, 120, 300, 600, 1800, 3600]
    static let defaultIdleSeconds = 600

    init(_ policy: EndpointMemoryPolicy) {
        if policy.releaseAfterRequest == true { self = .releaseAfterRequest }
        else if policy.keepLoaded { self = .keepLoaded }
        else { self = .unloadAfterIdle(seconds: policy.idleTimeoutSeconds) }
    }

    /// Switching to idle unload from a policy without an idle time starts at ten minutes.
    init(_ kind: Kind, from policy: EndpointMemoryPolicy) {
        switch kind {
        case .releaseAfterRequest: self = .releaseAfterRequest
        case .keepLoaded: self = .keepLoaded
        case .unloadAfterIdle: self = .unloadAfterIdle(seconds: policy.idleTimeoutSeconds > 0 ? policy.idleTimeoutSeconds : Self.defaultIdleSeconds)
        }
    }

    var kind: Kind {
        switch self {
        case .releaseAfterRequest: return .releaseAfterRequest
        case .keepLoaded: return .keepLoaded
        case .unloadAfterIdle: return .unloadAfterIdle
        }
    }

    /// The policy with this residency; headroom, budget, context and execution wait are kept.
    func applied(to policy: EndpointMemoryPolicy) -> EndpointMemoryPolicy {
        var result = policy
        switch self {
        case .releaseAfterRequest:
            result.releaseAfterRequest = true; result.keepLoaded = false; result.idleTimeoutSeconds = 0
        case .keepLoaded:
            result.keepLoaded = true; result.unloadUnderPressure = nil
            if result.releaseAfterRequest == true { result.releaseAfterRequest = false }
        case .unloadAfterIdle(let seconds):
            result.keepLoaded = false; result.idleTimeoutSeconds = seconds
            if result.releaseAfterRequest == true { result.releaseAfterRequest = false }
        }
        return result
    }

    var title: String {
        switch self {
        case .unloadAfterIdle(let seconds): return seconds == 0 ? "Never unload when idle" : "Unload after \(Self.duration(seconds)) idle"
        default: return kind.title
        }
    }

    static func duration(_ seconds: Int) -> String {
        switch seconds {
        case 0: return "Never"
        case 3600: return "1 hour"
        case 60: return "1 minute"
        case let value where value % 3600 == 0: return "\(value / 3600) hours"
        case let value where value % 60 == 0: return "\(value / 60) minutes"
        default: return "\(seconds) seconds"
        }
    }
}

struct ServingCaption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A discovery response describes what the endpoint advertises. Only the runtime status
/// can report the effective context of the loaded worker.
struct AdvertisedModelContext: Decodable {
    struct Model: Decodable {
        let id: String
        let contextLength: Int?
        let maximumModelLength: Int?

        enum CodingKeys: String, CodingKey {
            case id
            case contextLength = "context_length"
            case maximumModelLength = "max_model_len"
        }
    }

    let data: [Model]

    func tokens(for identity: String) -> Int? {
        let matches = data.filter { $0.id == identity }
        guard matches.count == 1, let model = matches.first,
              let tokens = model.contextLength ?? model.maximumModelLength, tokens > 0,
              model.maximumModelLength == nil || model.maximumModelLength == tokens else { return nil }
        return tokens
    }
}

struct SplashContextRows: View {
    let server: ServerInfo
    let isActive: Bool
    @State private var latest: AdvertisedContext?

    private struct Probe: Equatable {
        let port: Int
        let identity: String
        let pid: Int?
        let processStartedAt: String?
    }

    private struct AdvertisedContext {
        let probe: Probe
        let tokens: Int
    }

    private var probe: Probe? {
        guard isActive, server.state == "running", server.apiKeySHA256 == nil,
              server.splashEffectiveContextTokens == nil,
              let port = server.port, ServingPortBounds.range.contains(port) else { return nil }
        return Probe(port: port, identity: server.modelIdentity, pid: server.pid, processStartedAt: server.processStartedAt)
    }

    var body: some View {
        let observed = probe
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if let effective = server.splashEffectiveContextTokens {
                LabeledContent("Effective context", value: "\(effective.formatted()) tokens")
            } else if let latest, latest.probe == observed {
                LabeledContent("Advertised context", value: "\(latest.tokens.formatted()) tokens")
            }
            if let configured = server.splashConfiguredContextTokens {
                LabeledContent("Configured context", value: "\(configured.formatted()) tokens")
            }
            if let memory = server.splashLaunchMemoryGB {
                LabeledContent("Launch memory limit", value: "\(memory.formatted()) GB")
            }
            if let draft = server.splashLaunchDraftPath {
                LabeledContent("Draft model", value: URL(fileURLWithPath: draft).lastPathComponent)
                    .help(draft)
            }
        }
        .task(id: observed) {
            guard let observed else { return }
            if latest?.probe == observed { return }
            let host = ModelHost(name: "Splash", provider: .openAICompatible, baseURL: "http://127.0.0.1:\(observed.port)")
            guard let data = try? await HostHTTPClient().request(host: host, path: "v1/models", token: nil,
                      maximumBytes: 1_048_576, timeout: 3), !Task.isCancelled,
                  let inventory = try? JSONDecoder().decode(AdvertisedModelContext.self, from: data),
                  let tokens = inventory.tokens(for: observed.identity) else { return }
            latest = AdvertisedContext(probe: observed, tokens: tokens)
        }
    }
}

/// The selected row's settings as grouped sections. Inference edits keep the preview, recheck and confirm path.
struct ServingInspector<Content: View>: View {
    typealias Section = ServingInspectorPresentation.Section
    typealias Field = ServingInspectorPresentation.Field

    let sections: [Section]
    @ObservedObject var endpoint: EndpointSupervisor
    let slot: EndpointSlot?
    let context: ServingInferenceContext
    var onManageProfile: ((ServingProfile) -> Void)? = nil
    var onEditSplashPreset: (() -> Void)? = nil
    var onManageStrataProfiles: (() -> Void)? = nil
    @ViewBuilder let content: (Section) -> Content

    @Environment(\.workbenchViewport) private var viewport
    @State private var options: LocalInferenceOptions
    @State private var preview: EndpointInferencePreview?
    @State private var defaultsPreview: ModelDefaultsChangePreview?
    @State private var busy = false
    @State private var error: String?
    @State private var showsPresets = false
    @State private var editingProfile: ServingSettingsProfile? = nil
    @State private var profileError: String? = nil

    init(sections: [Section], endpoint: EndpointSupervisor, slot: EndpointSlot?, context: ServingInferenceContext,
         onManageProfile: ((ServingProfile) -> Void)? = nil,
         onEditSplashPreset: (() -> Void)? = nil,
         onManageStrataProfiles: (() -> Void)? = nil,
         @ViewBuilder content: @escaping (Section) -> Content) {
        self.sections = sections
        self.endpoint = endpoint
        self.slot = slot
        self.context = context
        self.onManageProfile = onManageProfile
        self.onEditSplashPreset = onEditSplashPreset
        self.onManageStrataProfiles = onManageStrataProfiles
        self.content = content
        _options = State(initialValue: slot.map { endpoint.displayedSlot($0).inferenceOptions } ?? .init())
    }

    var body: some View {
        let twoColumn = viewport.width >= WorkbenchSize.Run.inspectorTwoColumnWidth
        let effectiveSlot = slot.map { endpoint.displayedSlot($0) }
        let edited = effectiveSlot.map { ServingInspectorPresentation.hasUnsavedEdits(options, effective: $0) } ?? false
        let isRunning = slot.map {
            if case .running = endpoint.slotStates[$0.id] { return true }
            return false
        } ?? false
        let columnPlan = ServingInspectorPresentation.balancedColumns(for: sections, isRunning: isRunning)
        let showInferenceReview = slot != nil && effectiveSlot != nil && (sections.contains(.inference) || sections.contains(.acceleration))
            && (!(slot?.enabled ?? true) || error != nil || preview != nil || edited || options.validationError != nil)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
            sectionStack([.status])
            if twoColumn {
                HStack(alignment: .top, spacing: WorkbenchSpacing.lg) {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                        sectionStack(columnPlan.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
                        sectionStack(columnPlan.trailing)
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                sectionStack([.load, .inference, .access, .tasks])
            }
            if sections.contains(.acceleration) {
                sectionStack([.acceleration])
            }
            if showInferenceReview, let slot, let effectiveSlot {
                inferenceReview(slot, effective: effectiveSlot, edited: edited)
            }
            if let slot {
                let savedCount = endpoint.settingsProfiles(for: slot.modelPath).count
                DisclosureGroup(isExpanded: $showsPresets) {
                    if showsPresets {
                        let manageProfiles = onManageStrataProfiles ?? slot.servingProfile.flatMap { profile in
                            onManageProfile.map { callback in { callback(profile) } }
                        }
                        ServingConfigurationPanel(
                            endpoint: endpoint,
                            slot: slot,
                            currentOptions: options,
                            editingProfile: editingProfile,
                            onEditProfile: { profile in
                                profileError = nil
                                editingProfile = profile
                                options = profile.settings.inference
                            },
                            onFinishEditingProfile: { editingProfile = nil },
                            onEditSplashPreset: onEditSplashPreset,
                            onManageStrataProfiles: manageProfiles
                        )
                        .padding(.top, WorkbenchSpacing.sm)
                    }
                } label: {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Text("Saved profiles & JSON").font(WorkbenchTypography.emphasis)
                        if savedCount > 0 {
                            Text("\(savedCount)")
                                .font(WorkbenchTypography.metadata)
                                .monospacedDigit()
                                .foregroundStyle(WorkbenchColor.ink)
                                .padding(.horizontal, WorkbenchSpacing.xs)
                                .padding(.vertical, WorkbenchSpacing.xxxs)
                                .background(WorkbenchColor.surface, in: Capsule())
                        }
                        if let editingProfile {
                            Text("Editing \(editingProfile.name)")
                                .font(WorkbenchTypography.metadata)
                                .foregroundStyle(WorkbenchColor.accent)
                        }
                    }
                }
                .accessibilityIdentifier("serving-advanced-settings")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: options) { _, _ in preview = nil; error = nil; profileError = nil }
        .task(id: slot?.modelPath) { await endpoint.refreshDefaultsForDisplay() }
        .onChange(of: slot) { _, value in
            options = value.map { endpoint.displayedSlot($0).inferenceOptions } ?? .init()
            preview = nil
            defaultsPreview = nil
            editingProfile = nil
            profileError = nil
        }
        .onChange(of: effectiveSlot?.inferenceOptions) { old, new in
            if options == old ?? .init() { options = new ?? .init() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("serving-inspector")
    }

    private func sectionStack(_ includedSections: [Section]) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.lg) {
            ForEach(includedSections.filter { sections.contains($0) }) { section in
                VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                    Text(section.title).font(WorkbenchTypography.cardTitle)
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.md) { rows(section) }
                        .padding(WorkbenchSpacing.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                }.id(section)
            }
        }
        .labeledContentStyle(ServingRowStyle())
    }

    @ViewBuilder
    private func rows(_ section: Section) -> some View {
        switch (section, slot) {
        case (.inference, let slot?): inferenceRows(slot)
        case (.acceleration, let slot?): accelerationRows(slot)
        case (.load, let slot?) where slot.overrides != nil:
            VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                content(section)
                marker(.loadOnRequest, label: ServingInspectorPresentation.label(.loadOnRequest))
                marker(.memoryPolicy, label: ServingInspectorPresentation.label(.memoryPolicy))
                marker(.splashPreset, label: ServingInspectorPresentation.label(.splashPreset))
                marker(.servingProfile, label: ServingInspectorPresentation.label(.servingProfile))
                resetConfirm
            }
        default: content(section)
        }
    }

    /// "Model default" / "This endpoint" under a field; Reset previews returning it to the model default.
    @ViewBuilder
    private func marker(_ key: ServingSettingKey, label: String? = nil) -> some View {
        if let slot, slot.overrides != nil,
           endpoint.displayedModelDefaults(for: slot.modelPath) != nil || slot.overrides?.contains(key) == true {
            HStack {
                if let label { Text(label).font(WorkbenchTypography.label) }
                Text(ServingInspectorPresentation.sourceLabel(key, slot: slot))
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                Spacer()
                if slot.overrides?.contains(key) == true {
                    Button("Reset") {
                        busy = true; error = nil
                        Task {
                            do {
                                preview = slot.enabled
                                    ? try await endpoint.previewResettingOverridesRestart(id: slot.id, keys: [key])
                                    : try await endpoint.previewResettingOverrides(id: slot.id, keys: [key])
                            } catch { self.error = AppHost.render(error) }
                            busy = false
                        }
                    }.buttonStyle(.borderless).disabled(busy)
                }
            }
        }
    }

    @ViewBuilder
    private var resetConfirm: some View {
        if let preview, preview.overrides != slot?.overrides {
            HStack {
                Text("Reset reviewed: launch plan \(preview.hash)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                Spacer()
                Button(preview.restartsRunningEndpoint ? "Save & restart" : "Confirm and save") {
                    busy = true
                    Task {
                        let saved = preview.restartsRunningEndpoint
                            ? await endpoint.confirmSlotInferenceRestart(preview)
                            : await endpoint.confirmSlotInference(preview)
                        if saved { self.preview = nil } else { error = endpoint.lastError; self.preview = nil }
                        busy = false
                    }
                }.buttonStyle(.workbenchPrimary).disabled(busy || endpoint.isChanging)
            }
        }
    }

    private func inferenceRows(_ slot: EndpointSlot) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            if let editingProfile {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Label("Editing profile “\(editingProfile.name)”", systemImage: "pencil")
                        .font(WorkbenchTypography.secondary)
                        .foregroundStyle(WorkbenchColor.accent)
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Button("Update profile") {
                        profileError = nil
                        do {
                            _ = try endpoint.updateSettingsProfile(editingProfile, inference: options, modelPath: slot.modelPath)
                            self.editingProfile = nil
                        } catch {
                            profileError = AppHost.render(error)
                        }
                    }
                    .buttonStyle(.workbenchPrimary)
                    .controlSize(.small)
                    Button("Cancel") { self.editingProfile = nil; profileError = nil }
                        .controlSize(.small)
                }
                .padding(WorkbenchSpacing.xs)
                .background(WorkbenchColor.accent.opacity(.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            }
            if let profileError { InlineMessage(kind: .error, text: profileError) }
            if slot.enabled { InlineMessage(kind: .info, text: "Changes require restarting this endpoint.") }
            ServingInferenceRows(options: $options, context: context, allowRequestDefaults: slot.usesJIT,
                                 modelPath: slot.modelPath,
                                 accessory: { marker($0.settingKey) })
            resetConfirm
            if let defaultsPreview {
                ModelDefaultsConfirmation(endpoint: endpoint, preview: defaultsPreview, confirmTitle: "Confirm model default") { failure in
                    error = failure
                    self.defaultsPreview = nil
                }
            } else {
                Button("Save as model default") {
                    busy = true; error = nil
                    Task {
                        do { defaultsPreview = try await endpoint.previewSavingAsModelDefault(id: slot.id) }
                        catch { self.error = AppHost.render(error) }
                        busy = false
                    }
                }.accessibilityIdentifier("serve-save-model-default")
            }
        }.disabled(busy)
    }

    private func accelerationRows(_ slot: EndpointSlot) -> some View {
        let manageProfiles = onManageStrataProfiles ?? slot.servingProfile.flatMap { profile in
            onManageProfile.map { callback in { callback(profile) } }
        }
        return VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Group {
                ServingAccelerationRows(
                    options: $options,
                    context: context,
                    jitEnabled: slot.usesJIT,
                    activeSplashPresetName: slot.splashPresetName,
                    activeStrataProfileName: slot.servingProfile?.name,
                    onEditSplashPreset: onEditSplashPreset,
                    onManageStrataProfiles: manageProfiles,
                    accessory: { marker($0.settingKey) }
                )
                if context.isSplash {
                    marker(.splashDraftModel)
                    marker(.splashChatTemplate)
                    marker(.splashMaxMemoryGB)
                    marker(.splashMaxContextTokens)
                    marker(.splashTuning)
                }
                if context.isText && slot.usesJIT && slot.apiKeySHA256 != nil && slot.splashPresetName == nil && slot.servingProfile == nil && !slot.isTrainedAdapter {
                    sharedPrefixCache
                    marker(.sharedPrefixCacheMiB)
                    if options.sharedPrefixCacheMiB != nil {
                        marker(.sharedPrefixScheduling)
                    }
                }
            }
        }.disabled(busy)
    }

    private func inferenceReview(_ slot: EndpointSlot, effective: EndpointSlot, edited: Bool) -> some View {
        WorkbenchSurface {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                if let message = options.validationError { InlineMessage(kind: .warning, text: message) }
                if let error { InlineMessage(kind: .error, text: error) }
                if busy { ProgressView("Checking launch configuration…") }
                if let preview {
                    Text("Launch preview: \(preview.hash)").font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted).textSelection(.enabled)
                }
                actions(slot, effective: effective, edited: edited)
                    .help(slot.enabled
                        ? "Preview the launch configuration, then Save & restart to apply changes."
                        : "After saving, start the endpoint. Reinstall an existing login item to capture the changed settings.")
            }
            .disabled(busy)
        }
    }

    private var sharedPrefixCache: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            HStack(spacing: WorkbenchSpacing.xxs) {
                Toggle("Shared prefix cache", isOn: Binding(
                    get: { options.sharedPrefixCacheMiB != nil },
                    set: { enabled in
                        options.sharedPrefixCacheMiB = enabled ? LocalInferenceBounds.choices(LocalInferenceBounds.sharedPrefixCacheMiB)[4] : nil
                        if !enabled { options.sharedPrefixScheduling = nil }
                    }))
                    .toggleStyle(.checkbox)
                    .disabled(options.accelerationRequested || !options.systemPrompt.isEmpty || options.ssdMoEExpertMemoryGB != nil)
                SettingInfoButton(title: "Shared prefix cache", detail: ServingInspectorPresentation.caption(Field.sharedPrefixCacheMiB))
            }
            if let mib = options.sharedPrefixCacheMiB {
                LabeledContent("Budget") {
                    Picker("Budget", selection: Binding(get: { mib }, set: { options.sharedPrefixCacheMiB = $0 })) {
                        ForEach(LocalInferenceBounds.choices(LocalInferenceBounds.sharedPrefixCacheMiB, including: mib), id: \.self) {
                            Text("\($0) MiB").tag($0)
                        }
                    }.labelsHidden().fixedSize()
                }
                LabeledContent {
                    Picker("Scheduling", selection: $options.sharedPrefixScheduling) {
                        Text("Default").tag(String?.none)
                        ForEach(LocalInferenceBounds.prefixSchedulingModes, id: \.value) { mode in
                            Text(mode.title).tag(String?.some(mode.value))
                        }
                    }.labelsHidden().fixedSize().accessibilityIdentifier("serve-prefix-scheduling")
                } label: {
                    HStack(spacing: WorkbenchSpacing.xxs) {
                        Text("Scheduling")
                        SettingInfoButton(title: "Prefix cache scheduling", detail: ServingInspectorPresentation.caption(Field.sharedPrefixScheduling))
                    }
                }
            }
        }
        .help(ServingInspectorPresentation.caption(Field.sharedPrefixCacheMiB))
    }

    /// Preview and Discard are enabled only while the edits differ from the endpoint's effective options.
    private func actions(_ slot: EndpointSlot, effective: EndpointSlot, edited: Bool) -> some View {
        return HStack {
            if options.requested {
                Button("Reset") { options = .init() }.buttonStyle(.borderless)
                    .accessibilityIdentifier("serve-inference-reset")
            }
            Button("Discard changes") { options = effective.inferenceOptions; preview = nil; error = nil }
                .disabled(!edited && preview == nil)
                .accessibilityIdentifier("serve-inference-discard")
            Spacer()
            if let preview {
                Button(preview.restartsRunningEndpoint ? "Save & restart" : "Confirm and save") {
                    busy = true
                    Task {
                        let saved = preview.restartsRunningEndpoint
                            ? await endpoint.confirmSlotInferenceRestart(preview)
                            : await endpoint.confirmSlotInference(preview)
                        if saved { self.preview = nil }
                        else { error = endpoint.lastError; self.preview = nil }
                        busy = false
                    }
                }.buttonStyle(.workbenchPrimary).disabled(busy || endpoint.isChanging || options.validationError != nil)
            } else {
                Button("Preview settings") {
                    busy = true; error = nil
                    Task {
                        do {
                            guard endpoint.fleet.slots.contains(slot) else {
                                throw WorkflowEvidenceError.invalid("Endpoint settings changed. Select the endpoint again.")
                            }
                            preview = slot.enabled
                                ? try await endpoint.previewSlotInferenceRestart(id: slot.id, options: options)
                                : try await endpoint.previewSlotInference(id: slot.id, options: options)
                        } catch { self.error = AppHost.render(error) }
                        busy = false
                    }
                }.buttonStyle(.workbenchPrimary).disabled(!edited || busy || endpoint.isChanging || options.validationError != nil)
                    .accessibilityIdentifier("serve-inference-preview")
            }
        }
    }
}

/// Failed-slot recovery commands for the selected Serving inspector.
struct ServingRecoveryActions: View {
    let slot: EndpointSlot
    let reason: String
    let logPath: String?
    @ObservedObject var endpoint: EndpointSupervisor
    let onError: (String?) -> Void
    let onOpenHealth: () -> Void
    let onRemove: () -> Void

    var body: some View {
        let actions = ServingInspectorPresentation.recoveryActions(slot: slot, reason: reason, logPath: logPath)
        let primary = actions.filter(\.isPrimary)
        let secondary = actions.filter { !$0.isPrimary }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: WorkbenchSpacing.xs) {
                actionButtons(primary)
                actionButtons(secondary)
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                HStack(spacing: WorkbenchSpacing.xs) { actionButtons(primary) }
                HStack(spacing: WorkbenchSpacing.xs) { actionButtons(secondary) }
            }
        }
    }

    @ViewBuilder
    private func actionButtons(_ actions: [ServingInspectorPresentation.RecoveryAction]) -> some View {
        ForEach(actions, id: \.self) { action in
            recoveryButton(action)
        }
    }

    @ViewBuilder
    private func recoveryButton(_ action: ServingInspectorPresentation.RecoveryAction) -> some View {
        switch action {
        case .switchToSplash:
            Button(action.title) {
                onError(nil)
                Task {
                    _ = await endpoint.updateSlotRuntime(id: slot.id, runtime: "splash")
                    onError(endpoint.lastError)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
            .accessibilityIdentifier(action.accessibilityIdentifier)
        case .restart:
            Button(action.title) {
                onError(nil)
                Task {
                    _ = await endpoint.recoverSlot(id: slot.id)
                    onError(endpoint.lastError)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
            .accessibilityIdentifier(action.accessibilityIdentifier)
        case .disable:
            Button(action.title) {
                onError(nil)
                Task {
                    await endpoint.setSlotEnabled(id: slot.id, false)
                    onError(endpoint.lastError)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(endpoint.isChanging || endpoint.pendingStops[slot.id] != nil)
            .accessibilityIdentifier(action.accessibilityIdentifier)
        case .revealLog:
            Button(action.title) {
                guard let logPath else { return }
                let url = URL(fileURLWithPath: logPath)
                if FileManager.default.fileExists(atPath: logPath) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    NSWorkspace.shared.open(url.deletingLastPathComponent())
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier(action.accessibilityIdentifier)
        case .openHealth:
            Button(action.title, action: onOpenHealth)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier(action.accessibilityIdentifier)
        case .remove:
            Button(action.title, role: .destructive, action: onRemove)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(endpoint.isChanging)
                .accessibilityIdentifier(action.accessibilityIdentifier)
        }
    }
}

extension ServingInspectorPresentation.Field {
    var settingKey: ServingSettingKey { ServingSettingKey(rawValue: rawValue)! }
}

extension ServingInspectorPresentation {
    /// "Model default" or "This endpoint" for one setting of a slot.
    static func sourceLabel(_ key: ServingSettingKey, slot: EndpointSlot) -> String {
        ServingSettings.source(of: key, slot: slot) == .modelDefault ? "Model default" : "This endpoint"
    }

    /// Human label for a setting.
    static func label(_ key: ServingSettingKey) -> String {
        switch key {
        case .loadOnRequest: return "Load on request"
        case .memoryPolicy: return "Memory policy"
        case .splashPreset: return "Splash preset"
        case .servingProfile: return "Serving profile"
        case .m5Prefill: return "M5 prompt processing"
        case .promptLookup: return "Prompt text reuse"
        case .visionCache: return "Image feature reuse"
        case .thinkingOff: return "Reasoning"
        case .maximumTokens: return "Default output length"
        case .systemPrompt: return "Default system prompt"
        case .temperature: return "Temperature"
        case .topP: return "Top-p"
        case .topK: return "Top-k"
        case .minP: return "Min-p"
        case .repetitionPenalty: return "Repetition penalty"
        case .presencePenalty: return "Presence penalty"
        case .frequencyPenalty: return "Frequency penalty"
        case .seed: return "Seed"
        case .sharedPrefixCacheMiB: return "Shared prefix cache"
        case .sharedPrefixScheduling: return "Prefix cache scheduling"
        case .ssdMoEExpertMemoryGB: return "SSD-MoE expert RAM"
        case .visionPrefixCacheGiB: return "Vision prefix cache"
        case .splashDraftModel: return "Splash draft model"
        case .splashChatTemplate: return "Splash chat template"
        case .splashMaxMemoryGB: return "Splash memory ceiling"
        case .splashMaxContextTokens: return "Splash context limit"
        case .splashTuning: return "Splash runtime tuning"
        }
    }

    /// One setting's value on a slot as display text; the one formatter for per-setting values.
    static func value(_ key: ServingSettingKey, slot: EndpointSlot) -> String {
        let options = slot.inferenceOptions
        func onOff(_ value: Bool) -> String { value ? "On" : "Off" }
        func sampling(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "Model default" }
        switch key {
        case .loadOnRequest: return onOff(slot.usesJIT)
        case .memoryPolicy:
            guard let policy = slot.memoryPolicy else { return "Engine default" }
            let reserve = policy.minimumHeadroomGB.map { " · reserve \(String(format: "%g", $0)) GB" } ?? ""
            return EndpointResidency(policy).title + reserve
        case .splashPreset: return slot.splashPresetName ?? "None"
        case .servingProfile: return slot.servingProfile?.name ?? "None"
        case .m5Prefill: return onOff(options.m5Prefill)
        case .promptLookup: return onOff(options.promptLookup)
        case .visionCache: return onOff(options.visionCache)
        case .thinkingOff: return options.thinkingOff ? "Off" : "Model default"
        case .maximumTokens: return options.maximumTokens.map { "\($0.formatted()) tokens" } ?? "Engine default"
        case .systemPrompt:
            let line = options.systemPrompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            if line.isEmpty { return "None" }
            return line.count > 40 ? String(line.prefix(40)) + "…" : line
        case .temperature: return sampling(options.temperature)
        case .topP: return sampling(options.topP)
        case .topK: return options.topK.map(String.init) ?? "Model default"
        case .minP: return sampling(options.minP)
        case .repetitionPenalty: return sampling(options.repetitionPenalty)
        case .presencePenalty: return sampling(options.presencePenalty)
        case .frequencyPenalty: return sampling(options.frequencyPenalty)
        case .seed: return options.seed.map(String.init) ?? "Random"
        case .sharedPrefixCacheMiB: return options.sharedPrefixCacheMiB.map { "\($0) MiB" } ?? "Off"
        case .sharedPrefixScheduling:
            guard options.sharedPrefixCacheMiB != nil else { return "Off" }
            return options.sharedPrefixScheduling?.capitalized ?? "Default"
        case .ssdMoEExpertMemoryGB: return options.ssdMoEExpertMemoryGB.map { "\($0.formatted()) GB" } ?? "Off"
        case .visionPrefixCacheGiB: return options.visionPrefixCacheGiB.map { "\($0) GiB" } ?? "Off"
        case .splashDraftModel: return options.splashDraftModel ?? "Family's cached draft"
        case .splashChatTemplate: return options.splashChatTemplate ?? "Model's own template"
        case .splashMaxMemoryGB: return options.splashMaxMemoryGB.map { "\($0.formatted()) GB" } ?? "Splash default"
        case .splashMaxContextTokens: return options.splashMaxContextTokens.map { "\($0.formatted()) tokens" } ?? "Splash default"
        case .splashTuning:
            let parts = options.splashTuning?.summaryParts ?? []
            return parts.isEmpty ? "Splash defaults" : parts.joined(separator: " · ")
        }
    }

    /// Settings whose values differ between two slots, in `ServingSettingKey` order.
    static func differences(_ slot: EndpointSlot, from base: EndpointSlot) -> [ServingSettingKey] {
        let inference = ServingSettings.changedKeys(from: base.inferenceOptions, to: slot.inferenceOptions)
        return ServingSettingKey.allCases.filter { key in
            switch key {
            case .loadOnRequest: return slot.usesJIT != base.usesJIT
            case .memoryPolicy: return slot.memoryPolicy != base.memoryPolicy
            case .splashPreset: return slot.splashPresetName != base.splashPresetName
            case .servingProfile: return slot.servingProfile?.id != base.servingProfile?.id
            default: return inference.contains(key)
            }
        }
    }
}

/// The affected endpoints with Cancel and Confirm for a reviewed defaults change or profile apply.
/// `finish` receives the failure text, or nil on success and on cancel.
struct ModelDefaultsConfirmation: View {
    @ObservedObject var endpoint: EndpointSupervisor
    let preview: ModelDefaultsChangePreview
    let confirmTitle: String
    let finish: (String?) -> Void
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            ModelDefaultsRestartList(preview: preview)
            HStack {
                Button("Cancel") { finish(nil) }.disabled(busy)
                Button(confirmTitle) {
                    busy = true
                    Task {
                        let saved = await endpoint.confirmModelDefaultsChange(preview)
                        busy = false
                        finish(saved ? nil : endpoint.lastError)
                    }
                }.buttonStyle(.workbenchPrimary).disabled(busy || endpoint.isChanging)
            }
        }
    }
}

/// Fixed label column with the control beside it, so fields and pickers keep their own width.
struct ServingRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: WorkbenchSpacing.md) {
            configuration.label.frame(width: 170, alignment: .leading)
            configuration.content
            Spacer(minLength: 0)
        }
    }
}

/// Endpoints listed before a defaults change is confirmed.
struct ModelDefaultsRestartList: View {
    let preview: ModelDefaultsChangePreview
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            if preview.appliedSlot != nil {
                ServingCaption("Writes this profile's values into :\(preview.following.first?.port ?? 0).")
            } else if preview.following.isEmpty {
                ServingCaption("No endpoint follows this model's defaults.")
            } else {
                ServingCaption("Endpoints that follow these defaults: " + preview.following.map { ":\($0.port)" }.joined(separator: ", "))
            }
            if !preview.restarting.isEmpty {
                InlineMessage(kind: .warning, text: "Confirming restarts running endpoints: " + preview.restarting.map { ":\($0.port)" }.joined(separator: ", "))
            }
        }
    }
}

/// Edits one model's serving defaults. Used by the Library inspector; a change previews the affected endpoints before saving.
struct ServingDefaultsEditor: View {
    @ObservedObject var endpoint: EndpointSupervisor
    let model: LibraryModel
    let context: ServingInferenceContext
    /// Verified serving profiles for this model.
    var profiles: [ServingProfile] = []
    /// Available Splash presets when editing a Splash-capable model.
    var splashPresets: [SplashPreset] = []

    @State private var options = LocalInferenceOptions()
    @State private var loadOnRequest = true
    @State private var loadTouched = false
    @State private var memoryEnabled = false
    @State private var keepLoaded = false
    @State private var idleMinutes = 10
    @State private var splashName = ""
    @State private var profileID: UUID?
    @State private var preview: ModelDefaultsChangePreview?
    @State private var error: String?
    @State private var loaded = false
    private var saved: ModelServingDefaults? { endpoint.displayedModelDefaults(for: model.item.path) }
    private var supportsSplashPreset: Bool {
        model.item.splashFamily != nil || model.item.servingRuntime == "strata" || !splashName.isEmpty
    }

    /// Load on request is written only after the user changes it; the saved values of the other fields round-trip.
    private var draft: ModelServingDefaults {
        var value = saved ?? ModelServingDefaults()
        value.inference = options
        value.loadOnRequest = loadTouched ? loadOnRequest : saved?.loadOnRequest
        value.memoryPolicy = memoryEnabled ? EndpointMemoryPolicy(idleTimeoutSeconds: idleMinutes * 60, keepLoaded: keepLoaded, minimumHeadroomGB: saved?.memoryPolicy?.minimumHeadroomGB ?? 2) : nil
        let name = splashName.trimmingCharacters(in: .whitespacesAndNewlines)
        value.splashPresetName = name.isEmpty ? nil : name
        value.servingProfileID = profileID
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Toggle("Load on request", isOn: Binding(get: { loadOnRequest }, set: { loadOnRequest = $0; loadTouched = true })).toggleStyle(.checkbox)
            Toggle("Memory policy", isOn: $memoryEnabled).toggleStyle(.checkbox)
            if memoryEnabled {
                Stepper("Unload after \(idleMinutes) min idle", value: $idleMinutes, in: 0...1440)
                Toggle("Keep loaded", isOn: $keepLoaded).toggleStyle(.checkbox)
            }
            if supportsSplashPreset {
                if splashPresets.isEmpty {
                    LabeledContent("Splash preset") { TextField("None", text: $splashName) }
                } else {
                    Picker("Splash preset", selection: $splashName) {
                        Text("None").tag("")
                        ForEach(splashPresets) { preset in Text(preset.name).tag(preset.name) }
                        if !splashName.isEmpty, !splashPresets.contains(where: { $0.name == splashName }) {
                            Text(splashName).tag(splashName)
                        }
                    }
                }
            }
            if model.item.servingRuntime == "strata" || !profiles.isEmpty || profileID != nil {
                Picker("Serving profile", selection: $profileID) {
                    Text("None").tag(UUID?.none)
                    ForEach(profiles) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            ServingAccelerationRows(options: $options, context: context)
            ServingInferenceRows(options: $options, context: context, allowRequestDefaults: loadOnRequest, modelPath: model.item.path)
            if let message = options.validationError { InlineMessage(kind: .warning, text: message) }
            if let error { InlineMessage(kind: .error, text: error) }
            if let preview { ModelDefaultsRestartList(preview: preview) }
            HStack {
                Button("Clear defaults") { review(nil) }.disabled(saved == nil)
                Spacer()
                if let preview {
                    Button("Cancel") { self.preview = nil }
                    Button("Confirm and save") {
                        Task {
                            if await endpoint.confirmModelDefaultsChange(preview) { self.preview = nil; error = nil }
                            else { error = endpoint.lastError; self.preview = nil }
                        }
                    }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
                } else {
                    Button("Review") { review(draft) }.buttonStyle(.workbenchPrimary).disabled(options.validationError != nil)
                }
            }
        }
        .disabled(!loaded)
        .task(id: model.item.path) {
            guard !loaded else { return }
            await endpoint.refreshDefaultsForDisplay()
            guard !Task.isCancelled else { return }
            loaded = true
            guard let saved else { return }
            options = saved.inference; loadOnRequest = saved.loadOnRequest ?? true
            if let policy = saved.memoryPolicy { memoryEnabled = true; keepLoaded = policy.keepLoaded; idleMinutes = policy.idleTimeoutSeconds / 60 }
            splashName = saved.splashPresetName ?? ""; profileID = saved.servingProfileID
        }
        .accessibilityIdentifier("serving-defaults-editor")
    }

    private func review(_ value: ModelServingDefaults?) {
        error = nil
        Task {
            do { preview = try await endpoint.previewModelDefaultsChange(modelPath: model.item.path, to: value) }
            catch { self.error = AppHost.render(error) }
        }
    }
}
