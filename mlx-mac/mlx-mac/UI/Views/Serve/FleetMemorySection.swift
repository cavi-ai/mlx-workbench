import SwiftUI

/// Sums the enabled endpoints' memory against this Mac's headroom and the shared agent budget.
@MainActor @Observable
final class FleetMemoryModel {
    private(set) var agentBudget: AgentMemoryBudget?

    private let supervisor: EndpointSupervisor
    private let loadAgentBudget: () async throws -> AgentMemoryBudget?

    init(supervisor: EndpointSupervisor, loadAgentBudget: @escaping () async throws -> AgentMemoryBudget?) {
        self.supervisor = supervisor
        self.loadAgentBudget = loadAgentBudget
    }

    func refresh() async {
        let budget = try? await loadAgentBudget()
        guard !Task.isCancelled else { return }
        agentBudget = budget
    }

    func summary(modelIndex: LibraryModelIndex, snapshot: ServingInventorySnapshot, presets: [SplashPreset],
                 memory: MemorySnapshot?, contextTokens: Int, reserveGB: Double) -> FleetFitAdvisor.BudgetSummary? {
        let enabledSlots = supervisor.fleet.slots.filter { $0.enabled && !$0.modelPath.isEmpty }
        guard !enabledSlots.isEmpty, let memory else { return nil }
        let estimates = enabledSlots.map { slot -> FleetFitAdvisor.Estimate in
            let model = modelIndex.model(for: slot.modelPath)
            let server = ServingInventoryPresentation.liveServer(for: slot, in: snapshot)
            let modality = FleetFitAdvisor.modality(for: model, server: server, role: slot.role)
            let residency: FleetFitAdvisor.Residency
            if let presetName = slot.splashPresetName,
               let cap = presets.first(where: { $0.name == presetName })?.memoryGB,
               cap > 0 {
                residency = .splashCapped(maxMemoryGB: cap)
            } else if slot.usesJIT {
                let state = server?.modelState?.lowercased()
                residency = (state == "unloaded" || state == "idle" || server == nil) ? .jitUnloaded : .resident
            } else {
                residency = .resident
            }
            let modelBytes: Int64? = (model?.item.bytes ?? 0) > 0 ? model?.item.bytes : nil
            return FleetFitAdvisor.Estimate.slot(
                modelBytes: modelBytes,
                contextTokens: slot.memoryPolicy?.contextTokens ?? contextTokens,
                parameters: model?.item.parameters,
                modality: modality,
                residency: residency
            )
        }
        return FleetFitAdvisor.assess(
            estimates: estimates,
            availableBytes: memory.availableBytes,
            reserveBytes: Int64(max(0, reserveGB) * 1e9),
            agentBudget: agentBudget
        )
    }

    /// Active memory by model kind; nil when no kind holds any.
    func breakdown(_ summary: FleetFitAdvisor.BudgetSummary) -> String? {
        let parts = FleetFitAdvisor.Modality.allCases.compactMap { modality -> String? in
            guard let bytes = summary.modalityBreakdown[modality], bytes > 0 else { return nil }
            return String(format: "%@ %.1f GB", modality.title, Double(bytes) / 1e9)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct FleetMemorySection: View {
    let model: FleetMemoryModel
    @ObservedObject var endpoint: EndpointSupervisor
    let modelIndex: LibraryModelIndex
    let snapshot: ServingInventorySnapshot
    let presets: [SplashPreset]
    let memory: MemorySnapshot?
    let contextTokens: Int
    let reserveGB: Double
    @Environment(\.isRouteActive) private var isRouteActive

    var body: some View {
        if let summary = model.summary(modelIndex: modelIndex, snapshot: snapshot, presets: presets,
                                       memory: memory, contextTokens: contextTokens, reserveGB: reserveGB) {
            let tint: Color = {
                switch summary.verdict {
                case .fits: return WorkbenchColor.success
                case .tight: return WorkbenchColor.warning
                case .wontFit: return WorkbenchColor.failure
                case .unknown: return WorkbenchColor.muted
                }
            }()
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                HStack {
                    Text("Fleet co-residency budget")
                        .font(WorkbenchTypography.label)
                    Spacer()
                    Text("\(summary.totalSlotCount)/\(EndpointFleetConfig.maxSlots) slots")
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                ProgressView(value: min(1.0, max(0.0, summary.utilizationFraction)))
                    .tint(tint)
                Text(summary.summaryText)
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(summary.isPartial ? WorkbenchColor.warning : WorkbenchColor.muted)
                if let breakdown = model.breakdown(summary) {
                    Text(breakdown)
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                }
                if let admission = summary.agentAdmissionBytes, let accounted = summary.agentAccountedBytes {
                    Text(String(format: "Shared agent budget: %.1f GB accounted / %.1f GB admission",
                                Double(accounted) / 1e9, Double(admission) / 1e9))
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(summary.agentWithinBudget == false ? WorkbenchColor.failure : WorkbenchColor.muted)
                }
            }
            .padding(WorkbenchSpacing.sm)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.control))
            .accessibilityIdentifier("serving-coresidency-budget-bar")
            .task(id: isRouteActive) {
                // This read starts an engine process. Only the visible budget
                // bar needs it, including when the first slot becomes enabled.
                if isRouteActive { await model.refresh() }
            }
        }
    }
}
