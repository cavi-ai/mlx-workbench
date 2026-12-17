import AppKit
import SwiftUI

// MARK: - FleetRouterPresentation

enum FleetRouterPresentation {
    static func portLabel(_ port: Int) -> String {
        ":\(String(port))"
    }

    static func skippedDetail(for skipped: FleetRouter.SkippedRole, state: EndpointState?) -> String {
        if skipped.reason == "endpoint not running" {
            switch state {
            case .starting, .waitingForServer:
                return "Starting up — will be ready to route once running."
            case .degraded(let reason):
                return "Degraded — \(reason)"
            default:
                return "Not running — start this endpoint to include it in fleet-router.yaml."
            }
        }
        if skipped.reason == "endpoint disabled" {
            return "Disabled — enable this endpoint to route it."
        }
        if skipped.reason.contains("publisher/model ID") {
            let portText = skipped.port.map { "port :\(String($0))" } ?? "its direct port"
            return "Local model without a publisher/model ID — fleet-router.yaml requires an org/model ID. Connect via Workbench API or \(portText) directly."
        }
        return skipped.reason
    }

    static func selectedEndpointNotice(
        slot: EndpointSlot?,
        state: EndpointState?,
        plan: FleetRouter.Plan
    ) -> (kind: InlineMessage.Kind, text: String)? {
        guard let slot else { return nil }
        let name = HFRepoID.forPath(slot.modelPath)
            ?? FrontDoorCoordinator.publicModelName(for: slot.modelPath)
        let port = portLabel(slot.port)

        guard let role = slot.role else {
            if plan.assignments.contains(where: { $0.port == slot.port }) {
                return (.info, "\(name) (\(port)) is active as an inferred direct route.")
            }
            return (.info, "\(name) (\(port)) has no assigned role yet. Assign a role in Serving to include it in fleet routing.")
        }

        if let skipped = plan.skipped.first(where: { $0.slotID == slot.id }) {
            return (.warning, "Selected endpoint \(name) (\(role.title) · \(port)) is currently skipped: \(skippedDetail(for: skipped, state: state))")
        }
        if plan.multimodalAssignments.contains(where: { $0.role == role && $0.port == slot.port }) {
            return (.info, "Selected endpoint \(name) (\(role.title) · \(port)) is active directly on \(port). Audio and media routes are not written to fleet-router.yaml.")
        }
        if plan.cliAssignments.contains(where: { $0.role == role }) {
            return (.success, "Selected endpoint \(name) (\(role.title) · \(port)) is ready and included in fleet-router.yaml below.")
        }
        return nil
    }
}

// MARK: - FleetRouterSheet
//
// Multi-role fleet router flow: reviews the fleet-wide role → endpoint plan,
// including local/converted models, authenticated endpoints (Front Door or
// env-var guidance without ever emitting raw API keys), and multimodal typed
// audio/media endpoints. Renders the CLI-supported router config via
// `mlx-agent fleet render/apply` with preview/confirm discipline.

struct FleetRouterSheet: View {
    let appHost: AppHost
    let selectedSlotID: UUID?
    @ObservedObject private var endpoint: EndpointSupervisor
    @ObservedObject private var frontDoor: FrontDoorCoordinator
    @ObservedObject private var modelWorkflow: ModelWorkflowCoordinator

    init(appHost: AppHost, selectedSlotID: UUID? = nil) {
        self.appHost = appHost
        self.selectedSlotID = selectedSlotID
        _endpoint = ObservedObject(wrappedValue: appHost.endpoint)
        _frontDoor = ObservedObject(wrappedValue: appHost.frontDoor)
        _modelWorkflow = ObservedObject(wrappedValue: appHost.modelWorkflow)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var step: Step = .plan
    @State private var warnings: [String] = []
    @State private var copiedTargetPath = false

    private enum Step {
        case plan
        case working(String)
        case preview(diff: String, hash: String)
        case applied(summary: String)
        case failed(message: String)
    }

    private var selectedSlot: EndpointSlot? {
        guard let selectedSlotID else { return nil }
        return endpoint.fleet.slots.first(where: { $0.id == selectedSlotID })
    }

    private var plan: FleetRouter.Plan {
        let listener = frontDoor.listening
        return FleetRouter.plan(
            slots: endpoint.fleet.slots,
            states: endpoint.slotStates,
            servers: modelWorkflow.servers,
            frontDoor: listener.map { FrontDoorSettings(port: $0.port, apiKeySHA256: $0.apiKeySHA256) },
            frontDoorRoutes: Set(listener?.allModelIDs ?? []).subtracting(frontDoor.collisions.map(\.modelName))
        )
    }

    private var apiAssignments: [(role: String, repo: String, port: Int)] {
        plan.cliAssignments.map { (role: $0.fleetRole, repo: $0.repo, port: $0.port) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                Text("Fleet router")
                    .font(WorkbenchTypography.title)
                    .foregroundStyle(WorkbenchColor.ink)
                Text("Writes multi-role routes across all running endpoints to fleet-router.yaml. Protected routes reference $\(FleetRouter.localAPIKeyEnvVar) without writing raw keys.")
                    .font(WorkbenchTypography.secondary)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let selectedNotice = FleetRouterPresentation.selectedEndpointNotice(
                slot: selectedSlot,
                state: selectedSlotID.flatMap { endpoint.slotStates[$0] },
                plan: plan
            ) {
                InlineMessage(kind: selectedNotice.kind, text: selectedNotice.text)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: WorkbenchSpacing.md) {
                    routedConfigSection
                    if !plan.skipped.isEmpty {
                        skippedSection
                    }
                    if !plan.multimodalAssignments.isEmpty {
                        directLoopbackSection
                    }
                    targetPathSection

                    switch step {
                    case .plan:
                        EmptyView()
                    case .working(let label):
                        HStack(spacing: WorkbenchSpacing.xs) {
                            ProgressView().controlSize(.small)
                            Text(label)
                                .font(WorkbenchTypography.secondary)
                                .foregroundStyle(WorkbenchColor.muted)
                        }
                    case .preview(let diff, _):
                        previewSection(diff: diff)
                    case .applied(let summary):
                        InlineMessage(kind: .success, text: summary)
                    case .failed(let message):
                        ErrorBanner(text: message)
                    }

                    if !warnings.isEmpty {
                        VStack(alignment: .leading, spacing: WorkbenchSpacing.xs) {
                            ForEach(warnings, id: \.self) { warning in
                                InlineMessage(kind: .warning, text: warning)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            footer
        }
        .padding(WorkbenchSpacing.lg)
        .frame(width: WorkbenchSize.Router.sheetWidth)
        .frame(minHeight: WorkbenchSize.Router.sheetMinHeight, maxHeight: WorkbenchSize.Router.sheetMaxHeight)
    }

    // MARK: - Sections

    private var routedConfigSection: some View {
        WorkbenchSurface(padding: WorkbenchSpacing.sm) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Routed in fleet-router.yaml")
                    .font(WorkbenchTypography.emphasis)
                    .foregroundStyle(WorkbenchColor.ink)
                if plan.cliAssignments.isEmpty {
                    InlineMessage(
                        kind: .info,
                        text: "No chat, vision, or embedding role endpoints are ready to write to fleet-router.yaml yet. Start an eligible role endpoint to enable Render preview."
                    )
                } else {
                    ForEach(plan.cliAssignments) { assignment in
                        assignmentRow(
                            assignment,
                            isSelected: selectedSlot?.role == assignment.role
                                && !plan.skipped.contains(where: { $0.slotID == selectedSlotID })
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var skippedSection: some View {
        WorkbenchSurface(padding: WorkbenchSpacing.sm) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Skipped roles")
                    .font(WorkbenchTypography.emphasis)
                    .foregroundStyle(WorkbenchColor.ink)
                ForEach(plan.skipped) { skipped in
                    let isSelected = skipped.slotID != nil && skipped.slotID == selectedSlotID
                    VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
                        HStack(spacing: WorkbenchSpacing.xs) {
                            roleBadge(skipped.role?.title ?? skipped.fleetRole)
                            if isSelected {
                                selectedBadge
                            }
                            if let modelName = skipped.modelName {
                                Text(modelName)
                                    .font(WorkbenchTypography.secondary)
                                    .foregroundStyle(WorkbenchColor.ink)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: WorkbenchSpacing.xs)
                            if let port = skipped.port {
                                Text(FleetRouterPresentation.portLabel(port))
                                    .font(WorkbenchTypography.compactValue)
                                    .foregroundStyle(WorkbenchColor.muted)
                            }
                        }
                        Text(FleetRouterPresentation.skippedDetail(
                            for: skipped,
                            state: skipped.slotID.flatMap { endpoint.slotStates[$0] }
                        ))
                        .font(WorkbenchTypography.metadata)
                        .foregroundStyle(WorkbenchColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var directLoopbackSection: some View {
        WorkbenchSurface(padding: WorkbenchSpacing.sm) {
            VStack(alignment: .leading, spacing: WorkbenchSpacing.sm) {
                Text("Direct loopback routes (not in fleet-router.yaml)")
                    .font(WorkbenchTypography.emphasis)
                    .foregroundStyle(WorkbenchColor.ink)
                Text("Audio and media servers stay active on their direct loopback ports above.")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(plan.multimodalAssignments) { assignment in
                    let isSelected = selectedSlot.map {
                        $0.role == assignment.role && $0.port == assignment.port
                    } ?? false
                    assignmentRow(assignment, isSelected: isSelected)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func assignmentRow(_ assignment: FleetRouter.Assignment, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            HStack(spacing: WorkbenchSpacing.xs) {
                roleBadge(assignment.role?.title ?? assignment.fleetRole)
                if isSelected {
                    selectedBadge
                }
                Text(assignment.repo)
                    .font(WorkbenchTypography.value)
                    .foregroundStyle(WorkbenchColor.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if assignment.isLocalRoute {
                    pillBadge("local", tint: WorkbenchColor.muted)
                }
                Spacer(minLength: WorkbenchSpacing.xs)
                Text(FleetRouterPresentation.portLabel(assignment.port))
                    .font(WorkbenchTypography.compactValue)
                    .foregroundStyle(WorkbenchColor.muted)
            }
            if let guidance = assignment.authMode.guidance {
                Text(guidance)
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .typedTask(let kinds) = assignment.routeKind, !kinds.isEmpty {
                Text("Typed tasks: \(kinds.joined(separator: ", "))")
                    .font(WorkbenchTypography.metadata)
                    .foregroundStyle(WorkbenchColor.muted)
            }
        }
    }

    private var targetPathSection: some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text("Target config file")
                .font(WorkbenchTypography.metadata)
                .foregroundStyle(WorkbenchColor.muted)
            HStack(spacing: WorkbenchSpacing.xs) {
                Text(plan.targetPath)
                    .font(WorkbenchTypography.compactValue)
                    .foregroundStyle(WorkbenchColor.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: WorkbenchSpacing.xxs)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(plan.targetPath, forType: .string)
                    copiedTargetPath = true
                } label: {
                    Image(systemName: copiedTargetPath ? "checkmark" : "doc.on.doc")
                        .font(WorkbenchTypography.metadata)
                }
                .buttonStyle(.borderless)
                .help("Copy path")
                .accessibilityLabel("Copy path")
                Button {
                    let url = URL(fileURLWithPath: plan.targetPath)
                    if FileManager.default.fileExists(atPath: plan.targetPath) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(url.deletingLastPathComponent())
                    }
                } label: {
                    Image(systemName: "folder")
                        .font(WorkbenchTypography.metadata)
                }
                .buttonStyle(.borderless)
                .help("Reveal folder in Finder")
                .accessibilityLabel("Reveal folder in Finder")
            }
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxs)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous))
        }
    }

    private func previewSection(diff: String) -> some View {
        VStack(alignment: .leading, spacing: WorkbenchSpacing.xxs) {
            Text("Preview")
                .font(WorkbenchTypography.emphasis)
            ScrollView {
                Text(diff)
                    .font(WorkbenchTypography.value)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: WorkbenchSize.Router.previewMaxHeight)
            .padding(WorkbenchSpacing.xs)
            .background(WorkbenchColor.well, in: RoundedRectangle(cornerRadius: WorkbenchRadius.chip, style: .continuous))
        }
    }

    private func roleBadge(_ title: String) -> some View {
        Text(title)
            .font(WorkbenchTypography.metadata)
            .foregroundStyle(WorkbenchColor.ink)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxxs)
            .background(WorkbenchColor.well, in: Capsule())
    }

    private var selectedBadge: some View {
        pillBadge("Selected", tint: WorkbenchColor.accent)
    }

    private func pillBadge(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(WorkbenchTypography.metadata)
            .foregroundStyle(tint)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, WorkbenchSpacing.xs)
            .padding(.vertical, WorkbenchSpacing.xxxs)
            .background(tint.opacity(.fill), in: Capsule())
    }

    @ViewBuilder
    private var footer: some View {
        HStack {
            Button(closeTitle) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            switch step {
            case .plan:
                Button("Render preview") { renderPreview() }
                    .buttonStyle(.workbenchPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(apiAssignments.isEmpty)
                    .help(apiAssignments.isEmpty
                          ? "Start at least one chat, vision, or embedding role endpoint with a publisher/model ID to render fleet-router.yaml."
                          : "Preview the generated fleet-router.yaml changes before writing.")
            case .working:
                EmptyView()
            case .preview:
                Button("Confirm apply") { confirmApply() }
                    .buttonStyle(.workbenchPrimary)
                    .keyboardShortcut(.defaultAction)
            case .applied:
                EmptyView()
            case .failed:
                Button("Back to plan") { step = .plan }
                    .buttonStyle(.bordered)
            }
        }
    }

    private var closeTitle: String {
        if case .applied = step { return "Done" }
        return "Cancel"
    }

    private func renderPreview() {
        step = .working("Rendering router config…")
        warnings = []
        Task {
            do {
                _ = try await appHost.api.fleetRender(path: plan.targetPath, assignments: apiAssignments)
                let data = try await appHost.api.fleetApplyPreview(path: plan.targetPath, assignments: apiAssignments)
                let preview = (data["preview"] as? [String: Any]) ?? data
                guard let hash = preview["preview_hash"] as? String, !hash.isEmpty else {
                    step = .failed(message: "mlx-agent did not return a preview hash.")
                    return
                }
                warnings = (data["warnings"] as? [[String: Any]])?.compactMap { $0["message"] as? String } ?? []
                let diff = (preview["diff"] as? String) ?? "(no diff reported)"
                step = .preview(diff: diff, hash: hash)
            } catch {
                step = .failed(message: AppHost.render(error))
            }
        }
    }

    private func confirmApply() {
        guard case .preview(_, let hash) = step else { return }
        step = .working("Applying router config…")
        Task {
            do {
                let directory = URL(fileURLWithPath: plan.targetPath).deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let data = try await appHost.api.fleetApplyConfirm(
                    path: plan.targetPath,
                    assignments: apiAssignments,
                    previewHash: hash
                )
                warnings = (data["warnings"] as? [[String: Any]])?.compactMap { $0["message"] as? String } ?? []
                let receipt = data["receipt"] as? [String: Any]
                let status = receipt?["status"] as? String ?? "applied"
                guard status == "applied" else {
                    step = .failed(message: "Fleet did not apply; receipt status is \(status).")
                    return
                }
                step = .applied(summary: "Router config applied to \(plan.targetPath)")
            } catch {
                step = .failed(message: AppHost.render(error))
            }
        }
    }
}
