import SwiftUI

struct EndpointPortReview: Identifiable {
    let id = UUID()
    let slot: EndpointSlot
    let port: Int
}

/// Holds the pending key, authentication and port reviews, rechecks each before it changes the fleet, and words the change sheet.
@MainActor @Observable
final class EndpointReviewModel {
    var authentication: EndpointAuthenticationReview?
    var keyReset: WorkbenchKeyResetReview?
    var port: EndpointPortReview?
    var rolePresetName = ""

    private let supervisor: EndpointSupervisor
    private let mayStop: (EndpointSlot) -> Bool
    private let liveServers: () -> [ServerInfo]
    private let readKey: (String) throws -> String

    init(supervisor: EndpointSupervisor, mayStop: @escaping (EndpointSlot) -> Bool, liveServers: @escaping () -> [ServerInfo],
         readKey: @escaping (String) throws -> String = { try EndpointCredentialStore.token(for: $0) }) {
        self.supervisor = supervisor
        self.mayStop = mayStop
        self.liveServers = liveServers
        self.readKey = readKey
    }

    // MARK: Endpoint change

    func offersRolePreset(_ pending: EndpointChangeReview, presets: [SplashPreset]) -> Bool {
        pending.slot == nil && pending.role != nil && pending.loadOnRequest
            && pending.splashPreset == nil && !presets.isEmpty
            && ServingInferenceContext.supportsSavedSplashPreset(model: pending.model, profile: pending.profile)
    }

    /// The pending change with the preset chosen in the sheet.
    func reviewed(_ pending: EndpointChangeReview, presets: [SplashPreset]) -> EndpointChangeReview {
        var reviewed = pending
        if offersRolePreset(pending, presets: presets) {
            reviewed.splashPreset = presets.first { $0.name == rolePresetName }
        }
        return reviewed
    }

    func loadingDescription(_ reviewed: EndpointChangeReview) -> String {
        if reviewed.splashPreset != nil { return "Loads on request with the preset’s memory settings." }
        guard reviewed.loadOnRequest else { return "Always loaded." }
        return reviewed.keepLoaded
            ? "Loads on request and stays loaded."
            : "Loads on request and releases weights after each request."
    }

    func title(_ pending: EndpointChangeReview) -> String {
        pending.remove ? "Remove server?" : pending.slot == nil ? "Add this endpoint?" : pending.swapTo != nil ? "Change this endpoint's model?" : "Start this endpoint?"
    }

    func confirmTitle(_ pending: EndpointChangeReview) -> String {
        pending.swapTo != nil ? (pending.unverified ? "Change to unverified model" : "Change model") : pending.slot != nil ? "Start endpoint" : pending.unverified ? "Add unverified endpoint" : "Add endpoint"
    }

    // MARK: Keys

    /// A key can be required only once the Workbench key exists.
    func needsKeySetup(required: Bool) -> Bool { required && supervisor.fleet.frontDoor == nil }

    /// Prepares the authentication review; returns why it could not.
    func reviewAuthentication(_ slot: EndpointSlot, required: Bool) async -> String? {
        do { authentication = try await supervisor.previewAuthentication(slot: slot, required: required, allowRunning: true) }
        catch { return AppHost.render(error) }
        return nil
    }

    func confirmAuthentication(_ review: EndpointAuthenticationReview) async -> String? {
        if await supervisor.confirmAuthentication(review) { authentication = nil }
        return supervisor.lastError
    }

    /// Prepares the key reset review; returns why it could not.
    func reviewKeyReset() async -> String? {
        do { keyReset = try await supervisor.resetWorkbenchKeyPreview() }
        catch { return AppHost.render(error) }
        return nil
    }

    func confirmKeyReset(_ review: WorkbenchKeyResetReview) async -> String? {
        if await supervisor.confirmWorkbenchKeyReset(review) { keyReset = nil }
        return supervisor.lastError
    }

    /// Copies the endpoint's key; returns why it could not.
    func copyKey(_ hash: String) -> String? {
        do { ServedModelsSelection.copyCredential(try readKey(hash)) }
        catch { return AppHost.render(error) }
        return nil
    }

    // MARK: Port

    /// Opens the port review; returns why the port cannot be used.
    func reviewPort(_ slot: EndpointSlot, portText: String) -> String? {
        guard let port = Int(portText), ServingPortBounds.range.contains(port),
              !supervisor.fleet.slots.contains(where: { $0.id != slot.id && $0.port == port }) else {
            return "Choose an unused endpoint port from \(ServingPortBounds.range.lowerBound) to \(ServingPortBounds.range.upperBound)."
        }
        self.port = EndpointPortReview(slot: slot, port: port)
        return nil
    }

    func confirmPort(_ review: EndpointPortReview, report: (String?) -> Void) async {
        guard supervisor.fleet.slots.contains(review.slot),
              supervisor.pendingStops[review.slot.id] == nil,
              !review.slot.enabled || mayStop(review.slot),
              !supervisor.fleet.slots.contains(where: { $0.id != review.slot.id && $0.port == review.port }),
              !liveServers().contains(where: { $0.port == review.port }) else {
            report("Endpoint or port changed, or target port is in use. Review the port again."); port = nil; return
        }
        if review.slot.enabled {
            if !(await supervisor.changeSlotPortRestart(id: review.slot.id, to: review.port)) {
                report(supervisor.lastError)
            }
        } else {
            if liveServers().contains(where: { $0.port == review.slot.port }) {
                report("A server is still running on this port. Stop it or review again."); port = nil; return
            }
            await supervisor.updateSlot(id: review.slot.id, modelPath: review.slot.modelPath, port: review.port, role: review.slot.role)
        }
        port = nil
    }
}

struct EndpointChangeSheet: View {
    @Bindable var model: EndpointReviewModel
    @ObservedObject var endpoint: EndpointSupervisor
    let pending: EndpointChangeReview
    let presets: [SplashPreset]
    let onCancel: () -> Void
    let onConfirm: (EndpointChangeReview) -> Void

    var body: some View {
        let reviewed = model.reviewed(pending, presets: presets)
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text(model.title(pending))
                .font(WorkbenchTypography.cardTitle)
            Text(pending.model?.displayName ?? pending.slot?.modelPath ?? "Model").textSelection(.enabled)
            if let slot = pending.slot, pending.swapTo != nil {
                Text(slot.enabled
                     ? "Workbench will restart the endpoint on port \(pending.port) with this model."
                     : "Save this model for the next time the endpoint starts on port \(pending.port).")
            } else {
                Text(verbatim: pending.remove ? "Remove the saved server on port \(pending.port). Workbench tries to stop the endpoint if it is running. Model files stay in Library."
                     : "Other apps can connect to http://127.0.0.1:\(pending.port)/v1.")
            }
            if !pending.remove && pending.slot == nil {
                Text(verbatim: "\(pending.role.map { "Role: \($0.title). " } ?? "")\(model.loadingDescription(reviewed))")
                    .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                if pending.requireKey {
                    Text("Only clients with a new API key can use inference. The endpoint stays on loopback; the key is saved in Keychain.")
                        .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
                }
            }
            if !pending.remove, let name = pending.slot?.splashPresetName {
                Text("Splash preset: \(name)").font(WorkbenchTypography.secondary)
            }
            if !pending.remove, pending.slot == nil {
                Text(pending.inference.summary).font(WorkbenchTypography.secondary).foregroundStyle(WorkbenchColor.muted)
                if let profile = pending.profile { Text("Profile: \(profile.name) · \(profile.options.decodingTitle)").font(WorkbenchTypography.secondary) }
                if model.offersRolePreset(pending, presets: presets) {
                    Picker("Serving runtime", selection: $model.rolePresetName) {
                        Text("Automatic").tag("")
                        ForEach(presets) { preset in
                            Text("Splash · \(preset.name)").tag(preset.name)
                        }
                    }
                    .accessibilityIdentifier("serving-role-runtime")
                }
                if let preset = reviewed.splashPreset {
                    Text(preset.summary).font(WorkbenchTypography.secondary)
                }
            }
            if pending.unverified { InlineMessage(kind: .warning, text: "This model has not passed verification. Confirm only if you intend to serve it unverified.") }
            if let warning = pending.memoryWarning { InlineMessage(kind: .warning, text: warning) }
            HStack {
                Button("Cancel") { onCancel() }.keyboardShortcut(.cancelAction)
                Spacer()
                if pending.remove {
                    Button("Remove server", role: .destructive) { onConfirm(pending) }
                        .disabled(endpoint.isChanging)
                        .accessibilityIdentifier("serving-confirm-remove-server")
                } else {
                    Button(model.confirmTitle(pending)) {
                        onConfirm(reviewed)
                    }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
                }
            }
        }.padding(WorkbenchSpacing.lg).frame(width: 460)
    }
}

struct WorkbenchKeyResetSheet: View {
    let model: EndpointReviewModel
    @ObservedObject var endpoint: EndpointSupervisor
    let review: WorkbenchKeyResetReview
    let report: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Reset the Workbench key?").font(WorkbenchTypography.cardTitle)
            Text("These restart in order, then the previous key stops working:")
            ForEach(review.endpoints, id: \.slot.id) { entry in
                Text("Endpoint 127.0.0.1:\(entry.slot.port)\(entry.slot.enabled ? " (running)" : " (stopped)")").textSelection(.enabled)
            }
            Text("Workbench API 127.0.0.1:\(review.workbenchAPIPort)").textSelection(.enabled)
            Text("Copy the new key after saving and update each client. If a restart fails, the previous key stays in Keychain.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            HStack {
                Button("Cancel") { model.keyReset = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Reset key") {
                    Task { report(await model.confirmKeyReset(review)) }
                }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
            }
        }.padding(WorkbenchSpacing.lg).frame(width: 460)
    }
}

struct EndpointAuthenticationSheet: View {
    let model: EndpointReviewModel
    @ObservedObject var endpoint: EndpointSupervisor
    let review: EndpointAuthenticationReview
    let report: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text(review.keySHA256 == nil ? "Disable API key authentication?" : "Protect with the Workbench key?")
                .font(WorkbenchTypography.cardTitle)
            Text("Endpoint: 127.0.0.1:\(review.slot.port)").textSelection(.enabled)
            Text(review.keySHA256 == nil ? "Any local client will be able to use this endpoint after you start it."
                 : "Clients holding the Workbench key can use this endpoint directly or through the Workbench API. Previous keys for this endpoint stop working.")
            Text(review.restartsRunningEndpoint
                 ? "Saving restarts this endpoint on 127.0.0.1:\(review.slot.port). Model files stay in place."
                 : "The endpoint stays stopped. Model files stay in place.")
                .font(WorkbenchTypography.metadata).foregroundStyle(WorkbenchColor.muted)
            HStack {
                Button("Cancel") { model.authentication = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(review.restartsRunningEndpoint ? "Save & restart" : "Save authentication") {
                    Task { report(await model.confirmAuthentication(review)) }
                }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
            }
        }.padding(WorkbenchSpacing.lg).frame(width: 460)
    }
}

struct EndpointPortSheet: View {
    let model: EndpointReviewModel
    @ObservedObject var endpoint: EndpointSupervisor
    let review: EndpointPortReview
    let report: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            Text("Change endpoint port?").font(WorkbenchTypography.cardTitle)
            Text(review.slot.enabled
                ? "Port \(review.slot.port) → \(review.port). Changing ports restarts this endpoint. Update connected apps to use the new address."
                : "Port \(review.slot.port) → \(review.port). Update connected apps to use the new address.")
            HStack {
                Button("Cancel") { model.port = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(review.slot.enabled ? "Save & restart" : "Save port") {
                    Task { await model.confirmPort(review, report: report) }
                }.buttonStyle(.workbenchPrimary).disabled(endpoint.isChanging)
            }
        }.padding(WorkbenchSpacing.lg).frame(width: WorkbenchSize.MediaReuse.reviewWidth)
    }
}

/// Endpoints and serving sources that need attention.
struct ServingSourceIssuesSheet: View {
    @ObservedObject var endpoint: EndpointSupervisor
    let inventory: ServingInventoryCoordinator
    let rows: [ServingRow]
    let models: [LibraryModel]
    let onRestart: (EndpointSlot) -> Void
    let onOpenEndpoint: (ServingRow) -> Void
    let onOpenSources: () -> Void
    let onOpenHealth: () -> Void
    let onDone: () -> Void

    private var endpointFindings: [ServingDoctorSheet.Finding] {
        rows.compactMap { row -> ServingDoctorSheet.Finding? in
            guard let reason = ServingWorkspacePresentation.attentionReason(row, states: endpoint.slotStates) else { return nil }
            var fixTitle: String? = nil
            var fixAction: (() -> Void)? = nil
            if case .endpoint(let slot, _, _) = row {
                fixTitle = "Restart"
                fixAction = { onRestart(slot) }
            }
            return .init(
                id: row.id,
                title: ServingWorkspacePresentation.name(row, models: models),
                detail: reason,
                openEndpoint: { onOpenEndpoint(row) },
                fixTitle: fixTitle,
                fixAction: fixAction
            )
        }
    }

    private func findings(_ details: [String: String]) -> [ServingDoctorSheet.Finding] {
        details.sorted { $0.key < $1.key }.map {
            .init(id: $0.key, title: inventory.sourceName($0.key), detail: $0.value)
        }
    }

    var body: some View {
        let structural = inventory.structural
        ServingDoctorSheet(
            issues: endpointFindings + findings(structural.snapshot.sourceErrors),
            detectedServers: findings(structural.snapshot.protectedDiscoveries),
            isRefreshing: structural.isRefreshing,
            recheck: { Task { await inventory.refresh(refreshHosts: true) } },
            openSources: onOpenSources,
            openHealth: onOpenHealth,
            done: onDone
        )
    }
}
