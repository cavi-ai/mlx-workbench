import AppKit
import SwiftUI

/// Plain-English hover text for the Splash and Strata controls; each sentence names the engine range.
enum ServingRuntimeHelp {
    static let splash = "Splash guesses several tokens ahead with a small draft model and checks them with the full model, so answers arrive faster without changing what the model would write."
    static let draftModel = "A small helper model that guesses the next few tokens for Splash to check. Leave it unset to use this family's draft from the Hugging Face cache, or choose a local DFlash2 draft folder with config.json and safetensors weights."
    static let chatTemplate = "The template that turns a conversation into the exact text the model reads. Leave it unset to use the model's own, or choose a local UTF-8 Jinja file of at most 1 MiB to replace it."
    static let verifyRows = "How many of the draft's guesses Splash checks each step. Adaptive is faster; Every row makes the same prompt and seed give the same answer every time."
    static let cachedStates = "How Splash stores its memory of earlier text. int8 is compact; Exact keeps full precision and uses about three times the memory."
    static let kvFormat = "How Splash stores attention memory for the conversation so far. int8 uses half the memory; bf16 keeps full precision and uses about twice as much."
    static let reasoningEffort = "How hard the model thinks before it answers, applied to every request whatever the client asks. None turns thinking off; Each request leaves the choice to the client."
    static let thinkingBudget = "The most tokens the model may spend thinking when a request sets no limit, from 0 to 1,010,000 tokens."
    static let persistentCache = "Keeps Splash's on-disk prompt cache after a restart, so prompts it has seen before start answering sooner."
    static let cacheQuota = "The most disk space Splash's prompt cache may use, from 0 to 4,096 GB; 0 turns the cache off."
    static let projectCache = "A named on-disk prompt cache that every launch with the same name reuses, such as one per code project. Use a lowercase letter, then up to 63 lowercase letters, digits, - or _. It needs Load on request, an API key, an SSD cache size and a write cap."
    static let writeCap = "The most data the project cache may write to disk, which limits SSD wear, above 0 and up to 4,096 GB."
    static let memoryCeiling = "The most unified memory Splash may plan for, from 1 to 1,024 GB. It can only lower Splash's own plan."
    static let contextLimit = "The longest conversation Splash accepts, from 512 to 1,010,000 tokens. Lower limits use less memory."
    static let strata = "Strata serves large mixture-of-experts models by keeping the most used experts in memory and reading the rest from disk."
    static let strataDecoding = "How Strata writes each answer. Standard writes one token at a time. Lookup copies matching text from the prompt and checks it, which helps edits and summaries. MTP lets the model's own draft head guess ahead, then checks the guesses."
    static let expertMemory = "How much memory Strata keeps for the model's experts, from 0.5 to 64 GB. Experts that do not fit stay on disk and load when needed, which is slower."
    static let strataContext = "The longest conversation Strata accepts, from 512 to 131,072 tokens. Larger values reserve more memory."
    static let splashExpertMemory = "RAM store for routed MoE experts (0.1 to 4,096 GB), or All in RAM ('off') to keep every routed expert resident instead of streaming from SSD."
    static let splashPLEMemory = "RAM row cache for PLE n-gram tables (0.1 to 4,096 GB), or All in RAM ('off') to load the whole table in memory."
    static let splashSparseKV = "RAM cache for SSD-backed block-sparse KV blocks (0.1 to 4,096 GB)."
    static let splashWeights = "How Splash loads model weights: Original keeps the checkpoint's file precision; Auto quantizes BF16/F16 weights to Q8_0 on load."
    static let ssdMoEExpertMemory = "Streams routed MoE experts from SSD within this unified-RAM budget (0.1 to 4,096 GB) for MLX-LM load-on-request endpoints. Cannot combine with M5 prefill, prompt lookup, or shared prefix cache."
    static let visionPrefixCache = "Caches visual+text prompt prefixes in RAM across requests on load-on-request MLX-VLM endpoints (1 to 64 GiB)."
    static let prefixScheduling = "How queued prompts sharing a cached system prefix are ordered across concurrent requests."
}

enum ServingRuntimeText {
    static func range(_ range: ClosedRange<Double>, unit: String) -> String {
        "\(range.lowerBound.formatted()) to \(range.upperBound.formatted()) \(unit)"
    }
    static func range(_ range: ClosedRange<Int>, unit: String) -> String {
        "\(range.lowerBound.formatted()) to \(range.upperBound.formatted()) \(unit)"
    }
    /// A whole-number setting edited through the shared decimal row; out-of-range values stay visible for validation.
    static func decimal(_ value: Binding<Int?>) -> Binding<Double?> {
        Binding(get: { value.wrappedValue.map(Double.init) },
                set: { value.wrappedValue = $0.flatMap { $0.isFinite ? Int(min(max($0.rounded(), -1e12), 1e12)) : nil } })
    }
}

/// The Splash runtime's experimental launch settings: launch files, preset link, and inline decoding/cache/memory overrides.
struct ServingSplashExperimentalControls: View {
    @Binding var options: LocalInferenceOptions
    var activePresetName: String? = nil
    var onEditPreset: (() -> Void)? = nil
    @State private var showsInlineTuning = false

    private var hasInlineOverrides: Bool {
        options.splashMaxMemoryGB != nil || options.splashMaxContextTokens != nil
            || (options.splashTuning.map { !$0.isEmpty } ?? false)
    }

    private var tuningBinding: Binding<SplashTuning> {
        Binding(
            get: { options.splashTuning ?? SplashTuning() },
            set: { updated in options.splashTuning = updated.isEmpty ? nil : updated }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            ServingFeatureCard(title: "Splash DFlash2", detail: "Speculative decoding with the family's cached draft; serves MLX, GGUF and Strata weights in place. The preview checks Splash and the draft.",
                               availability: "Splash 1.7+, Apple M3 or newer, macOS 26.4") { EmptyView() }
                .help(ServingRuntimeHelp.splash)
            ServingPathChoiceRow(title: "Draft model", help: ServingRuntimeHelp.draftModel, unsetText: "Family's cached draft",
                                 choosesFolder: true, path: $options.splashDraftModel, identifier: "serve-splash-draft-model")
            ServingPathChoiceRow(title: "Chat template", help: ServingRuntimeHelp.chatTemplate, unsetText: "Model's own template",
                                 choosesFolder: false, path: $options.splashChatTemplate, identifier: "serve-splash-chat-template")
            DisclosureGroup(isExpanded: $showsInlineTuning) {
                SplashPresetTuningControls(
                    tuning: tuningBinding,
                    memoryGB: $options.splashMaxMemoryGB,
                    contextTokens: $options.splashMaxContextTokens
                )
                .padding(.top, WorkbenchSpacing.xs)
            } label: {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Text("Decoding, cache & memory").font(WorkbenchTypography.label)
                    SettingInfoButton(title: "Splash runtime tuning", detail: ServingRuntimeHelp.splash)
                    if hasInlineOverrides {
                        Text("Custom")
                            .font(WorkbenchTypography.metadata)
                            .foregroundStyle(WorkbenchColor.accent)
                            .padding(.horizontal, WorkbenchSpacing.xs)
                            .padding(.vertical, WorkbenchSpacing.xxxs)
                            .background(WorkbenchColor.accent.opacity(.fill), in: Capsule())
                    }
                }
            }
            .accessibilityIdentifier("serve-splash-inline-tuning")
            HStack(spacing: WorkbenchSpacing.sm) {
                ServingCaption(activePresetName.map { "Base preset: “\($0)” (inline options above override preset values)." }
                               ?? "Save reusable configurations as named presets, or customize inline above.")
                if let onEditPreset {
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Button(activePresetName != nil ? "Edit preset…" : "Manage presets…", action: onEditPreset)
                        .controlSize(.small)
                        .accessibilityIdentifier("serve-splash-edit-preset")
                }
            }
        }
        .onAppear {
            if hasInlineOverrides { showsInlineTuning = true }
        }
    }
}

/// The Strata runtime's experimental settings, owned by the verified serving profile.
struct ServingStrataExperimentalControls: View {
    var activeProfileName: String? = nil
    var onManageProfiles: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            ServingFeatureCard(title: "Strata decoding", detail: "Standard, lookup or MTP decoding, expert memory and context come from the verified serving profile.",
                               availability: "Strata profiles") { EmptyView() }
                .help(ServingRuntimeHelp.strata)
            HStack(spacing: WorkbenchSpacing.sm) {
                ServingCaption("Expert memory \(ServingRuntimeText.range(ServingRuntimeBounds.strataExpertMemoryGB, unit: "GB")); context \(ServingRuntimeText.range(ServingRuntimeBounds.strataContextTokens, unit: "tokens")).")
                if let onManageProfiles {
                    Spacer(minLength: WorkbenchSpacing.xs)
                    Button(activeProfileName != nil ? "Manage profiles…" : "Choose profile…", action: onManageProfiles)
                        .controlSize(.small)
                        .accessibilityIdentifier("serve-strata-manage-profiles")
                }
            }
        }
    }
}

/// Every Splash setting a saved preset carries; values left unset keep Splash's own defaults.
struct SplashPresetTuningControls: View {
    @Binding var tuning: SplashTuning
    @Binding var memoryGB: Double?
    @Binding var contextTokens: Int?
    typealias Bounds = ServingRuntimeBounds

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Decoding").font(WorkbenchTypography.label)
                ServingOptionalChoiceRow(title: "Draft checking", help: ServingRuntimeHelp.verifyRows, selection: $tuning.verifyRows,
                                         choices: [("auto", "Adaptive"), ("all", "Every row")], identifier: "splash-verify-rows")
                LabeledContent("Reasoning effort") {
                    Picker("Reasoning effort", selection: $tuning.reasoningEffort) {
                        Text("Each request").tag(String?.none)
                        ForEach(SplashTuning.efforts, id: \.self) { effort in
                            Text(effort == "none" ? "None" : effort.capitalized).tag(String?.some(effort))
                        }
                    }.labelsHidden().fixedSize().accessibilityIdentifier("splash-reasoning-effort")
                }.help(ServingRuntimeHelp.reasoningEffort)
                ServingOptionalValueRow(title: "Thinking budget", help: ServingRuntimeHelp.thinkingBudget,
                                        value: ServingRuntimeText.decimal($tuning.thinkingBudget),
                                        range: Double(Bounds.splashThinkingTokens.lowerBound)...Double(Bounds.splashThinkingTokens.upperBound),
                                        step: 1024, start: 4096, unit: "tokens", identifier: "splash-thinking-budget")
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Cache").font(WorkbenchTypography.label)
                ServingOptionalChoiceRow(title: "KV cache", help: ServingRuntimeHelp.kvFormat, selection: $tuning.kvFormat,
                                         choices: [("int8", "int8"), ("bf16", "bf16")], identifier: "splash-kv-format")
                ServingOptionalChoiceRow(title: "Saved states", help: ServingRuntimeHelp.cachedStates, selection: $tuning.cachedStates,
                                         choices: [("int8", "int8"), ("exact", "Exact")], identifier: "splash-cached-states")
                LabeledContent("Keep SSD cache") {
                    Picker("Keep SSD cache", selection: $tuning.persistentCache) {
                        Text("Default").tag(Bool?.none)
                        Text("On").tag(Bool?.some(true))
                        Text("Off").tag(Bool?.some(false))
                    }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityIdentifier("splash-persistent-cache")
                }.help(ServingRuntimeHelp.persistentCache)
                ServingOptionalValueRow(title: "SSD cache size", help: ServingRuntimeHelp.cacheQuota, value: $tuning.maxCacheDiskGB,
                                        range: Bounds.splashCacheDiskGB, step: 8, start: 32, unit: "GB", fractionDigits: 1,
                                        identifier: "splash-cache-disk")
                LabeledContent("Project cache") {
                    TextField("Project cache", text: Binding(
                        get: { tuning.projectCache ?? "" },
                        set: { let name = $0.trimmingCharacters(in: .whitespacesAndNewlines); tuning.projectCache = name.isEmpty ? nil : name }),
                        prompt: Text("None"))
                        .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 160)
                        .accessibilityIdentifier("splash-project-cache")
                }.help(ServingRuntimeHelp.projectCache)
                ServingOptionalValueRow(title: "Cache write cap", help: ServingRuntimeHelp.writeCap, value: $tuning.maxCacheDiskWritesGB,
                                        range: Bounds.splashCacheDiskGB, step: 8, start: 64, unit: "GB", fractionDigits: 1,
                                        identifier: "splash-cache-writes")
                    .disabled(tuning.projectCache == nil && tuning.maxCacheDiskWritesGB == nil)
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Limits").font(WorkbenchTypography.label)
                ServingOptionalValueRow(title: "Memory ceiling", help: ServingRuntimeHelp.memoryCeiling, value: $memoryGB,
                                        range: Bounds.splashMemoryGB, step: 1, start: 32, unit: "GB", fractionDigits: 1,
                                        identifier: "splash-max-memory")
                ServingOptionalValueRow(title: "Context limit", help: ServingRuntimeHelp.contextLimit,
                                        value: ServingRuntimeText.decimal($contextTokens),
                                        range: Double(Bounds.splashContextTokens.lowerBound)...Double(Bounds.splashContextTokens.upperBound),
                                        step: 4096, start: 32768, unit: "tokens", identifier: "splash-max-context")
            }
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Memory & Offloading").font(WorkbenchTypography.label)
                LabeledContent {
                    Picker("Weight loading", selection: $tuning.weightsMode) {
                        Text("Default").tag(String?.none)
                        Text("Original").tag(String?.some("original"))
                        Text("Auto (Q8_0)").tag(String?.some("auto"))
                    }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityIdentifier("splash-weights")
                } label: {
                    HStack(spacing: WorkbenchSpacing.xxs) {
                        Text("Weight loading")
                        SettingInfoButton(title: "Weight loading", detail: ServingRuntimeHelp.splashWeights)
                    }
                }
                .help(ServingRuntimeHelp.splashWeights)
                SplashOffloadBudgetRow(title: "MoE expert RAM", help: ServingRuntimeHelp.splashExpertMemory,
                                       budget: $tuning.expertMemory, defaultGB: 16, identifier: "splash-expert-memory")
                SplashOffloadBudgetRow(title: "PLE row cache", help: ServingRuntimeHelp.splashPLEMemory,
                                       budget: $tuning.pleMemory, defaultGB: 4, identifier: "splash-ple-memory")
                ServingOptionalValueRow(title: "Sparse KV RAM", help: ServingRuntimeHelp.splashSparseKV,
                                        value: $tuning.sparseKVMemoryGB,
                                        range: Bounds.splashOffloadMemoryGB, step: 1, start: 8, unit: "GB", fractionDigits: 1,
                                        identifier: "splash-sparse-kv-memory")
            }
            if let problem = tuning.problem { InlineMessage(kind: .warning, text: problem) }
        }
    }
}

/// Budget selector for Splash MoE/PLE memory: Splash default, custom GB cap, or `"off"` (keep all in RAM).
struct SplashOffloadBudgetRow: View {
    let title: String
    let help: String
    @Binding var budget: SplashOffloadBudget?
    let defaultGB: Double
    let identifier: String

    private enum Mode: Hashable { case runtimeDefault, custom, allInRAM }

    private var mode: Mode {
        switch budget {
        case nil: return .runtimeDefault
        case .off: return .allInRAM
        case .gigabytes: return .custom
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            LabeledContent {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Picker(title, selection: Binding(get: { mode }, set: { next in
                        switch next {
                        case .runtimeDefault: budget = nil
                        case .allInRAM: budget = .off
                        case .custom:
                            if case .gigabytes = budget { return }
                            budget = .gigabytes(defaultGB)
                        }
                    })) {
                        Text("Default").tag(Mode.runtimeDefault)
                        Text("Limit GB").tag(Mode.custom)
                        Text("All in RAM").tag(Mode.allInRAM)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityIdentifier(identifier)

                    if case .gigabytes(let gb) = budget {
                        TextField(title, value: Binding(get: { gb }, set: { budget = .gigabytes($0) }),
                                  format: .number.precision(.fractionLength(0...2)))
                            .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                            .multilineTextAlignment(.trailing).frame(width: 72)
                            .accessibilityIdentifier("\(identifier)-gb")
                        Text("GB").font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    }
                }
            } label: {
                HStack(spacing: WorkbenchSpacing.xxs) {
                    Text(title)
                    SettingInfoButton(title: title, detail: help)
                }
            }
            Text("Splash default, 0.1 to 4,096 GB, or All in RAM ('off').")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
        }
        .help(help)
    }
}

/// A Strata serving profile's decoding, expert memory and context; a changed profile needs verification.
struct StrataProfileOptionControls: View {
    @Binding var options: StrataComparisonOptions
    typealias Bounds = ServingRuntimeBounds

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            LabeledContent("Decoding") {
                Picker("Decoding", selection: $options.decodingSelection) {
                    Text("Standard").tag("plain")
                    Text("Lookup").tag("lookup")
                    Text("MTP").tag("mtp")
                    if options.speculation && options.decoding == nil { Text("Automatic").tag("automatic") }
                }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityIdentifier("strata-profile-decoding")
            }.help(ServingRuntimeHelp.strataDecoding)
            ServingOptionalValueRow(title: "Expert memory", help: ServingRuntimeHelp.expertMemory, value: $options.expertMemoryGB,
                                    range: Bounds.strataExpertMemoryGB, step: 0.5, start: 8, unit: "GB", fractionDigits: 1,
                                    unsetText: "Automatic", identifier: "strata-profile-expert-memory")
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                LabeledContent("Context") {
                    Picker("Context", selection: $options.contextTokens) {
                        ForEach(LocalInferenceBounds.choices(Bounds.strataContextTokens, including: options.contextTokens), id: \.self) { count in
                            Text("\(count.formatted()) tokens").tag(count)
                        }
                    }.labelsHidden().fixedSize().accessibilityIdentifier("strata-profile-context")
                }
                Text(ServingRuntimeText.range(Bounds.strataContextTokens, unit: "tokens"))
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            }.help(ServingRuntimeHelp.strataContext)
            if let error = options.validationError { InlineMessage(kind: .warning, text: error) }
        }
    }
}

/// One optional enum setting as a segmented control; the first segment keeps the runtime default.
struct ServingOptionalChoiceRow: View {
    let title: String
    let help: String
    @Binding var selection: String?
    let choices: [(value: String, label: String)]
    var unsetLabel = "Default"
    let identifier: String

    var body: some View {
        LabeledContent(title) {
            Picker(title, selection: $selection) {
                Text(unsetLabel).tag(String?.none)
                ForEach(choices, id: \.value) { choice in Text(choice.label).tag(String?.some(choice.value)) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityIdentifier(identifier)
        }
        .help(help)
    }
}

/// One optional number: a checkbox overrides the runtime default, then a field and stepper within the engine range.
struct ServingOptionalValueRow: View {
    let title: String
    let help: String
    @Binding var value: Double?
    let range: ClosedRange<Double>
    let step: Double
    /// Value set when the override is turned on.
    let start: Double
    let unit: String
    var fractionDigits = 0
    var unsetText = "Splash default"
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.sm) {
                Toggle(title, isOn: Binding(get: { value != nil }, set: { value = $0 ? (value ?? start) : nil }))
                    .toggleStyle(.checkbox).font(WorkbenchTypography.label).lineLimit(1)
                    .accessibilityIdentifier("\(identifier)-override")
                Spacer(minLength: WorkbenchSpacing.xs)
                if value != nil {
                    TextField(title, value: $value, format: .number.precision(.fractionLength(0...fractionDigits)))
                        .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                        .multilineTextAlignment(.trailing).frame(width: 96)
                        .accessibilityIdentifier(identifier)
                    Stepper(title, value: Binding(get: { min(max(value ?? start, range.lowerBound), range.upperBound) },
                                                  set: { value = min(max($0, range.lowerBound), range.upperBound) }),
                            in: range, step: step)
                        .labelsHidden()
                } else {
                    Text(unsetText).font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted).lineLimit(1)
                }
            }
            Text(ServingRuntimeText.range(range, unit: unit))
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
        }
        .help(help)
    }
}

/// A local file or folder the engine reads at launch; unset keeps the runtime's own choice.
struct ServingPathChoiceRow: View {
    let title: String
    let help: String
    let unsetText: String
    let choosesFolder: Bool
    @Binding var path: String?
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.sm) {
                Text(title).font(WorkbenchTypography.label).lineLimit(1)
                Spacer(minLength: WorkbenchSpacing.xs)
                if path != nil {
                    Button("Clear") { path = nil }.buttonStyle(.borderless)
                        .accessibilityIdentifier("\(identifier)-clear")
                }
                Button(choosesFolder ? "Choose folder…" : "Choose file…") { choose() }
                    .controlSize(.small).accessibilityIdentifier(identifier)
            }
            Text(path ?? unsetText)
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
        .help(help)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = choosesFolder
        panel.canChooseFiles = !choosesFolder
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.prompt = "Choose"
        panel.message = title
        if let path { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        path = url.path
    }
}
