import Foundation

/// A kind of cross-tab request and the value it carries.
struct HandoffKind<Value: Equatable> {
    fileprivate let name: String
}

extension HandoffKind where Value == LibraryRevealRequest { static var revealModel: Self { Self(name: "revealModel") } }
extension HandoffKind where Value == ModelRuntimeRecoveryRequest { static var recoverModelRuntime: Self { Self(name: "recoverModelRuntime") } }
extension HandoffKind where Value == HostedModelsRequest { static var openHostedModels: Self { Self(name: "openHostedModels") } }
extension HandoffKind where Value == ClientWiringRequest { static var wireClient: Self { Self(name: "wireClient") } }
extension HandoffKind where Value == ClientSetupRequest { static var clientSetup: Self { Self(name: "clientSetup") } }
extension HandoffKind where Value == ComparisonResultsRequest { static var reviewComparisonResults: Self { Self(name: "reviewComparisonResults") } }
extension HandoffKind where Value == FamilyComparisonRequest { static var compareFamily: Self { Self(name: "compareFamily") } }
extension HandoffKind where Value == ComparisonModelRequest { static var compareModel: Self { Self(name: "compareModel") } }
extension HandoffKind where Value == ServingProfileComparisonSetup { static var compareServingProfiles: Self { Self(name: "compareServingProfiles") } }
extension HandoffKind where Value == WorkflowReportImportRequest { static var importWorkflowReport: Self { Self(name: "importWorkflowReport") } }

extension HandoffKind where Value == ServingFocusRequest { static var openServing: Self { Self(name: "openServing") } }
extension HandoffKind where Value == ServeRuntimeRequest { static var serveWithRuntime: Self { Self(name: "serveWithRuntime") } }
extension HandoffKind where Value == ActivityInferenceRequest { static var revealInference: Self { Self(name: "revealInference") } }
extension HandoffKind where Value == EndpointTestResumeRequest { static var reopenPromptTest: Self { Self(name: "reopenPromptTest") } }
extension HandoffKind where Value == ReclaimFocusRequest { static var openReclaim: Self { Self(name: "openReclaim") } }
extension HandoffKind where Value == DiscoverSearchRequest { static var discoverSearch: Self { Self(name: "discoverSearch") } }

struct DiscoverSearchRequest: Equatable {
    let id = UUID()
    let query: String
}

struct ReclaimFocusRequest: Equatable {
    let id = UUID()
    let tab: ReclaimTab
    var doctorFindings: [DoctorFinding]? = nil
    var diagnoses: [String: HFCacheFindingDiagnosis]? = nil
}

struct ActivityInferenceRequest: Equatable {
    let id = UUID()
    let target: ActivityInferenceID
}

struct EndpointTestResumeRequest: Equatable {
    let id = UUID()
    let activityID: UUID
}

/// Opens Run's Start now setup for one model with a runtime selected; serving still needs preview and confirmation.
struct ServeRuntimeRequest: Equatable {
    let id = UUID()
    let modelPath: String
    let runtime: String
}

/// Brings Run's served models, or one served row, into view.
struct ServingFocusRequest: Equatable {
    let id = UUID()
    var rowID: String? = nil
    var showDoctor = false
}

/// Read a recorded comparison; this request never starts or replays inference.
struct ComparisonResultsRequest: Equatable, Identifiable {
    let id = UUID()
    let runID: UUID

    func resolve(in runs: [ComparisonRun]) -> ComparisonRun? { runs.first { $0.id == runID } }

    func selection(in runs: [ComparisonRun], from current: CompareSelection, promptSets: [PromptSet]) -> CompareSelection? {
        resolve(in: runs).map { ComparePresentation.pick($0, from: current, promptSets: promptSets) }
    }
}

/// Opens Library's Hosted models source, optionally selecting one saved connection.
struct HostedModelsRequest: Equatable {
    var host: ModelHost? = nil
}

/// Opens Compare's workflow report review; importing still requires review.
struct WorkflowReportImportRequest: Equatable {
    let id = UUID()
}

struct ClientSetupRequest: Equatable {
    let id = UUID()
}

/// Pending cross-tab requests, at most one per kind. A sender posts a request before selecting the
/// destination route; that route reads it while active and finishes it once applied or rejected.
/// A request the route cannot apply yet stays pending, and finishing one never clears a newer one.
struct RouteHandoffs {
    private var pending: [String: Any] = [:]

    subscript<Value>(kind: HandoffKind<Value>) -> Value? { pending[kind.name] as? Value }

    mutating func send<Value>(_ value: Value, as kind: HandoffKind<Value>) {
        pending[kind.name] = value
    }

    mutating func finish<Value>(_ value: Value, as kind: HandoffKind<Value>) {
        if self[kind] == value { pending[kind.name] = nil }
    }

    /// Reads and finishes in one step, for requests applied as soon as their route is active.
    mutating func take<Value>(_ kind: HandoffKind<Value>) -> Value? {
        defer { pending[kind.name] = nil }
        return self[kind]
    }
}

extension HandoffKind where Value == UseModelRequest { static var useModel: Self { Self(name: "useModel") } }

/// Opens a work session without starting a model server or inference.
struct UseModelRequest: Equatable {
    let id = UUID()
    let modelPath: String
    var server: ServerInfo? = nil
}

extension HandoffKind where Value == UseServerReviewRequest { static var returnToUse: Self { Self(name: "returnToUse") } }

/// Keeps a conversation reachable while the existing server review is open.
struct UseServerReviewRequest: Equatable {
    let id = UUID()
    let sessionID: UUID
    let modelPath: String
}
