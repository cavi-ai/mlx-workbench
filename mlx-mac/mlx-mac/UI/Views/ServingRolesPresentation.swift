import Foundation

/// Grouping of the Serving list: endpoints, the role table, then other servers.
enum ServingRolesPresentation {
    struct Inventory {
        let rows: [ServingRow]
        let endpoints: [ServingRow]
        let others: [ServingRow]
        let total: Int
        let filtering: Bool

        init(rows: [ServingRow], models: [LibraryModel], query: String) {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            filtering = !term.isEmpty
            total = rows.count
            let matching = term.isEmpty ? rows : rows.filter {
                (ServingWorkspacePresentation.name($0, models: models) + " " +
                    ServingWorkspacePresentation.provider($0)).localizedCaseInsensitiveContains(term)
            }
            self.rows = matching
            endpoints = endpointRows(matching)
            others = otherRows(matching)
        }

        var message: String? {
            if total == 0 { return "No servers found. Load a model to get an address." }
            if rows.isEmpty { return "No servers match the filter." }
            if endpoints.isEmpty && !filtering { return "Select a discovered server to inspect its address." }
            return nil
        }
    }

    struct RoleRow: Identifiable, Equatable {
        let role: ServingRole
        let slot: EndpointSlot?
        let row: ServingRow?
        let port: Int

        var id: String { "role-\(role.rawValue)" }
        var title: String { role.title }
        var isAssigned: Bool { slot != nil }
        var portText: String { ":\(port)" }
        /// Shown in place of a model name while the role has no endpoint.
        var unassignedText: String { "Not assigned - :\(port)" }
    }

    static let workbenchAPITitle = "Workbench API"
    static let workbenchAPICaption = "Apps call one address and pick a model by name. Each role keeps its own port."

    /// The first Serving row: the shared address and how many endpoints route through it.
    struct WorkbenchAPIRow: Equatable {
        let address: String
        let stateText: String
        let routedCount: Int
        let isRunning: Bool
        let isConfigured: Bool

        var title: String { ServingRolesPresentation.workbenchAPITitle }
        var routedText: String { routedCount == 1 ? "1 model" : "\(routedCount) models" }
        var startTitle: String { isConfigured ? "Start" : "Set up" }
        var stopTitle: String { "Stop" }
        var copyAddressTitle: String { "Copy address" }
        var keyTitle: String { "Workbench key…" }
        var setupTitle: String { "Set up an app…" }
    }

    /// Routed slots are those whose key digest equals the Workbench API digest.
    static func routedCount(slots: [EndpointSlot], digest: String?) -> Int {
        guard let digest else { return 0 }
        return slots.filter { $0.apiKeySHA256 == digest }.count
    }

    static func workbenchAPIRow(settings: FrontDoorSettings?, isRunning: Bool, slots: [EndpointSlot]) -> WorkbenchAPIRow {
        let port = settings?.port ?? FrontDoorEditor.defaultPort
        return WorkbenchAPIRow(address: "http://127.0.0.1:\(port)/v1",
                               stateText: isRunning ? "Running" : settings == nil ? "Not set up" : "Stopped",
                               routedCount: routedCount(slots: slots, digest: settings?.apiKeySHA256),
                               isRunning: isRunning, isConfigured: settings != nil)
    }

    /// One row per role in catalog order; a role's endpoint is the slot that carries it.
    static func roleRows(slots: [EndpointSlot], rows: [ServingRow]) -> [RoleRow] {
        ServingRole.allCases.map { role in
            let slot = slots.first { $0.role == role }
            let row = slot.flatMap { slot in
                rows.first { if case .endpoint(let candidate, _, _) = $0 { return candidate.id == slot.id } else { return false } }
            }
            return RoleRow(role: role, slot: slot, row: row, port: slot?.port ?? role.defaultPort)
        }
    }

    /// Every endpoint slot, running ones first, each group in fleet order.
    static func endpointRows(_ rows: [ServingRow]) -> [ServingRow] {
        let endpoints = rows.filter { if case .endpoint = $0 { return true } else { return false } }
        return endpoints.filter(ServingWorkspacePresentation.isRunning)
            + endpoints.filter { !ServingWorkspacePresentation.isRunning($0) }
    }

    static func rolesTitle(_ rows: [RoleRow]) -> String {
        "Roles · \(rows.filter(\.isAssigned).count) of \(rows.count) assigned"
    }

    /// Servers and inventory entries that no endpoint slot owns.
    static func otherRows(_ rows: [ServingRow]) -> [ServingRow] {
        rows.filter { if case .endpoint = $0 { return false } else { return true } }
    }

    static func othersTitle(count: Int) -> String { "Other servers on this Mac (\(count))" }

    /// Ready Library models the role accepts that no endpoint already serves.
    static func candidates(for role: ServingRole, models: [LibraryModel], slots: [EndpointSlot]) -> [LibraryModel] {
        ServedModelsSelection.candidates(models: models, slots: slots, query: "").filter { accepts(role, $0) }
    }

    static func replacements(for slot: EndpointSlot, models: [LibraryModel], slots: [EndpointSlot], query: String) -> [LibraryModel] {
        guard !slot.isTrainedAdapter, slot.removalStopPending != true else { return [] }
        return ServedModelsSelection.candidates(models: models, slots: slots, query: query).filter { model in
            model.item.signature?.isEmpty == false && (slot.role.map { accepts($0, model) } ?? true)
        }
    }

    /// Whether the role's task types include the model's task.
    static func accepts(_ role: ServingRole, _ model: LibraryModel) -> Bool {
        if role.isChat && RoleRecommendationAdvisor.isNonChatAudioCodec(model) {
            return false
        }
        return role.eligibleTaskTypes.contains(model.item.task?.type ?? .textLLM)
    }
}
