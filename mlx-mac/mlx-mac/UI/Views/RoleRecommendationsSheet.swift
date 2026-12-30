import SwiftUI

/// Reviewed batch assignment of recommended local models to serving roles (load-on-request).
struct RoleRecommendationsSheet: View {
    let appHost: AppHost
    @ObservedObject var endpoint: EndpointSupervisor
    let onDone: () -> Void

    @State private var recommendations: [RoleRecommendation] = []
    @State private var selectedRoles: Set<ServingRole> = []
    @State private var overriddenModelPath: [ServingRole: String] = [:]
    @State private var isApplying = false
    @State private var applyErrors: [String] = []
    @State private var appliedCount = 0

    var body: some View {
        let unassigned = recommendations.filter { $0.currentSlot == nil }
        let assigned = recommendations.filter { $0.currentSlot != nil }
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            HStack {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.xxxs) {
                    Text("Recommended models for roles").font(WorkbenchTypography.cardTitle)
                    Text("All selected roles load on demand and release weights after each request.")
                        .font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                }
                Spacer()
                Button("Refresh") { refreshRecommendations() }
                    .buttonStyle(.bordered)
                    .disabled(isApplying)
            }

            if recommendations.isEmpty {
                ContentUnavailableView(
                    "No eligible ready models",
                    systemImage: "sparkles",
                    description: Text("Add or convert models in Library first so Workbench can match them to roles.")
                )
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                        if !unassigned.isEmpty {
                            Text("Unassigned roles").font(WorkbenchTypography.emphasis)
                            ForEach(unassigned) { recommendationRow($0) }
                        }
                        if !assigned.isEmpty {
                            if !unassigned.isEmpty { Divider() }
                            Text("Already assigned roles").font(WorkbenchTypography.emphasis)
                            ForEach(assigned) { recommendationRow($0) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 380)
            }

            if !applyErrors.isEmpty {
                InlineMessage(kind: .warning, text: applyErrors.joined(separator: "\n"))
            }

            HStack {
                Button("Cancel", action: onDone)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isApplying)
                Spacer()
                if isApplying {
                    ProgressView("Applying (\(appliedCount)/\(selectedRoles.count))…")
                        .controlSize(.small)
                }
                Button("Apply selected (\(selectedRoles.count))") {
                    Task { await applySelected() }
                }
                .buttonStyle(.workbenchPrimary)
                .disabled(isApplying || selectedRoles.isEmpty || endpoint.isChanging)
                .accessibilityIdentifier("role-recommendations-apply")
            }
        }
        .padding(WorkbenchSpacing.lg)
        .frame(width: 620)
        .interactiveDismissDisabled(isApplying)
        .onAppear { refreshRecommendations() }
    }

    @ViewBuilder
    private func recommendationRow(_ rec: RoleRecommendation) -> some View {
        let chosenPath = overriddenModelPath[rec.role] ?? rec.proposedModel.item.path
        let chosenModel = rec.runnerUpModels.first(where: { $0.item.path == chosenPath }) ?? rec.proposedModel
        let isSelected = selectedRoles.contains(rec.role)

        HStack(alignment: .top, spacing: WorkbenchSpacing.sm) {
            Toggle("", isOn: Binding(
                get: { isSelected },
                set: { enabled in
                    if enabled { selectedRoles.insert(rec.role) } else { selectedRoles.remove(rec.role) }
                }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .padding(.top, WorkbenchSpacing.xxxs)
            .disabled(isApplying)

            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                HStack(spacing: WorkbenchSpacing.xs) {
                    Label(rec.role.title, systemImage: rec.role.symbolName)
                        .font(WorkbenchTypography.emphasis)
                    Text(verbatim: ":\(rec.suggestedPort)")
                        .font(WorkbenchTypography.compactValue)
                        .foregroundStyle(WorkbenchColor.muted)
                    Spacer()
                    fitPill(rec.fit)
                    verificationPill(rec.verificationStatus)
                }
                HStack(spacing: WorkbenchSpacing.xs) {
                    if rec.runnerUpModels.count > 1 {
                        Picker("Model", selection: Binding(
                            get: { chosenPath },
                            set: { overriddenModelPath[rec.role] = $0 }
                        )) {
                            ForEach(rec.runnerUpModels, id: \.item.path) { candidate in
                                Text(candidate.displayName).tag(candidate.item.path)
                            }
                        }
                        .labelsHidden()
                        .disabled(isApplying)
                    } else {
                        Text(chosenModel.displayName)
                            .font(WorkbenchTypography.secondary)
                    }
                }
                if !rec.reasons.isEmpty {
                    Text(rec.reasons.joined(separator: " · "))
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
            }
        }
        .padding(WorkbenchSpacing.sm)
        .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
    }

    private func fitPill(_ fit: FitVerdict) -> some View {
        let label: String
        let color: Color
        switch fit {
        case .fits: label = "Fits"; color = WorkbenchStatus.verified.color
        case .tight: label = "Tight"; color = WorkbenchStatus.warning.color
        case .wontFit: label = "Won't fit"; color = WorkbenchStatus.failure.color
        case .unknown: label = "Unknown"; color = WorkbenchColor.muted
        }
        return Text(label)
            .font(WorkbenchTypography.metadata)
            .foregroundStyle(color)
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxxs)
            .background(color.opacity(WorkbenchTint.fill), in: Capsule())
    }

    @ViewBuilder
    private func verificationPill(_ status: VerificationStatus) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case .verified: return ("Verified", WorkbenchStatus.verified.color)
            case .failed: return ("Failed", WorkbenchStatus.failure.color)
            case .keptAnyway, .stale: return ("Check", WorkbenchStatus.warning.color)
            default: return ("Unverified", WorkbenchColor.muted)
            }
        }()
        Text(label)
            .font(WorkbenchTypography.metadata)
            .foregroundStyle(color)
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxxs)
            .background(color.opacity(WorkbenchTint.fill), in: Capsule())
    }

    private func refreshRecommendations() {
        let models = appHost.library.snapshot?.models ?? []
        let slots = endpoint.fleet.slots
        let live = appHost.servingInventory.snapshot.liveServers
        let reserved = endpoint.fleet.frontDoor.map { Set([$0.port]) } ?? []
        let computed = RoleRecommendationAdvisor.recommend(
            models: models,
            slots: slots,
            liveServers: live,
            reservedPorts: reserved,
            memory: appHost.resources.memory,
            hardware: appHost.hardwareProfile,
            reserveGB: appHost.config.fitReserveGB,
            verificationStatus: { model in
                appHost.verification.status(for: model.item.path, signature: model.item.signature)
            },
            benchmarks: appHost.benchmarkResults,
            preferredModelIDs: appHost.recommendationPreferences.preferredModelIDs,
            hiddenModelIDs: appHost.recommendationPreferences.hiddenModelIDs
        )
        recommendations = computed
        selectedRoles = Set(computed.filter { $0.currentSlot == nil && $0.fitsMemory }.map(\.role))
    }

    private func applySelected() async {
        isApplying = true
        applyErrors = []
        appliedCount = 0
        defer { isApplying = false }

        let targets = recommendations.filter { selectedRoles.contains($0.role) }
        let policy = EndpointMemoryPolicy(idleTimeoutSeconds: 0, keepLoaded: false, minimumHeadroomGB: 2, releaseAfterRequest: true)

        for rec in targets {
            let modelPath = overriddenModelPath[rec.role] ?? rec.proposedModel.item.path
            let unverified = !appHost.isModelVerified(modelPath)

            if let existingForRole = endpoint.fleet.slot(for: rec.role) {
                if existingForRole.modelPath != modelPath {
                    await endpoint.swapSlot(id: existingForRole.id, to: modelPath, allowUnverified: unverified)
                    if let error = endpoint.lastError {
                        applyErrors.append("\(rec.role.title): \(error)")
                    }
                }
            } else if let unassigned = endpoint.fleet.slots.first(where: { $0.role == nil && $0.modelPath == modelPath }) {
                await endpoint.updateSlot(id: unassigned.id, modelPath: unassigned.modelPath, port: unassigned.port, role: rec.role)
                if let error = endpoint.lastError {
                    applyErrors.append("\(rec.role.title): \(error)")
                }
            } else {
                let reserved = endpoint.fleet.frontDoor.map { Set([$0.port]) } ?? []
                let live = appHost.servingInventory.snapshot.liveServers
                guard let port = ServeView.nextUsablePort(
                    preferred: rec.suggestedPort,
                    slots: endpoint.fleet.slots,
                    servers: live,
                    reservedPorts: reserved
                ) else {
                    applyErrors.append("\(rec.role.title): no free port available.")
                    appliedCount += 1
                    continue
                }
                let slotID = await endpoint.addSlot(
                    modelPath: modelPath,
                    port: port,
                    role: rec.role,
                    allowUnverified: unverified,
                    loadOnRequest: true,
                    memoryPolicy: policy,
                    requireAPIKey: true
                )
                if slotID == nil, let error = endpoint.lastError {
                    applyErrors.append("\(rec.role.title): \(error)")
                }
            }
            appliedCount += 1
        }

        if applyErrors.isEmpty {
            onDone()
        } else {
            refreshRecommendations()
        }
    }
}
