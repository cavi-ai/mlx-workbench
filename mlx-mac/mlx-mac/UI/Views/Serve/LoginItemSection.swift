import SwiftUI

/// Previews, installs and removes the login item, and refuses an install whose fleet or plist changed after review.
@MainActor @Observable
final class LoginItemModel {
    var showsPreview = false
    private(set) var plans: [LoginItemPlan] = []
    private(set) var fitOverride = false
    private(set) var plist = ""
    private(set) var busy = false
    private(set) var message: String?
    private(set) var messageIsError = false

    private let supervisor: EndpointSupervisor
    private let agentRootPath: () -> String
    private let fleetVerdict: () -> FitVerdict?
    private let loadPlans: () async throws -> [LoginItemPlan]
    private let plistPreview: @Sendable (LoginItemPlan) throws -> String
    private let installPlans: @Sendable ([LoginItemPlan]) throws -> Void
    private let uninstall: @Sendable () throws -> Void

    init(supervisor: EndpointSupervisor,
         agentRootPath: @escaping () -> String,
         fleetVerdict: @escaping () -> FitVerdict?,
         loadPlans: @escaping () async throws -> [LoginItemPlan],
         plistPreview: @escaping @Sendable (LoginItemPlan) throws -> String = { try LaunchAgentManager().plistPreview(plan: $0) },
         installPlans: @escaping @Sendable ([LoginItemPlan]) throws -> Void = { try LaunchAgentManager().install(plans: $0) },
         uninstall: @escaping @Sendable () throws -> Void = { try LaunchAgentManager().uninstall() }) {
        self.supervisor = supervisor
        self.agentRootPath = agentRootPath
        self.fleetVerdict = fleetVerdict
        self.loadPlans = loadPlans
        self.plistPreview = plistPreview
        self.installPlans = installPlans
        self.uninstall = uninstall
    }

    var fitRefusal: String? {
        LoginFleetInstall.refusal(verdict: fleetVerdict(), overridden: fitOverride)
    }

    var canConfirm: Bool { !busy && !plans.isEmpty && fitRefusal == nil }
    var canInstallAnyway: Bool { !busy && !plans.isEmpty && fitRefusal != nil }

    func plansAreCurrent(_ plans: [LoginItemPlan]) -> Bool {
        let slots = supervisor.fleet.slots.filter(\.enabled)
        guard plans.count == slots.count, !plans.isEmpty else { return false }
        return zip(plans, slots).allSatisfy { plan, slot in
            plan.slot == slot && plan.effectiveSlot == supervisor.effectiveSlot(slot)
                && plan.agentPath == agentRootPath() && plan.fleetURL == supervisor.fleetFileURL
        }
    }

    func openPreview() {
        plans = []; plist = ""; fitOverride = false; showsPreview = true
    }

    func prepare() async {
        busy = true; message = nil; fitOverride = false
        defer { busy = false }
        do {
            let plans = try await loadPlans()
            let plistPreview = plistPreview
            var texts: [String] = []
            for plan in plans {
                texts.append(try await WorkbenchIO.perform { Result { try Self.reviewText(plan, plistPreview) } }.get())
            }
            try Task.checkCancellation()
            guard plansAreCurrent(plans) else {
                throw WorkflowEvidenceError.invalid("Endpoint settings changed. Open the login preview again.")
            }
            self.plans = plans; plist = texts.joined(separator: "\n\n")
        } catch { messageIsError = true; message = AppHost.render(error) }
    }

    @discardableResult
    func install(fitOverride override: Bool = false) -> Task<Void, Never>? {
        let plans = plans
        guard plansAreCurrent(plans) else {
            self.plans = []; messageIsError = true
            message = "Endpoint settings changed. Open the login preview again."; return nil
        }
        if override { fitOverride = true }
        if let refusal = fitRefusal {
            messageIsError = true
            message = "Fleet memory: \(refusal). Install anyway?"
            return nil
        }
        busy = true
        let reviewedPlist = plist
        return Task {
            defer { busy = false }
            do {
                let current = try await loadPlans()
                guard current == plans, plansAreCurrent(plans) else {
                    throw WorkflowEvidenceError.invalid("Endpoint settings changed. Open the login preview again.")
                }
                let plistPreview = plistPreview, installPlans = installPlans
                try await WorkbenchIO.perform { Result {
                    let texts = try current.map { try Self.reviewText($0, plistPreview) }
                    guard texts.joined(separator: "\n\n") == reviewedPlist else {
                        throw WorkflowEvidenceError.invalid("The launch context changed. Open the login preview again.")
                    }
                    try installPlans(current)
                } }.get()
                supervisor.markLoginItemInstalled(true)
                messageIsError = false; message = "Login item installed."
                showsPreview = false
            } catch { messageIsError = true; message = AppHost.render(error) }
        }
    }

    @discardableResult
    func remove() -> Task<Void, Never> {
        busy = true
        return Task {
            let uninstall = uninstall
            let result = await WorkbenchIO.perform { Result { try uninstall() } }
            do {
                try result.get()
                supervisor.markLoginItemInstalled(false)
                messageIsError = false; message = "Login item removed."
            } catch { messageIsError = true; message = AppHost.render(error) }
            busy = false
        }
    }

    private nonisolated static func reviewText(_ plan: LoginItemPlan, _ plistPreview: (LoginItemPlan) throws -> String) throws -> String {
        let name = URL(fileURLWithPath: plan.slot.modelPath).lastPathComponent
        return "Endpoint \(plan.slot.port) · \(name)\n" + (try plistPreview(plan))
    }
}

struct LoginItemSection: View {
    @Bindable var model: LoginItemModel
    @ObservedObject var endpoint: EndpointSupervisor

    var body: some View {
        HStack(spacing: WorkbenchSpacing.xs) {
            if endpoint.fleet.installedAtLogin {
                Button("Remove login item") { model.remove() }
            } else {
                Button("Install login item…") { model.openPreview() }
            }
        }
        .buttonStyle(.bordered)
        .disabled(model.busy)
        .sheet(isPresented: $model.showsPreview) {
            LoginItemPreviewSheet(model: model)
        }
    }
}

private struct LoginItemPreviewSheet: View {
    let model: LoginItemModel

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
            Text("Login item preview").font(WorkbenchTypography.emphasis)
            Text("One LaunchAgent per enabled endpoint starts that endpoint once at login (RunAtLoad). The preview lists every command. The app keeps reconciling while it runs; mlx-agent receipts remain the process authority.")
                .font(WorkbenchTypography.secondary)
                .foregroundStyle(WorkbenchColor.muted)
            if model.busy { ProgressView("Reviewing endpoint startup…") }
            if let refusal = model.fitRefusal {
                InlineMessage(kind: .warning, text: "Fleet memory: \(refusal). Install anyway?")
            }
            if let message = model.message, model.messageIsError { InlineMessage(kind: .error, text: message) }
            ScrollView {
                Text(model.plist)
                    .font(WorkbenchTypography.value)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Cancel") { model.showsPreview = false }.disabled(model.busy)
                Spacer()
                if model.fitRefusal != nil {
                    Button("Install anyway") { model.install(fitOverride: true) }
                        .disabled(!model.canInstallAnyway)
                }
                Button("Confirm install") { model.install() }
                    .buttonStyle(.workbenchPrimary)
                    .disabled(!model.canConfirm)
            }
        }
        .padding(WorkbenchSpacing.md)
        .frame(width: WorkbenchSize.Run.loginSheetWidth, height: WorkbenchSize.Run.loginSheetHeight)
        .interactiveDismissDisabled(model.busy)
        .task { await model.prepare() }
    }
}
