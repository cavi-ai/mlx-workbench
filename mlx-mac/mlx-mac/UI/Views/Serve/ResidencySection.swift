import SwiftUI

/// Edits a load-on-request endpoint's memory policy.
@MainActor @Observable
final class ResidencyModel {
    private let supervisor: EndpointSupervisor

    init(supervisor: EndpointSupervisor) { self.supervisor = supervisor }

    func policy(for slot: EndpointSlot) -> EndpointMemoryPolicy {
        slot.memoryPolicy ?? supervisor.slotMemoryPolicies[slot.id] ?? .unmanaged
    }

    /// A Splash preset owns these settings while it is applied.
    func isLocked(_ slot: EndpointSlot) -> Bool { supervisor.isUnloading || slot.splashPresetName != nil }

    /// Turning the check off also clears the limits that depend on it.
    func checkingMemory(_ enabled: Bool, in policy: EndpointMemoryPolicy) -> EndpointMemoryPolicy {
        var updated = policy
        updated.minimumHeadroomGB = enabled ? 2 : nil
        if !enabled { updated.unloadUnderPressure = nil; updated.contextTokens = nil; updated.modelMemoryBudgetGB = nil }
        return updated
    }

    func reserving(_ gigabytes: Double, in policy: EndpointMemoryPolicy) -> EndpointMemoryPolicy {
        var updated = policy
        updated.minimumHeadroomGB = gigabytes
        return updated
    }

    func waiting(_ seconds: Int, in policy: EndpointMemoryPolicy) -> EndpointMemoryPolicy {
        var updated = policy
        updated.executionWaitSeconds = seconds == 0 ? nil : seconds
        return updated
    }

    func save(_ policy: EndpointMemoryPolicy, for slot: EndpointSlot) {
        Task { await supervisor.setSlotMemoryPolicy(id: slot.id, policy) }
    }

    func useEndpointDefaults(_ slot: EndpointSlot, report: @escaping (String?) -> Void) {
        report(nil)
        Task {
            _ = await supervisor.setSlotSplashPreset(id: slot.id, preset: nil)
            report(supervisor.lastError)
        }
    }
}

/// Residency, memory check with reserve, and execution wait for a load-on-request endpoint.
struct ResidencySection: View {
    let model: ResidencyModel
    @ObservedObject var endpoint: EndpointSupervisor
    let slot: EndpointSlot
    let presets: [SplashPreset]
    let viewportWidth: CGFloat
    let present: (ServeView.Panel.Destination) -> Void
    let report: (String?) -> Void

    var body: some View {
        let policy = model.policy(for: slot)
        let residency = EndpointResidency(policy)
        Group {
            if let presetName = slot.splashPresetName {
                HStack(spacing: WorkbenchSpacing.sm) {
                    Text("Managed by preset “\(presetName)”.")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                    if let existing = presets.first(where: { $0.name == presetName }) {
                        Button("Edit preset…") { present(.splashEditor(existing: existing, slotID: slot.id)) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    Button("Use endpoint defaults") { model.useEndpointDefaults(slot, report: report) }
                        .buttonStyle(.borderless).controlSize(.small)
                        .disabled(ServeSlotRules.isBlocked(slot, in: endpoint))
                }
            }
            LabeledContent("Residency") {
                if viewportWidth >= 600 {
                    HStack(spacing: WorkbenchSpacing.xs) { residencyPickers(policy: policy, residency: residency) }
                } else {
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) { residencyPickers(policy: policy, residency: residency) }
                }
            }
            .help("Release weights after each request: " + ServingInspectorPresentation.caption(.releaseAfterRequest)
                  + " Keep loaded: " + ServingInspectorPresentation.caption(.keepLoaded)
                  + " Unload after idle: " + ServingInspectorPresentation.caption(.idleUnload))
            LabeledContent("Memory check") {
                Toggle("Check before loading", isOn: Binding(get: { policy.minimumHeadroomGB != nil }, set: { enabled in
                    model.save(model.checkingMemory(enabled, in: policy), for: slot)
                }))
                .toggleStyle(.checkbox).fixedSize()
                if let reserve = policy.minimumHeadroomGB {
                    Picker("Reserve", selection: Binding(get: { reserve }, set: { value in
                        model.save(model.reserving(value, in: policy), for: slot)
                    })) {
                        ForEach([1.0, 2, 4, 8], id: \.self) { value in Text("\(Int(value)) GB").tag(value) }
                        if ![1.0, 2, 4, 8].contains(reserve) { Text("\(reserve, specifier: "%.1f") GB").tag(reserve) }
                    }
                    .fixedSize()
                }
            }
            .help(ServingInspectorPresentation.caption(.memoryPolicy) + " Uses estimated weights + runtime allowance + reserve; other processes and larger contexts can change actual use. Unknown headroom blocks loading.")
            LabeledContent("Execution wait") {
                Picker("Execution wait", selection: Binding(get: { policy.executionWaitSeconds ?? 0 }, set: { value in
                    model.save(model.waiting(value, in: policy), for: slot)
                })) {
                    Text("Off (0 s)").tag(0)
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("2 minutes").tag(120)
                    Text("5 minutes").tag(300)
                    Text("10 minutes").tag(600)
                    Text("30 minutes").tag(1800)
                    Text("1 hour").tag(3600)
                    if let current = policy.executionWaitSeconds, ![0, 30, 60, 120, 300, 600, 1800, 3600].contains(current) {
                        Text(verbatim: "\(current) seconds").tag(current)
                    }
                }
                .labelsHidden().fixedSize()
            }
            .help("Wait up to this many seconds for host compute before rejecting a queued request (0–3600 s).")
        }
        .disabled(model.isLocked(slot))
    }

    /// The residency choice, and its idle duration when it unloads after idle.
    @ViewBuilder
    private func residencyPickers(policy: EndpointMemoryPolicy, residency: EndpointResidency) -> some View {
        Picker("Residency", selection: Binding(get: { residency.kind }, set: { kind in
            model.save(EndpointResidency(kind, from: policy).applied(to: policy), for: slot)
        })) {
            ForEach(EndpointResidency.Kind.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden().fixedSize()
        .accessibilityIdentifier("endpoint-memory-release-after-request")
        if case .unloadAfterIdle(let seconds) = residency {
            let choices = EndpointResidency.idleChoices + (EndpointResidency.idleChoices.contains(seconds) ? [] : [seconds])
            Picker("Idle time", selection: Binding(get: { seconds }, set: { value in
                model.save(EndpointResidency.unloadAfterIdle(seconds: value).applied(to: policy), for: slot)
            })) {
                ForEach(choices, id: \.self) { Text(EndpointResidency.duration($0)).tag($0) }
            }
            .labelsHidden().fixedSize()
            .accessibilityIdentifier("endpoint-memory-idle")
        }
    }
}
