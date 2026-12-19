import SwiftUI

struct ServingInferenceContext: Equatable {
    let runtime: String
    var chip: String? = nil

    static func resolve(model: LibraryModel?, override: String = "auto", profile: ServingProfile? = nil, chip: String? = nil) -> Self {
        if profile != nil { return Self(runtime: "strata", chip: chip) }
        if override != "auto" { return Self(runtime: override, chip: chip) }
        if let runtime = model?.item.servingRuntime { return Self(runtime: runtime, chip: chip) }
        switch model?.item.task?.type {
        case .visionLanguage: return Self(runtime: "mlx-vlm", chip: chip)
        case .textLLM: return Self(runtime: "mlx_lm", chip: chip)
        case .some: return Self(runtime: "tasks", chip: chip)
        case .none: return Self(runtime: "auto", chip: chip)
        }
    }

    static func supportsSavedSplashPreset(model: LibraryModel?, profile: ServingProfile?) -> Bool {
        guard let model, profile == nil else { return false }
        return model.item.servingRuntime == "strata" || model.item.splashFamily != nil
    }

    static func savedEndpointOverride(model: LibraryModel?, presetSelected: Bool, profile: ServingProfile?) -> String {
        guard presetSelected, supportsSavedSplashPreset(model: model, profile: profile) else { return "auto" }
        return "splash"
    }

    var isText: Bool { runtime == "mlx_lm" }
    var isVision: Bool { runtime == "mlx-vlm" }
    var isStrata: Bool { runtime == "strata" }
    var isSplash: Bool { runtime == "splash" }
    var hasGenerationDefaults: Bool { isText || isStrata }
    var supportsReasoningOverride: Bool { isText || isSplash }
    var supportsRequestDefaults: Bool { isText || isStrata || isVision || isSplash }
    var supportsM5: Bool { chip?.range(of: #"\bM5\b"#, options: [.regularExpression, .caseInsensitive]) != nil }

    func normalized(_ options: LocalInferenceOptions) -> LocalInferenceOptions {
        var result = options
        if !isText {
            result.m5Prefill = false
            result.promptLookup = false
        }
        if !isText && runtime != "auto" {
            result.sharedPrefixCacheMiB = nil
            result.sharedPrefixScheduling = nil
            result.ssdMoEExpertMemoryGB = nil
        }
        if !supportsReasoningOverride { result.thinkingOff = false }
        if !isVision {
            result.visionCache = false
            result.visionPrefixCacheGiB = nil
        }
        if !hasGenerationDefaults { result.maximumTokens = nil }
        if !supportsRequestDefaults { result.clearRequestDefaults() }
        if !isSplash && runtime != "auto" {
            result.splashDraftModel = nil
            result.splashChatTemplate = nil
            result.splashMaxMemoryGB = nil
            result.splashMaxContextTokens = nil
            result.splashTuning = nil
        }
        return result
    }
}

struct InferenceOptionEvidence: Equatable, Identifiable {
    let id: String
    let title: String
    let detail: String

    static func rows(prefill: LabValue?, lookup: LabValue?, vision: LabValue?) -> [Self] {
        [("prefill", "M5 prompt processing", prefill), ("lookup", "Prompt text reuse", lookup), ("vision", "Image feature reuse", vision)].compactMap { id, title, value in
            guard let value else { return nil }
            let detail: String
            switch value.object?["adapter_enabled"] {
            case .boolean(true): detail = "Configured · eligible models and requests"
            case .boolean(false): detail = "Native fallback · adapter unavailable"
            default: detail = "Requested · activation not reported"
            }
            return Self(id: id, title: title, detail: detail)
        }
    }

    static func rows(plan: [String: Any]) -> [Self] {
        func value(_ key: String) -> LabValue? {
            guard let raw = plan[key], let data = try? JSONSerialization.data(withJSONObject: raw),
                  let result = try? JSONDecoder().decode(LabValue.self, from: data) else { return nil }
            return result
        }
        var result = rows(prefill: value("prefill_kernel"), lookup: value("decode_profile"), vision: value("vision_profile"))
        if let version = plan["splash_version"] as? String {
            result.append(Self(id: "splash", title: "Splash", detail: [version, plan["splash_served_model"] as? String].compactMap { $0 }.joined(separator: " · ")))
        }
        if let mode = plan["strata_decoding"] as? String {
            result.append(Self(id: "strata", title: "Strata decoding", detail: StrataComparisonOptions(decoding: mode).decodingTitle))
        }
        if ["mlx_lm", "strata"].contains(plan["runtime"] as? String ?? ""), let tokens = plan["max_tokens"] as? Int {
            result.append(Self(id: "output", title: "Default output length", detail: "\(tokens.formatted()) tokens"))
        }
        if let thinking = plan["thinking"] as? String {
            result.append(Self(id: "thinking", title: "Reasoning", detail: thinking == "off" ? "Skip reasoning requested" : "Override unsupported · model default"))
        }
        return result
    }
}

/// Inference a model can use beyond its default runtime, for the Library and its inspector.
/// The engine still checks eligibility when Run or a task previews the work.
struct ModelInferenceOption: Equatable, Identifiable {
    enum Place: Equatable {
        /// Run's Start now setup; a runtime is selected there when given.
        case run(runtime: String?)
        /// The inspector's task panel.
        case task
        /// Settings → Serving.
        case settings
    }

    let id: String
    let title: String
    let detail: String
    let experimental: Bool
    let place: Place
}

enum ModelInferencePresentation {
    static func options(for model: LibraryModel, chip: String?) -> [ModelInferenceOption] {
        let task = model.item.task?.type
        let runtime = model.item.servingRuntime
        let splashFamily = model.item.splashFamily
        var result: [ModelInferenceOption] = []
        if runtime == "strata" {
            result.append(.init(id: "strata", title: "Strata", detail: "Prepared profile with its own decoding, expert memory and context. Verify the profile before use.",
                                experimental: false, place: .run(runtime: nil)))
        }
        if runtime == "strata" || (runtime == nil && splashFamily != nil) {
            let draft = splashFamily.map { "the \($0) family's cached draft" } ?? "this family's cached draft"
            result.append(.init(id: "splash", title: "Splash", detail: "DFlash2 speculative decoding with \(draft). Needs Splash 1.4 or later, Apple M3 or newer and macOS 26.4.",
                                experimental: true, place: .run(runtime: "splash")))
        }
        if task == .textLLM, runtime == nil {
            result.append(.init(id: "lookup", title: "Prompt text reuse", detail: "Copies text from the prompt while decoding, for code edits. Choose it in Serving's inference settings.",
                                experimental: false, place: .run(runtime: nil)))
            if model.item.quantization == "q4", ServingInferenceContext(runtime: "mlx_lm", chip: chip).supportsM5 {
                result.append(.init(id: "m5", title: "M5 prompt processing", detail: "Experimental prefill kernel for Q4 models on the M5 GPU. Choose it under Serving's runtime options.",
                                    experimental: true, place: .run(runtime: nil)))
            }
        }
        if task == .visionLanguage, runtime == nil {
            result.append(.init(id: "vision", title: "Image feature reuse", detail: "Keeps image features for repeated questions on supported Qwen3-VL models. Choose it in Serving's inference settings.",
                                experimental: false, place: .run(runtime: nil)))
        }
        if task == .videoGeneration || task == .meshGeneration {
            result.append(.init(id: "reuse", title: "Experimental reuse", detail: "Reuses computation between generation steps within a cache budget. Choose it in this model's task panel.",
                                experimental: true, place: .task))
        }
        if task == .musicGeneration {
            result.append(.init(id: "fx", title: "Sound effects from music", detail: "FX and ambience from this music model may still contain music. Choose it in Settings → Serving.",
                                experimental: true, place: .settings))
        }
        return result
    }
}

extension LocalInferenceOptions {
    var summary: String {
        var parts: [String] = []
        if promptLookup { parts.append("Prompt text reuse") }
        if m5Prefill { parts.append("M5 prompt processing") }
        if visionCache { parts.append("Image feature reuse") }
        if let ssdGB = ssdMoEExpertMemoryGB { parts.append("SSD-MoE \(ssdGB.formatted()) GB") }
        if let vlmGiB = visionPrefixCacheGiB { parts.append("Vision prefix cache \(vlmGiB) GiB") }
        if let scheduling = sharedPrefixScheduling { parts.append("Prefix scheduling \(scheduling)") }
        if thinkingOff { parts.append("Skip reasoning") }
        if let maximumTokens { parts.append("\(maximumTokens.formatted()) output tokens") }
        if !systemPrompt.isEmpty { parts.append("System prompt") }
        if let temperature { parts.append("Temperature \(temperature.formatted())") }
        if let topP { parts.append("Top-p \(topP.formatted())") }
        if let topK { parts.append("Top-k \(topK)") }
        if let minP { parts.append("Min-p \(minP.formatted())") }
        if let repetitionPenalty { parts.append("Repeat \(repetitionPenalty.formatted())") }
        if let presencePenalty { parts.append("Presence \(presencePenalty.formatted())") }
        if let frequencyPenalty { parts.append("Frequency \(frequencyPenalty.formatted())") }
        if let seed { parts.append("Seed \(seed)") }
        if let splashMem = splashMaxMemoryGB { parts.append("Splash mem \(splashMem.formatted()) GB") }
        if let splashCtx = splashMaxContextTokens { parts.append("Splash ctx \(splashCtx.formatted())") }
        if let tuning = splashTuning { parts.append(contentsOf: tuning.summaryParts) }
        return parts.isEmpty ? "Runtime defaults" : parts.joined(separator: " · ")
    }
}

struct SettingInfoButton: View {
    let title: String
    let detail: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(WorkbenchColor.muted)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help(detail)
        .accessibilityLabel("\(title) info")
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text(title)
                    .font(WorkbenchTypography.emphasis)
                    .foregroundStyle(WorkbenchColor.ink)
                Text(detail)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(WorkbenchSpacing.md)
            .frame(width: 280, alignment: .leading)
        }
    }
}

/// Shared by a new server and a saved endpoint. Only the chosen runtime's controls appear.
struct ServingInferenceControls: View {
    @Binding var options: LocalInferenceOptions
    let context: ServingInferenceContext
    var allowRequestDefaults = false
    /// False when `ServingExperimentalCard` shows the runtime's features beside this card.
    var showsAcceleration = true
    var modelPath: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            HStack(alignment: .firstTextBaseline) {
                Label("Inference", systemImage: "slider.horizontal.3").font(WorkbenchTypography.cardTitle)
                Spacer(minLength: WorkbenchSpacing.xs)
                if options.requested {
                    Button("Reset") { options = .init() }.buttonStyle(.borderless)
                        .accessibilityIdentifier("serve-inference-reset")
                }
            }
            if showsAcceleration { ServingAccelerationRows(options: $options, context: context) }
            ServingInferenceRows(options: $options, context: context, allowRequestDefaults: allowRequestDefaults, modelPath: modelPath)
            if let error = options.validationError { InlineMessage(kind: .warning, text: error) }
        }
        .padding(WorkbenchSpacing.md)
        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("serve-inference-settings")
    }
}

/// The chosen runtime's experimental features as one card.
struct ServingExperimentalCard: View {
    @Binding var options: LocalInferenceOptions
    let context: ServingInferenceContext
    var activeSplashPresetName: String? = nil
    var activeStrataProfileName: String? = nil
    var onEditSplashPreset: (() -> Void)? = nil
    var onManageStrataProfiles: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Label("Runtime options", systemImage: "flask").font(WorkbenchTypography.cardTitle)
            ServingAccelerationRows(options: $options, context: context,
                                    activeSplashPresetName: activeSplashPresetName,
                                    activeStrataProfileName: activeStrataProfileName,
                                    onEditSplashPreset: onEditSplashPreset,
                                    onManageStrataProfiles: onManageStrataProfiles)
        }
        .padding(WorkbenchSpacing.md)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("serve-experimental")
    }
}

/// Acceleration controls for the chosen runtime; captions come from `ServingInspectorPresentation`.
struct ServingAccelerationRows<Accessory: View>: View {
    @Binding var options: LocalInferenceOptions
    let context: ServingInferenceContext
    var jitEnabled = true
    var activeSplashPresetName: String? = nil
    var activeStrataProfileName: String? = nil
    var onEditSplashPreset: (() -> Void)? = nil
    var onManageStrataProfiles: (() -> Void)? = nil
    @ViewBuilder var accessory: (ServingInspectorPresentation.Field) -> Accessory
    typealias Field = ServingInspectorPresentation.Field

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if context.isText {
                ServingFeatureCard(title: "Prompt lookup decoding", detail: ServingInspectorPresentation.caption(Field.promptLookup),
                                   availability: "MLX-LM text models") {
                    Toggle("Prompt lookup decoding", isOn: $options.promptLookup)
                        .disabled(options.ssdMoEExpertMemoryGB != nil)
                        .accessibilityIdentifier("serve-text-decoding")
                }
                accessory(.promptLookup)
                ServingFeatureCard(title: "M5 prompt processing", detail: ServingInspectorPresentation.caption(Field.m5Prefill),
                                   availability: context.supportsM5 ? "Q4 models on this M5" : "Needs an Apple M5 chip",
                                   unavailable: !context.supportsM5) {
                    Toggle("M5 prompt processing", isOn: $options.m5Prefill)
                        .disabled((!context.supportsM5 && !options.m5Prefill) || options.ssdMoEExpertMemoryGB != nil)
                        .accessibilityIdentifier("serve-m5-prefill")
                }
                accessory(.m5Prefill)
                ServingFeatureCard(
                    title: "SSD-tiered MoE expert cache",
                    detail: ServingRuntimeHelp.ssdMoEExpertMemory,
                    availability: jitEnabled ? "MoE checkpoints · 0.1–4,096 GB RAM budget" : "Requires Load on request",
                    unavailable: !jitEnabled
                ) {
                    Toggle("SSD-tiered MoE expert cache", isOn: Binding(
                        get: { options.ssdMoEExpertMemoryGB != nil },
                        set: { enabled in options.ssdMoEExpertMemoryGB = enabled ? 8 : nil }
                    ))
                    .disabled((!jitEnabled && options.ssdMoEExpertMemoryGB == nil) || options.accelerationRequested || options.sharedPrefixCacheMiB != nil)
                    .accessibilityIdentifier("serve-ssd-moe-toggle")
                }
                if options.ssdMoEExpertMemoryGB != nil {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Text("Expert RAM budget").font(WorkbenchTypography.label)
                        SettingInfoButton(title: "SSD-tiered MoE expert cache", detail: ServingRuntimeHelp.ssdMoEExpertMemory)
                        Spacer(minLength: WorkbenchSpacing.xs)
                        TextField("GB", value: $options.ssdMoEExpertMemoryGB, format: .number.precision(.fractionLength(0...2)))
                            .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                            .multilineTextAlignment(.trailing).frame(width: 80)
                            .accessibilityIdentifier("serve-ssd-moe-gb")
                        Text("GB").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    }
                    .padding(.leading, WorkbenchSpacing.xs)
                }
                accessory(.ssdMoEExpertMemoryGB)
            } else if context.isVision {
                ServingFeatureCard(title: "Image feature reuse", detail: ServingInspectorPresentation.caption(Field.visionCache),
                                   availability: "Qwen3-VL") {
                    Toggle("Image feature reuse", isOn: $options.visionCache).accessibilityIdentifier("serve-vision-cache")
                }
                accessory(.visionCache)
                ServingFeatureCard(
                    title: "Vision prompt prefix cache",
                    detail: ServingRuntimeHelp.visionPrefixCache,
                    availability: jitEnabled ? "MLX-VLM Load on request · 1–64 GiB" : "Requires Load on request",
                    unavailable: !jitEnabled
                ) {
                    Toggle("Vision prompt prefix cache", isOn: Binding(
                        get: { options.visionPrefixCacheGiB != nil },
                        set: { enabled in options.visionPrefixCacheGiB = enabled ? 8 : nil }
                    ))
                    .disabled(!jitEnabled && options.visionPrefixCacheGiB == nil)
                    .accessibilityIdentifier("serve-vision-prefix-toggle")
                }
                if let gib = options.visionPrefixCacheGiB {
                    LabeledContent {
                        Picker("Prefix budget", selection: Binding(get: { gib }, set: { options.visionPrefixCacheGiB = $0 })) {
                            ForEach([1, 2, 4, 8, 16, 32, 64] + ([1, 2, 4, 8, 16, 32, 64].contains(gib) ? [] : [gib]), id: \.self) { value in
                                Text("\(value) GiB").tag(value)
                            }
                        }
                        .labelsHidden().fixedSize()
                        .accessibilityIdentifier("serve-vision-prefix-gib")
                    } label: {
                        HStack(spacing: WorkbenchSpacing.xxs) {
                            Text("Prefix budget")
                            SettingInfoButton(title: "Vision prompt prefix cache", detail: ServingRuntimeHelp.visionPrefixCache)
                        }
                    }
                    .padding(.leading, WorkbenchSpacing.xs)
                }
                accessory(.visionPrefixCacheGiB)
            } else if context.isStrata {
                ServingStrataExperimentalControls(activeProfileName: activeStrataProfileName,
                                                onManageProfiles: onManageStrataProfiles)
            } else if context.isSplash {
                ServingSplashExperimentalControls(options: $options,
                                                 activePresetName: activeSplashPresetName,
                                                 onEditPreset: onEditSplashPreset)
            } else {
                Text(context.runtime == "tasks"
                     ? "Generation settings belong to each task request. Use model residency and memory controls to manage the server's footprint."
                     : "Select an explicit runtime above to inspect and edit its tuning options.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }
        }
    }
}

extension ServingAccelerationRows where Accessory == EmptyView {
    init(options: Binding<LocalInferenceOptions>, context: ServingInferenceContext,
         jitEnabled: Bool = true,
         activeSplashPresetName: String? = nil, activeStrataProfileName: String? = nil,
         onEditSplashPreset: (() -> Void)? = nil, onManageStrataProfiles: (() -> Void)? = nil) {
        self.init(options: options, context: context,
                  jitEnabled: jitEnabled,
                  activeSplashPresetName: activeSplashPresetName,
                  activeStrataProfileName: activeStrataProfileName,
                  onEditSplashPreset: onEditSplashPreset,
                  onManageStrataProfiles: onManageStrataProfiles,
                  accessory: { _ in EmptyView() })
    }
}

/// Reasoning, output length and request defaults; captions come from `ServingInspectorPresentation`.
struct ServingInferenceRows<Accessory: View>: View {
    @Binding var options: LocalInferenceOptions
    let context: ServingInferenceContext
    var allowRequestDefaults = false
    var modelPath: String? = nil
    /// Per-field accessory (source marker) shown under each field's caption.
    @ViewBuilder var accessory: (ServingInspectorPresentation.Field) -> Accessory
    typealias Field = ServingInspectorPresentation.Field
    @State private var editingCustomMaxTokens = false
    @State private var customMaxTokensText = ""
    @State private var modelDefaults: ModelGenerationDefaults?
    @State private var showAdvancedSampling = true

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            if let modelDefaults, !modelDefaults.summaryChips.isEmpty {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Label("Detected model defaults", systemImage: "doc.text.magnifyingglass")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.accent)
                        Spacer(minLength: WorkbenchSpacing.xs)
                        if allowRequestDefaults && context.supportsRequestDefaults {
                            Button("Apply model config") { applyModelDefaults(modelDefaults) }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                        }
                    }
                    ReclaimFlowLayout(spacing: WorkbenchSpacing.xxs, lineSpacing: WorkbenchSpacing.xxs) {
                        ForEach(modelDefaults.summaryChips, id: \.self) { chip in
                            Text(chip)
                                .font(WorkbenchTypography.metadata)
                                .foregroundStyle(WorkbenchColor.ink)
                                .padding(.horizontal, WorkbenchSpacing.xs)
                                .padding(.vertical, WorkbenchSpacing.xxxs)
                                .background(WorkbenchColor.surface, in: Capsule())
                        }
                    }
                }
                .padding(WorkbenchSpacing.xs)
                .background(WorkbenchColor.accent.opacity(.fill), in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            }
            if context.hasGenerationDefaults {
                LabeledContent {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        Picker("Max response tokens", selection: $options.maximumTokens) {
                            let label = modelDefaults?.maxNewTokens.map { "Engine default (config \($0.formatted()))" } ?? "Engine default"
                            Text(label).tag(Int?.none)
                            ForEach(LocalInferenceBounds.choices(LocalInferenceBounds.maximumTokens, including: options.maximumTokens), id: \.self) { value in
                                Text(value.formatted()).tag(Optional(value))
                            }
                        }.labelsHidden().fixedSize().accessibilityIdentifier("serve-output-length")
                        Button(editingCustomMaxTokens ? "Done" : "Custom…") {
                            if editingCustomMaxTokens {
                                applyCustomMaxTokens()
                            } else {
                                customMaxTokensText = options.maximumTokens.map(String.init) ?? ""
                                editingCustomMaxTokens = true
                            }
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                } label: {
                    HStack(spacing: WorkbenchSpacing.xxs) {
                        Text("Max response tokens")
                        SettingInfoButton(title: "Max response tokens", detail: ServingInspectorPresentation.caption(Field.maximumTokens))
                    }
                }
                if editingCustomMaxTokens {
                    HStack(spacing: WorkbenchSpacing.xs) {
                        TextField("Tokens (\(LocalInferenceBounds.text(LocalInferenceBounds.maximumTokens)))", text: $customMaxTokensText)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: WorkbenchSize.Run.idlePickerMaximum)
                            .onSubmit { applyCustomMaxTokens() }
                        Button("Apply") { applyCustomMaxTokens() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!customMaxTokensAreValid)
                    }
                }
                accessory(.maximumTokens)
            }
            if context.supportsReasoningOverride {
                LabeledContent {
                    Picker("Reasoning", selection: $options.thinkingOff) {
                        Text("Model default").tag(false)
                        Text("Off").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityIdentifier("serve-thinking")
                } label: {
                    HStack(spacing: WorkbenchSpacing.xxs) {
                        Text("Reasoning")
                        SettingInfoButton(title: "Reasoning", detail: ServingInspectorPresentation.caption(Field.thinkingOff))
                    }
                }
                accessory(.thinkingOff)
            }
            if allowRequestDefaults && context.supportsRequestDefaults {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    ServingSamplingRow(title: "Temperature", value: $options.temperature, range: LocalInferenceBounds.temperature,
                                       step: 0.05, start: modelDefaults?.temperature ?? 0.8,
                                       deducedDefault: modelDefaults?.temperature,
                                       identifier: "serve-default-temperature",
                                       help: ServingInspectorPresentation.caption(Field.temperature))
                    accessory(.temperature)
                    ServingSamplingRow(title: "Top-p", value: $options.topP, range: LocalInferenceBounds.topP,
                                       step: 0.01, start: modelDefaults?.topP ?? 0.95,
                                       deducedDefault: modelDefaults?.topP,
                                       identifier: "serve-default-top-p",
                                       help: ServingInspectorPresentation.caption(Field.topP))
                    accessory(.topP)

                    DisclosureGroup("Advanced sampling", isExpanded: $showAdvancedSampling) {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                            ServingIntSamplingRow(title: "Top-k", value: $options.topK, range: LocalInferenceBounds.topK,
                                                  step: 1, start: modelDefaults?.topK ?? 40,
                                                  deducedDefault: modelDefaults?.topK,
                                                  identifier: "serve-default-top-k",
                                                  help: ServingInspectorPresentation.caption(Field.topK))
                            accessory(.topK)
                            ServingSamplingRow(title: "Min-p", value: $options.minP, range: LocalInferenceBounds.minP,
                                               step: 0.01, start: modelDefaults?.minP ?? 0.05,
                                               deducedDefault: modelDefaults?.minP,
                                               identifier: "serve-default-min-p",
                                               help: ServingInspectorPresentation.caption(Field.minP))
                            accessory(.minP)
                            ServingSamplingRow(title: "Repetition penalty", value: $options.repetitionPenalty, range: LocalInferenceBounds.repetitionPenalty,
                                               step: 0.05, start: modelDefaults?.repetitionPenalty ?? 1.05,
                                               deducedDefault: modelDefaults?.repetitionPenalty,
                                               identifier: "serve-default-repetition-penalty",
                                               help: ServingInspectorPresentation.caption(Field.repetitionPenalty))
                            accessory(.repetitionPenalty)
                            ServingSamplingRow(title: "Presence penalty", value: $options.presencePenalty, range: LocalInferenceBounds.presencePenalty,
                                               step: 0.1, start: 0.0,
                                               deducedDefault: nil,
                                               identifier: "serve-default-presence-penalty",
                                               help: ServingInspectorPresentation.caption(Field.presencePenalty))
                            accessory(.presencePenalty)
                            ServingSamplingRow(title: "Frequency penalty", value: $options.frequencyPenalty, range: LocalInferenceBounds.frequencyPenalty,
                                               step: 0.1, start: 0.0,
                                               deducedDefault: nil,
                                               identifier: "serve-default-frequency-penalty",
                                               help: ServingInspectorPresentation.caption(Field.frequencyPenalty))
                            accessory(.frequencyPenalty)
                            HStack(spacing: WorkbenchSpacing.xs) {
                                Toggle(isOn: Binding(get: { options.seed != nil }, set: { options.seed = $0 ? (options.seed ?? 42) : nil })) {
                                    EmptyView()
                                }
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                                .accessibilityLabel("Override Seed")
                                .accessibilityIdentifier("serve-default-seed-override")
                                Text("Seed").font(WorkbenchTypography.label)
                                SettingInfoButton(title: "Seed", detail: ServingInspectorPresentation.caption(Field.seed))
                                Spacer(minLength: WorkbenchSpacing.xs)
                                if options.seed != nil {
                                    TextField("Seed", value: $options.seed, format: .number)
                                        .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                                        .multilineTextAlignment(.trailing).frame(width: 96)
                                        .accessibilityIdentifier("serve-default-seed")
                                    Button {
                                        options.seed = Int.random(in: 0...999_999)
                                    } label: {
                                        Image(systemName: "die.face.5")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Pick a random seed")
                                    Button {
                                        options.seed = nil
                                    } label: {
                                        Image(systemName: "arrow.counterclockwise")
                                            .foregroundStyle(WorkbenchColor.muted)
                                    }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                                    .help("Reset to random seed")
                                } else {
                                    Text("Random")
                                        .font(WorkbenchTypography.metadata)
                                        .foregroundStyle(WorkbenchColor.muted)
                                        .padding(.horizontal, WorkbenchSpacing.xs)
                                        .padding(.vertical, WorkbenchSpacing.xxxs)
                                        .background(WorkbenchColor.surface, in: Capsule())
                                }
                            }
                            accessory(.seed)
                        }
                        .padding(.top, WorkbenchSpacing.xs)
                    }

                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        HStack(spacing: WorkbenchSpacing.xxs) {
                            Text("System prompt").font(WorkbenchTypography.label)
                            SettingInfoButton(title: "System prompt", detail: ServingInspectorPresentation.caption(Field.systemPrompt))
                            Spacer(minLength: WorkbenchSpacing.xs)
                            Text("\(options.systemPrompt.utf8.count.formatted()) / \(LocalInferenceBounds.systemPromptBytesText) bytes")
                                .font(WorkbenchTypography.metadata).monospacedDigit()
                                .foregroundStyle(options.systemPrompt.utf8.count > LocalInferenceBounds.systemPromptBytes ? WorkbenchColor.failure : WorkbenchColor.muted)
                        }
                        ZStack(alignment: .topLeading) {
                            if options.systemPrompt.isEmpty {
                                Text("Optional standing instructions used when a client sends no system prompt…")
                                    .font(WorkbenchTypography.secondary)
                                    .foregroundStyle(WorkbenchColor.muted)
                                    .padding(WorkbenchSpacing.sm)
                                    .allowsHitTesting(false)
                            }
                            TextEditor(text: $options.systemPrompt)
                                .font(WorkbenchTypography.secondary)
                                .scrollContentBackground(.hidden)
                                .padding(WorkbenchSpacing.xs)
                                .frame(minHeight: WorkbenchSize.Serving.promptMinimum, maxHeight: WorkbenchSize.Serving.promptMaximum)
                                .accessibilityLabel("Default system prompt").accessibilityIdentifier("serve-system-prompt")
                        }
                        .background(WorkbenchColor.canvas, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
                        .overlay(
                            RoundedRectangle(cornerRadius: WorkbenchRadius.control)
                                .strokeBorder(
                                    options.systemPrompt.utf8.count > LocalInferenceBounds.systemPromptBytes
                                        ? WorkbenchColor.failure
                                        : WorkbenchColor.muted.opacity(.stroke),
                                    lineWidth: 1
                                )
                        )
                    }
                    accessory(.systemPrompt)
                }
            } else if context.supportsRequestDefaults {
                ServingCaption("System prompt and sampling defaults apply to load-on-request endpoints. Turn on Load on request to set them.")
            }
        }
        .task(id: modelPath) {
            guard let modelPath, !modelPath.isEmpty else {
                modelDefaults = nil
                return
            }
            let loaded = await WorkbenchIO.perform { ModelGenerationDefaults.read(modelPath: modelPath) }
            if !Task.isCancelled {
                modelDefaults = loaded
            }
        }
    }

    private func applyModelDefaults(_ defaults: ModelGenerationDefaults) {
        if let v = defaults.temperature { options.temperature = v }
        if let v = defaults.topP { options.topP = v }
        if let v = defaults.topK { options.topK = v }
        if let v = defaults.minP { options.minP = v }
        if let v = defaults.repetitionPenalty { options.repetitionPenalty = v }
    }

    private var trimmedCustomMaxTokens: String {
        customMaxTokensText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedCustomMaxTokens: Int? {
        Int(trimmedCustomMaxTokens.replacingOccurrences(of: ",", with: ""))
    }

    private var customMaxTokensAreValid: Bool {
        trimmedCustomMaxTokens.isEmpty || parsedCustomMaxTokens.map(LocalInferenceBounds.maximumTokens.contains) == true
    }

    private func applyCustomMaxTokens() {
        guard customMaxTokensAreValid else { return }
        options.maximumTokens = parsedCustomMaxTokens
        editingCustomMaxTokens = false
    }
}

extension ServingInferenceRows where Accessory == EmptyView {
    init(options: Binding<LocalInferenceOptions>, context: ServingInferenceContext, allowRequestDefaults: Bool = false, modelPath: String? = nil) {
        self.init(options: options, context: context, allowRequestDefaults: allowRequestDefaults, modelPath: modelPath, accessory: { _ in EmptyView() })
    }
}

/// One optional sampling default: a checkbox overrides the model's value, then a slider over the engine's range and the value.
struct ServingSamplingRow: View {
    let title: String
    @Binding var value: Double?
    let range: ClosedRange<Double>
    let step: Double
    /// Value set when the override is turned on.
    let start: Double
    var deducedDefault: Double? = nil
    let identifier: String
    /// Plain-English explanation shown on hover and info popover.
    var help: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.xs) {
                Toggle(isOn: Binding(get: { value != nil }, set: { value = $0 ? (value ?? start) : nil })) {
                    EmptyView()
                }
                .labelsHidden()
                .toggleStyle(.checkbox)
                .accessibilityLabel("Override \(title)")
                .accessibilityIdentifier("\(identifier)-override")
                Text(title).font(WorkbenchTypography.label)
                if let help {
                    SettingInfoButton(title: title, detail: help)
                }
                Spacer(minLength: WorkbenchSpacing.xs)
                if value != nil {
                    TextField(title, value: $value, format: .number.precision(.fractionLength(0...2)))
                        .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                        .multilineTextAlignment(.trailing).frame(width: 64)
                        .accessibilityIdentifier(identifier)
                    Button {
                        value = nil
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Reset to model default")
                } else {
                    let label = deducedDefault.map { "\(ModelGenerationDefaults.decimal($0)) · Model default" } ?? "Model default"
                    Text(label)
                        .font(WorkbenchTypography.metadata)
                        .monospacedDigit()
                        .foregroundStyle(deducedDefault == nil ? WorkbenchColor.muted : WorkbenchColor.ink)
                        .padding(.horizontal, WorkbenchSpacing.xs)
                        .padding(.vertical, WorkbenchSpacing.xxxs)
                        .background(WorkbenchColor.surface, in: Capsule())
                }
            }
            Slider(value: Binding(get: { min(max(value ?? start, range.lowerBound), range.upperBound) },
                                  set: { value = (($0 / step).rounded() * step * 100).rounded() / 100 }),
                   in: range) {
                Text(title)
            } minimumValueLabel: {
                Text(Self.text(range.lowerBound)).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            } maximumValueLabel: {
                Text(Self.text(range.upperBound)).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }
            .labelsHidden().controlSize(.small)
        }
    }

    private static func text(_ value: Double) -> String { String(format: "%g", value) }
}

struct ServingIntSamplingRow: View {
    let title: String
    @Binding var value: Int?
    let range: ClosedRange<Int>
    let step: Int
    let start: Int
    var deducedDefault: Int? = nil
    let identifier: String
    var help: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.xs) {
                Toggle(isOn: Binding(get: { value != nil }, set: { value = $0 ? (value ?? start) : nil })) {
                    EmptyView()
                }
                .labelsHidden()
                .toggleStyle(.checkbox)
                .accessibilityLabel("Override \(title)")
                .accessibilityIdentifier("\(identifier)-override")
                Text(title).font(WorkbenchTypography.label)
                if let help {
                    SettingInfoButton(title: title, detail: help)
                }
                Spacer(minLength: WorkbenchSpacing.xs)
                if value != nil {
                    TextField(title, value: $value, format: .number)
                        .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                        .multilineTextAlignment(.trailing).frame(width: 64)
                        .accessibilityIdentifier(identifier)
                    Button {
                        value = nil
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .foregroundStyle(WorkbenchColor.muted)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Reset to model default")
                } else {
                    let label = deducedDefault.map { "\($0) · Model default" } ?? "Model default"
                    Text(label)
                        .font(WorkbenchTypography.metadata)
                        .monospacedDigit()
                        .foregroundStyle(deducedDefault == nil ? WorkbenchColor.muted : WorkbenchColor.ink)
                        .padding(.horizontal, WorkbenchSpacing.xs)
                        .padding(.vertical, WorkbenchSpacing.xxxs)
                        .background(WorkbenchColor.surface, in: Capsule())
                }
            }
            Slider(value: Binding(get: { Double(min(max(value ?? start, range.lowerBound), range.upperBound)) },
                                  set: { value = Int(($0 / Double(step)).rounded()) * step }),
                   in: Double(range.lowerBound)...Double(range.upperBound)) {
                Text(title)
            } minimumValueLabel: {
                Text("\(range.lowerBound)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            } maximumValueLabel: {
                Text("\(range.upperBound)").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }
            .labelsHidden().controlSize(.small)
        }
    }
}

/// An optional engine feature: its name, where it works and its control. `detail` explains it on hover.
struct ServingFeatureCard<Control: View>: View {
    let title: String
    let detail: String
    let availability: String
    var unavailable = false
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                Text(title).font(WorkbenchTypography.emphasis)
                Label(availability, systemImage: unavailable ? "xmark.circle" : "checkmark.circle")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(unavailable ? WorkbenchColor.warning : WorkbenchColor.muted)
            }
            Spacer(minLength: WorkbenchSpacing.sm)
            control.toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        .padding(WorkbenchSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: WorkbenchRadius.control).strokeBorder(WorkbenchColor.muted.opacity(.stroke)))
        .contentShape(Rectangle())
        .help(detail)
    }
}

struct ServingInferenceEvidenceView: View {
    let rows: [InferenceOptionEvidence]

    var body: some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                Text("Launch configuration").font(WorkbenchTypography.label)
                ForEach(rows) { row in
                    LabeledContent(row.title) { Text(row.detail).textSelection(.enabled) }
                        .font(WorkbenchTypography.secondary)
                }
            }.accessibilityElement(children: .contain)
                .accessibilityIdentifier("serve-inference-evidence")
        }
    }
}
