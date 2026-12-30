import SwiftUI

struct ComparisonProgressControls: View {
    let message: String
    let isCancelling: Bool
    let cleanupPending: Bool
    let onCancel: () -> Void
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: WorkbenchSpacing.sm) {
            if !cleanupPending || isCancelling { ProgressView().controlSize(.small).accessibilityHidden(true) }
            Text(message).font(WorkbenchTypography.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: WorkbenchSpacing.sm)
            if cleanupPending {
                Button("Retry cleanup", action: onRetry).disabled(isCancelling)
                    .help("Retry stopping this comparison's owned server before starting another run.")
                    .accessibilityIdentifier("comparison-retry-cleanup")
            } else {
                Button(isCancelling ? "Cancelling…" : "Cancel comparison", action: onCancel).disabled(isCancelling)
                    .help("Stop this comparison's owned work and retain recorded samples. Server startup may need to finish before cleanup.")
                    .accessibilityIdentifier("comparison-cancel")
            }
        }
    }
}

struct StrataSettingsSearchSheet: View {
    let models: [LibraryModel]
    var availableMemoryBytes: UInt64? = nil
    var totalMemoryBytes: UInt64? = nil
    let onUse: (LibraryModel, StrataSettingsSearchSetup) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var modelPath: String
    @State private var lowerBudget = "2"
    @State private var upperBudget = "4"
    @State private var headroom = "8"
    @State private var context = 8192
    @State private var objective = StrataSettingsSearchObjective.firstAnswer
    @State private var warmEachPrompt = false
    @State private var error: String?

    init(
        models: [LibraryModel],
        availableMemoryBytes: UInt64? = nil,
        totalMemoryBytes: UInt64? = nil,
        onUse: @escaping (LibraryModel, StrataSettingsSearchSetup) -> String?
    ) {
        self.models = models
        self.availableMemoryBytes = availableMemoryBytes
        self.totalMemoryBytes = totalMemoryBytes
        self.onUse = onUse
        _modelPath = State(initialValue: models.first?.item.path ?? "")
    }
    private var setup: StrataSettingsSearchSetup? {
        guard let lower = Double(lowerBudget.trimmingCharacters(in: .whitespaces)),
              let upper = Double(upperBudget.trimmingCharacters(in: .whitespaces)),
              let target = Double(headroom.trimmingCharacters(in: .whitespaces)) else { return nil }
        return StrataSettingsSearchSetup(lowerExpertMemoryGB: lower, upperExpertMemoryGB: upper, contextTokens: context,
            headroomGB: target, objective: objective, warmEachPrompt: warmEachPrompt)
    }
    private var validation: String? { setup?.validationError ?? (setup == nil ? "Enter numeric expert budgets and a headroom target." : nil) }
    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Find best Strata settings").font(WorkbenchTypography.cardTitle)
            Picker("Model", selection: $modelPath) {
                ForEach(models, id: \.item.path) { model in Text(model.displayName).tag(model.item.path) }
            }
            Picker("Fixed context", selection: $context) {
                ForEach(SystemResourceMonitor.contextOptions, id: \.self) { value in Text("\(value.formatted()) tokens").tag(value) }
            }
            Picker("Minimize latency to", selection: $objective) {
                ForEach(StrataSettingsSearchObjective.allCases) { Text($0.title).tag($0) }
            }
            Text(objective.explanation)
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).fixedSize(horizontal: false, vertical: true)
            Toggle("Warm each prompt before measuring", isOn: $warmEachPrompt)
            Text("Adds a one-token request immediately before each measured prompt. Warm-up responses are excluded from samples; total run time increases. Recorded cache counts still determine comparability.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Expert budgets (GB)")
                TextField("Lower", text: $lowerBudget).frame(width: 80)
                TextField("Upper", text: $upperBudget).frame(width: 80)
            }.textFieldStyle(.roundedBorder)
            HStack {
                Text("Observed headroom target (GB)")
                TextField("Headroom", text: $headroom).frame(width: 80).textFieldStyle(.roundedBorder)
                if let totalMemoryBytes {
                    let availableText = availableMemoryBytes.map {
                        ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory) + " available · "
                    } ?? ""
                    let totalText = ByteCountFormatter.string(fromByteCount: Int64(totalMemoryBytes), countStyle: .memory)
                    Text("\(availableText)\(totalText) RAM")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
            }
            Text("Four lanes test each budget with speculation off and on, using the same prompt set and context. Use setup prepares the lanes; Run comparison starts them sequentially. Existing memory admission guards still apply.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).fixedSize(horizontal: false, vertical: true)
            Text("Rate every lane's task quality after the run. A suggested configuration needs a score of 4 or 5, complete answers, matching fingerprints and sufficient observed headroom. Verify its serving profile before use.")
                .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted).fixedSize(horizontal: false, vertical: true)
            ErrorBanner(text: validation ?? error)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Use setup") {
                    guard let setup, let model = models.first(where: { $0.item.path == modelPath }) else { return }
                    error = onUse(model, setup)
                    if error == nil { dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(validation != nil || !models.contains(where: { $0.item.path == modelPath }))
            }
        }.padding(WorkbenchSpacing.lg).frame(minWidth: 480, idealWidth: 540)
    }
}

// MARK: - Promote winner

struct PromoteWinnerSheet: View {
    let appHost: AppHost
    let context: QuantView.PromoteContext
    let onPromoted: (UUID?) -> Void
    var onOpenServing: (() -> Void)? = nil
    @ObservedObject private var endpoint: EndpointSupervisor
    @ObservedObject private var verification: VerificationCoordinator

    init(
        appHost: AppHost,
        context: QuantView.PromoteContext,
        onPromoted: @escaping (UUID?) -> Void,
        onOpenServing: (() -> Void)? = nil
    ) {
        self.appHost = appHost
        self.context = context
        self.onPromoted = onPromoted
        self.onOpenServing = onOpenServing
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _verification = ObservedObject(wrappedValue: appHost.verification)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var slotID: UUID?
    @State private var review: (plan: EndpointSupervisor.RolePromotionReview, engine: String)?
    @State private var allowUnverified = false
    @State private var isApplying = false
    @State private var errorText: String?

    private var winnerPath: String { context.winner.modelPath }
    private var winnerName: String {
        ComparePresentation.displayName(for: winnerPath, models: appHost.library.snapshot?.models ?? [])
    }
    private var winnerVerified: Bool { appHost.isModelVerified(winnerPath) }
    private var targets: [EndpointSlot] {
        guard let model = try? appHost.promotionCandidate(run: context.run, winner: context.winner) else { return [] }
        let slots = endpoint.fleet.slots
        return slots.filter { slot in
            slot.role?.isChat == true && slot.enabled
                && !ServingRolesPresentation.replacements(for: slot, models: [model], slots: slots, query: "").isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Promote \(winnerName)")
                .font(WorkbenchTypography.emphasis)
            Text(statsLine)
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)

            if let useCase = context.run.useCase {
                Label("Set as preferred for \(useCase.title)", systemImage: "star.fill")
                    .font(WorkbenchTypography.secondary)
            }

            Picker("Serving role", selection: $slotID) {
                Text("No endpoint change").tag(UUID?.none)
                ForEach(targets) { slot in
                    Text("\(slot.role?.title ?? "Endpoint") · :\(slot.port)").tag(Optional(slot.id))
                }
            }
            .accessibilityIdentifier("comparison-promotion-role")
            .disabled(isApplying)
            if targets.isEmpty && context.run.useCase == nil {
                Text("No eligible enabled chat endpoint found, and this custom prompt set has no use case preference.")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if slotID != nil, !winnerVerified {
                Toggle("Allow this unverified model", isOn: $allowUnverified).disabled(isApplying)
            }
            if let plan = review?.plan {
                LabeledContent("Current model", value: ComparePresentation.displayName(for: plan.previous.modelPath,
                    models: appHost.library.snapshot?.models ?? []))
                LabeledContent("Endpoint", value: "127.0.0.1:\(plan.previous.port)")
                LabeledContent("Load mode", value: plan.effective.usesJIT ? "Load on request" : "Load at startup")
                Text("Switching stops the current server. Clients keep the same port and API key; update requests that name the previous model.")
                    .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            }

            ErrorBanner(text: errorText)

            HStack {
                Button("Cancel") { dismiss() }.disabled(isApplying)
                    .keyboardShortcut(.cancelAction)
                if let onOpenServing {
                    Button("Open in Serving…") {
                        dismiss()
                        onOpenServing()
                    }
                    .disabled(isApplying)
                }
                Spacer()
                Button(slotID == nil ? "Save preference" : review == nil ? "Review switch" : "Confirm switch") {
                    Task { await apply() }
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isApplying || (slotID == nil && context.run.useCase == nil)
                        || (slotID != nil && !winnerVerified && !allowUnverified))
            }
        }
        .padding(WorkbenchSpacing.pageInset)
        .frame(minWidth: 440, idealWidth: 480)
        .interactiveDismissDisabled(isApplying)
        .onChange(of: slotID) { review = nil; errorText = nil }
        .onChange(of: allowUnverified) { review = nil; errorText = nil }
    }

    private var statsLine: String {
        var parts: [String] = []
        if let tps = context.winner.aggregateTokensPerSecond {
            parts.append(ComparisonMetric.tokensPerSecond.format(tps))
        }
        if let ttft = context.winner.aggregateTTFTSeconds {
            parts.append(ComparisonViewLogic.firstToken(ttft))
        }
        return parts.isEmpty ? "Fastest measured variant in this run." : parts.joined(separator: " · ")
    }

    private func apply() async {
        guard !isApplying else { return }
        isApplying = true
        defer { isApplying = false }
        errorText = nil

        do {
            let engine = review?.engine ?? appHost.config.mlxAgentPath
            func authorize() async throws {
                try await appHost.checkPromotionFiles(run: context.run, winner: context.winner, enginePath: engine)
            }
            func savePreference() throws {
                _ = try appHost.promotionCandidate(run: context.run, winner: context.winner)
                if let useCase = context.run.useCase { try appHost.savePreferredModel(winnerPath, for: useCase) }
            }
            if let plan = review?.plan {
                try await endpoint.confirmRolePromotion(plan, allowUnverified: allowUnverified,
                                                        authorize: authorize, savePreference: savePreference)
            } else {
                try await authorize()
                if let slotID {
                    let plan = try await endpoint.previewRolePromotion(slotID: slotID, modelPath: winnerPath, allowUnverified: allowUnverified)
                    review = (plan, engine)
                    return
                }
                try savePreference()
            }
            onPromoted(slotID)
            dismiss()
        } catch {
            review = nil
            errorText = AppHost.render(error)
        }
    }
}

struct StrataComparisonControls: View {
    @Binding var options: StrataComparisonOptions
    var helpText = "A smaller expert budget pages more weights from disk. Custom settings are recorded with this run and excluded from default recommendations."

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
            Picker("Decoding", selection: $options.decodingSelection) {
                Text("Standard").tag("plain")
                Text("Reuse prompt text").tag("lookup")
                Text("Draft head · MTP").tag("mtp")
                if options.speculation && options.decoding == nil {
                    Text("Automatic · saved setting").tag("automatic")
                }
            }.accessibilityIdentifier("serve-strata-decoding")
            Text(decodingExplanation).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
            Picker("Expert memory", selection: $options.expertMemoryGB) {
                Text("Automatic").tag(Optional<Double>.none)
                ForEach(Array(Set([0.5, 2, 4, 8, 12, 16, 24, 32, 48, 64] + (options.expertMemoryGB.map { [$0] } ?? []))).sorted(), id: \.self) { budget in
                    Text("\(budget.formatted()) GB").tag(Optional(budget))
                }
            }.fixedSize()
            Picker("Context capacity", selection: $options.contextTokens) {
                ForEach(Array(Set([2048, 8192, 32768, 131072, options.contextTokens])).sorted(), id: \.self) { count in
                    Text("\(count) tokens").tag(count)
                }
            }.fixedSize()
            if let error = options.validationError { Text(error).foregroundStyle(WorkbenchColor.failure) }
            Text(helpText)
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
        }.padding(.top, WorkbenchSpacing.sm)
    }

    private var decodingExplanation: String {
        switch options.decodingSelection {
        case "lookup": "Copies and verifies repeated prompt text. No draft weights are loaded. Best for edits and repeated source text."
        case "mtp": "Predicts and verifies with a prepared local MTP draft head. Requires those assets and additional model memory."
        case "automatic": "Preserves this saved setting: use a prepared MTP head when available, otherwise prompt lookup."
        default: "Uses the target model directly, without prompt lookup or draft-head memory."
        }
    }
}
