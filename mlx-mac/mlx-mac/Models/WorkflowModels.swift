import Foundation

enum ConversionWorkflowState: String, Codable, Equatable, Sendable {
    case idle
    case inspectingSource
    case existingModelFound
    case previewingConversion
    case readyToConfirm
    case queued
    case running
    case completed
    case verifying
    case verified
    case verificationFailed
    case failed

    /// States a workflow enters exactly once per attempt — the moments a
    /// completion notification makes sense for.
    var isTerminal: Bool {
        switch self {
        case .completed, .verified, .verificationFailed, .failed: return true
        default: return false
        }
    }

    /// A job or verification is running and only a status refresh moves it on.
    var isInFlight: Bool {
        self == .queued || self == .running || self == .verifying
    }
}

/// Outcome handed back to the model workflow by the Conversion Quality Gate.
enum VerificationResolution: Equatable {
    case passed(summary: String)
    case failed(summary: String)
    /// Verification could not run (runtime missing, probe error); the model
    /// stays usable but unverified.
    case unavailable(reason: String)
    case keptAnyway
}

enum ServeWorkflowState: String, Codable, Equatable, Sendable {
    case idle
    case previewing
    case readyToConfirm
    case running
    case stopped
    case failed
}

struct ConversionWorkflow: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourcePath: String
    let sourceModelKey: String?
    let sourceSignature: String?
    let outputPath: String
    let previewHash: String?
    let jobReceipt: String?
    let completedModelPath: String?
    let state: ConversionWorkflowState
    let serveState: ServeWorkflowState
    let message: String?
    let errorMessage: String?
    let createdAt: Date
    let updatedAt: Date
    let lastKnownAgentState: String?
    /// Set for conversions that start from a Hugging Face repo (intake);
    /// `sourcePath` is then `hf://<repo>` for display only.
    var sourceRepo: String? = nil
    /// Optional converter backend id for repo conversions (nil = mlx-lm).
    var backend: String? = nil
    /// Intake's converted-size estimate by bit width ("4", "5", "6", "8"), for progress.
    var estimatedOutputBytes: [String: Int64]? = nil
    /// Intake's model type; selects a backend port's own converter (`--model-type`).
    var modelType: String? = nil
    /// The repository folder holding the checkpoint (`--subfolder`); nil for the root.
    var subfolder: String? = nil
    var localSourcePath: String? = nil
    /// Consent captured by Confirm conversion; old records retain their source.
    var reclaimSourceAfterVerification: Bool? = nil
    /// Bit widths intake or the GGUF scan allows for this source; nil means 4 and 8.
    var allowedBits: [Int]? = nil
    /// The Library selected this sidecar and the conversion preview must include it.
    var expectedProjectorPath: String? = nil
    /// Source quantization label carried from GGUF/config inspection (`Q4_K_M`, `BF16`, `4-bit MLX`).
    var sourceQuantization: String? = nil
    /// Engine quantization advisory captured during conversion preview.
    var quantizationAdvisory: EngineQuantizationAdvisory? = nil

    var persistenceIdentifier: String {
        id.uuidString
    }

    /// The bit width a destination named `…-MLX-<bits>bit` converts to.
    var destinationBits: Int? {
        guard let match = outputPath.range(of: #"-MLX-(\d+)bit$"#, options: .regularExpression) else { return nil }
        return Int(outputPath[match].dropFirst("-MLX-".count).dropLast("bit".count))
    }

    /// Whether this record already says what the agent reports. Reconciliation
    /// skips such records, so repeated status refreshes and every app launch
    /// leave the shared workflow file untouched.
    func reflects(state: ConversionWorkflowState, message: String, errorMessage: String?, agentState: String) -> Bool {
        self.state == state
            && self.message == message
            && self.errorMessage == errorMessage
            && lastKnownAgentState == agentState
    }
}

extension Job {
    /// Receipts are named by destination and rewritten by every run, so a job belongs to the newest record holding its receipt.
    static func owners(of jobs: [Job], among records: [ConversionWorkflow]) -> [UUID: Job] {
        var owners: [UUID: Job] = [:]
        for job in jobs {
            guard let receipt = job.receipt, !receipt.isEmpty,
                  let owner = records.filter({ $0.jobReceipt == receipt }).max(by: { $0.createdAt < $1.createdAt })
            else { continue }
            owners[owner.id] = owners[owner.id] ?? job
        }
        return owners
    }
}
