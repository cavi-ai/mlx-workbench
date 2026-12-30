import SwiftUI

struct SplashPresetEditor: View {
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

struct EndpointProfileSheet: View {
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

struct SplashPresetApplySheet: View {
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
