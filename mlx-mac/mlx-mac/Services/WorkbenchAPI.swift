import Foundation
import Darwin
import os

struct AgentMemoryBudget: Decodable, Sendable {
    let limitBytes: Int64
    let reserveBytes: Int64
    let accountedBytes: Int64
    let withinBudget: Bool
    enum CodingKeys: String, CodingKey {
        case limitBytes = "limit_bytes", reserveBytes = "reserve_bytes"
        case accountedBytes = "accounted_bytes", withinBudget = "within_budget"
    }
}

private struct AgentMemoryBudgetEnvelope: Decodable, Sendable {
    let agentBudget: AgentMemoryBudget?
    enum CodingKeys: String, CodingKey { case agentBudget = "agent_budget" }
}

// MARK: - WorkbenchAPI
//
// Typed wrapper over CLIProcess mirroring mlx_workbench/bridge.py. Every method
// runs one mlx-agent subcommand, then decodes the unwrapped `data` payload.

actor WorkbenchAPI {
    /// One blocking mlx-agent invocation returning the unwrapped `data` payload.
    typealias AgentCommand = @Sendable (_ agentPath: String, _ argv: [String], _ isScout: Bool, _ timeout: TimeInterval?) throws -> [String: Any]
    typealias TaskEnvelopeCommand = @Sendable (_ agentPath: String, _ argv: [String], _ timeout: TimeInterval?) throws -> [String: Any]

    private let cli: CLIProcess
    private let command: AgentCommand?
    private let taskEnvelopeCommand: TaskEnvelopeCommand?
    private let endpointKeyFile: @Sendable (String) throws -> String
    private var agentPath: String
    let receiptDirectory: String
    private var engineGeneration = UUID()
    private var discoverySupported: Bool?
    private var discoveryCheckedAt: Date?
    private var scopedDoctorSupported = false
    private var scopedWatchSupported = false
    private var preparedUpdatesSupported = false
    private var modelStorageSupported = false
    private var activeCommands: [CommandLane: Int] = [:]
    private var waitingCommands: [CommandLane: [WaitingCommand]] = [:]
    private let taskStateDirectory: URL?
    nonisolated var taskArtifactsRoot: URL {
        taskStateDirectory ?? WorkbenchStatePaths.userHome().appendingPathComponent("Library/Application Support/mlx-agent/tasks", isDirectory: true)
    }

    init(
        cli: CLIProcess,
        agentPath: String,
        receiptDirectory: String = WorkbenchStatePaths.applicationSupport().path,
        command: AgentCommand? = nil,
        taskEnvelopeCommand: TaskEnvelopeCommand? = nil,
        taskStateDirectory: URL? = nil,
        endpointKeyFile: @escaping @Sendable (String) throws -> String = { try EndpointCredentialStore.ensurePrivateKeyFile(for: $0) }
    ) {
        self.cli = cli
        self.command = command
        self.taskEnvelopeCommand = taskEnvelopeCommand
        self.agentPath = agentPath
        self.receiptDirectory = receiptDirectory
        self.taskStateDirectory = taskStateDirectory
        self.endpointKeyFile = endpointKeyFile
    }

    func setAgentPath(_ path: String) {
        agentPath = path
        engineGeneration = UUID()
        discoverySupported = nil
        discoveryCheckedAt = nil
        scopedDoctorSupported = false
        scopedWatchSupported = false
        preparedUpdatesSupported = false
        modelStorageSupported = false
    }

    var resolvedAgentPath: String { agentPath }

    private enum CommandLane: Hashable, Sendable {
        case discovery, status, recovery, submission, general

        var limit: Int {
            switch self {
            case .discovery: 1
            case .status, .recovery, .submission: 2
            case .general: 4
            }
        }

        static func forCommand(_ argv: [String], useWorker: Bool) -> Self {
            let command = Array(argv.prefix(2))
            switch command {
            case ["serve", "discover"]: return .discovery
            case ["serve", "status"]: return useWorker ? .status : .recovery
            case ["convert", "status"], ["task", "status"], ["task", "list"], ["intake", "status"], ["lora", "status"]:
                return .status
            case ["serve", "stop"], ["serve", "unload"], ["serve", "policy"], ["serve", "reclaim-cache"],
                 ["task", "cancel"], ["lora", "stop"]: return .recovery
            case ["task", "start"]: return .submission
            case ["serve", "start"], ["convert", "start"], ["lora", "start"], ["intake", "fetch"],
                 ["backend", "install"], ["fuse", "start"]:
                return argv.contains("--confirm") ? .submission : .general
            default:
                return ["transcribe", "generate", "decide", "describe"].contains(argv.first ?? "") ? .submission : .general
            }
        }
    }

    private struct WaitingCommand {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
        let expiry: Task<Void, Never>
    }

    private static var commandBusy: BridgeError {
        .remote(code: "engine_busy", message: "Workbench's engine command queue is busy.",
                remediation: "Wait for a running command to finish, then retry.")
    }

    private func acquireCommand(_ lane: CommandLane, timeout: TimeInterval?, cancellable: Bool) async throws -> TimeInterval? {
        if cancellable { try Task.checkCancellation() }
        if activeCommands[lane, default: 0] < lane.limit {
            activeCommands[lane, default: 0] += 1
            return timeout
        }
        guard waitingCommands[lane, default: []].count < 16 else { throw Self.commandBusy }
        let id = UUID()
        let began = ProcessInfo.processInfo.systemUptime
        let wait = min(10, timeout ?? 10)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                    await self?.removeCommand(id, lane: lane, error: Self.commandBusy)
                }
                waitingCommands[lane, default: []].append(.init(id: id, continuation: continuation, expiry: expiry))
            }
        } onCancel: {
            if cancellable { Task { await self.removeCommand(id, lane: lane, error: CancellationError()) } }
        }
        return timeout.map { $0 - (ProcessInfo.processInfo.systemUptime - began) }
    }

    private func removeCommand(_ id: UUID, lane: CommandLane, error: Error) {
        guard let index = waitingCommands[lane]?.firstIndex(where: { $0.id == id }),
              let item = waitingCommands[lane]?.remove(at: index) else { return }
        item.expiry.cancel()
        item.continuation.resume(throwing: error)
    }

    private func releaseCommand(_ lane: CommandLane) {
        if let item = waitingCommands[lane]?.first {
            waitingCommands[lane]?.removeFirst()
            item.expiry.cancel()
            item.continuation.resume()
        } else {
            activeCommands[lane, default: 1] -= 1
        }
    }

    // MARK: - Raw

    /// Blocking subprocess waits belong on a dispatch worker, not Swift's cooperative pool.
    /// Suspending this actor also lets serve status, scan and endpoint reconciliation proceed.
    func raw(_ argv: [String], isScout: Bool = false, timeout: TimeInterval? = nil, cancellable: Bool = false,
             useWorker: Bool = true) async throws -> [String: Any] {
        let generation = engineGeneration
        let lane = CommandLane.forCommand(argv, useWorker: useWorker)
        let timeout = try await acquireCommand(lane, timeout: timeout, cancellable: cancellable)
        defer { releaseCommand(lane) }
        try requireEngineGeneration(generation)
        if let timeout, timeout <= 0 { throw BridgeError.skillTimeout }
        let command = self.command
        let cli = self.cli
        let agentPath = self.agentPath
        let cancellation = cancellable ? CLIInvocationCancellation() : nil
        return try await withTaskCancellationHandler {
            if cancellable { try Task.checkCancellation() }
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        if cancellation?.isRequested == true { throw CancellationError() }
                        let result: [String: Any]
                        if let command { result = try command(agentPath, argv, isScout, timeout) }
                        else { result = try cli.run(agentPath: agentPath, argv: argv, isScout: isScout, timeout: timeout, cancellation: cancellation, useWorker: useWorker) }
                        if cancellation?.isRequested == true { throw CancellationError() }
                        continuation.resume(returning: result)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { cancellation?.cancel() }
    }

    private func runOffActor<T: Decodable & Sendable>(_ type: T.Type, _ argv: [String], timeout: TimeInterval) async throws -> T {
        try Self.decode(type, from: await raw(argv, timeout: timeout, cancellable: true))
    }

    private func readCurrent(_ argv: [String], timeout: TimeInterval? = nil, cancellable: Bool = false,
                             useWorker: Bool = true) async throws -> [String: Any] {
        let generation = engineGeneration
        let result = try await raw(argv, timeout: timeout, cancellable: cancellable, useWorker: useWorker)
        try requireEngineGeneration(generation)
        return result
    }

    /// Ask the selected engine for a new key or inspect a file explicitly chosen in the wizard.
    /// The CLI returns only the file path and digest. Only our own temporary file is disposable.
    func servingKey(from source: URL? = nil) async throws -> String {
        if let source {
            guard source.isFileURL else { throw WorkflowEvidenceError.invalid("Choose a local serving key file.") }
            return try await verifiedServingKey(source, action: "inspect")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw WorkflowEvidenceError.invalid("Could not prepare a private directory for the serving key.")
        }
        // A cancelled CLI may have left a staging file beside the final key.
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("serving.key")
        return try await verifiedServingKey(file, action: "create")
    }

    private func verifiedServingKey(_ file: URL, action: String) async throws -> String {
        let reply = try await readCurrent(["serve", "key", action, "--api-key-file", file.path],
                                          timeout: 15, cancellable: true, useWorker: false)
        try Task.checkCancellation()
        let invalid = WorkflowEvidenceError.invalid("Could not verify the private key file returned by MLX Agent.")
        guard reply["api_key_file"] as? String == file.path, let digest = reply["api_key_sha256"] as? String else {
            throw invalid
        }
        // Reopen without following links, then check the exact bytes being handed to Keychain.
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0, (32...512).contains(info.st_size),
              let data = try handle.read(upToCount: 513), data.count == info.st_size,
              let raw = String(data: data, encoding: .ascii) else { throw invalid }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard EndpointCredentialStore.digest(token) == digest else { throw invalid }
        return token
    }

    // MARK: - Durable inference tasks

    func agentMemoryBudget() async throws -> AgentMemoryBudget? {
        try await runOffActor(AgentMemoryBudgetEnvelope.self, ["serve", "budget"], timeout: 15).agentBudget
    }

    func configureAgentMemoryBudget(limitGB: Double, reserveGB: Double) async throws -> AgentMemoryBudget {
        guard limitGB.isFinite, reserveGB.isFinite, limitGB > 0, reserveGB >= 0, reserveGB < limitGB else {
            throw WorkflowEvidenceError.invalid("Enter a positive memory limit and a smaller transient reserve.")
        }
        return try await runOffActor(AgentMemoryBudget.self,
            ["serve", "budget", "--limit-gb", String(limitGB), "--reserve-gb", String(reserveGB)], timeout: 15)
    }

    func taskCapabilities() async throws -> TaskCapabilities {
        try Self.decodeTask(TaskCapabilities.self, envelope: await taskEnvelope(["task", "capabilities"], timeout: 15))
    }

    func taskMediaCapabilities(modelPath: String) async throws -> TaskCapabilities {
        try Self.decodeTask(TaskCapabilities.self, envelope: await taskEnvelope(["task", "capabilities", "--model-path", modelPath], timeout: 15))
    }

    func taskStart(_ request: TaskRequest) async throws -> TaskRecord {
        try request.validate()
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("mlx-task-request-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let file = staging.appendingPathComponent("request.json")
        guard FileManager.default.createFile(atPath: file.path, contents: try JSONEncoder().encode(request), attributes: [.posixPermissions: 0o600]) else {
            throw BridgeError.skillUnavailable
        }
        let envelope: [String: Any]
        do {
            envelope = try await taskEnvelope(taskArguments(["task", "start", "--request", file.path]), timeout: 20, trackLaunch: true)
        }
        catch let failure as TaskInvocationFailure {
            if failure.launched { throw TaskStartOutcomeUnknown() }
            throw failure.underlying
        }
        if envelope["__mlx_cli_response_unreadable"] as? Bool == true { throw TaskStartOutcomeUnknown() }
        if let error = Self.taskError(envelope) { throw error }
        do { return try Self.decodeTaskRecord(envelope) }
        catch { throw TaskStartOutcomeUnknown() }
    }

    func taskStatus(id: String) async throws -> TaskRecord {
        try Self.decodeTaskRecord(await taskEnvelope(taskArguments(["task", "status", "--id", try Self.taskUUID(id)]), timeout: 10), includeProgress: true)
    }

    func taskList(limit: Int = 20) async throws -> TaskPage {
        guard (1...100).contains(limit) else { throw TaskProtocolError.invalidRequest }
        return try Self.decodeTask(TaskPage.self, envelope: await taskEnvelope(taskArguments(["task", "list", "--limit", String(limit)]), timeout: 15))
    }

    func taskActiveList() async throws -> TaskPage {
        let envelope = try await taskEnvelope(taskArguments(["task", "list", "--active", "--limit", "100"]), timeout: 15)
        if envelope["__mlx_cli_task_active_list_unsupported"] as? Bool == true {
            return try await taskList(limit: 100)
        }
        return try Self.decodeTask(TaskPage.self, envelope: envelope)
    }

    func taskResult(id: String) async throws -> TaskResultResponse {
        try Self.decodeTask(TaskResultResponse.self, envelope: await taskEnvelope(taskArguments(["task", "result", "--id", try Self.taskUUID(id)])))
    }

    func taskCancel(id: String) async throws -> TaskRecord {
        try Self.decodeTaskRecord(await taskEnvelope(taskArguments(["task", "cancel", "--id", try Self.taskUUID(id)])))
    }

    func taskVerifyModel(id: String) async throws -> TaskModelVerification {
        try Self.decodeTask(TaskModelVerification.self, envelope: await taskEnvelope(taskArguments(["task", "verify-model", "--id", try Self.taskUUID(id)])))
    }

    func taskStatus(id: String, stateDirectory: URL) async throws -> TaskRecord {
        return try Self.decodeTaskRecord(await taskEnvelope(["task", "status", "--id", try Self.taskUUID(id)] + ["--state-dir", stateDirectory.path]))
    }

    func taskList(limit: Int, stateDirectory: URL) async throws -> TaskPage {
        guard (1...100).contains(limit) else { throw TaskProtocolError.invalidRequest }
        return try Self.decodeTask(TaskPage.self, envelope: await taskEnvelope(["task", "list", "--limit", String(limit)] + ["--state-dir", stateDirectory.path]))
    }

    func taskResult(id: String, stateDirectory: URL) async throws -> TaskResultResponse {
        return try Self.decodeTask(TaskResultResponse.self, envelope: await taskEnvelope(["task", "result", "--id", try Self.taskUUID(id)] + ["--state-dir", stateDirectory.path]))
    }

    func taskVerifyModel(id: String, stateDirectory: URL) async throws -> TaskModelVerification {
        return try Self.decodeTask(TaskModelVerification.self, envelope: await taskEnvelope(["task", "verify-model", "--id", try Self.taskUUID(id)] + ["--state-dir", stateDirectory.path]))
    }

    private func taskArguments(_ argv: [String]) -> [String] {
        guard let taskStateDirectory else { return argv }
        return argv + ["--state-dir", taskStateDirectory.path]
    }

    private static func taskUUID(_ value: String) throws -> String {
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { throw TaskProtocolError.invalidIdentifier }
        return uuid.uuidString.lowercased()
    }

    private func taskEnvelope(_ argv: [String], timeout: TimeInterval = 300, trackLaunch: Bool = false) async throws -> [String: Any] {
        let generation = engineGeneration
        let lane = CommandLane.forCommand(argv, useWorker: true)
        let remaining = try await acquireCommand(lane, timeout: timeout, cancellable: true) ?? timeout
        defer { releaseCommand(lane) }
        try requireEngineGeneration(generation)
        guard remaining > 0 else { throw BridgeError.skillTimeout }
        let cli = self.cli, agentPath = self.agentPath
        let injected = self.taskEnvelopeCommand, injectedCommand = self.command
        let launched = ChildLaunchState()
        let cancellation = CLIInvocationCancellation()
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            if cancellation.isRequested { throw CancellationError() }
                            let envelope: [String: Any]
                             if let injected { envelope = try injected(agentPath, argv + ["--json"], remaining) }
                             else if let injectedCommand {
                                 envelope = ["status": "ok", "data": try injectedCommand(agentPath, argv + ["--json"], false, remaining)]
                             } else {
                                 envelope = try cli.run(agentPath: agentPath, argv: argv, timeout: remaining, cancellation: cancellation,
                                                        preserveEnvelope: true, onChildLaunched: trackLaunch ? launched.mark : nil)
                            }
                            if cancellation.isRequested { throw CancellationError() }
                            continuation.resume(returning: envelope)
                        } catch { continuation.resume(throwing: TaskInvocationFailure(launched: launched.value, underlying: error)) }
                    }
                }
            } onCancel: { cancellation.cancel() }
        } catch let failure as TaskInvocationFailure {
            throw trackLaunch ? failure : failure.underlying
        }
    }

    private static func decodeTask<T: Decodable>(_ type: T.Type, envelope: [String: Any]) throws -> T {
        if let error = taskError(envelope) { throw error }
        guard envelope["__mlx_cli_response_unreadable"] as? Bool != true,
              envelope["status"] as? String == "ok",
              let data = envelope["data"] as? [String: Any] else { throw BridgeError.skillOutputUnreadable }
        return try decode(type, from: data)
    }

    private static func decodeTaskRecord(_ envelope: [String: Any], includeProgress: Bool = false) throws -> TaskRecord {
        if let error = taskError(envelope) { throw error }
        guard envelope["status"] as? String == "ok",
              let data = envelope["data"] as? [String: Any],
              let record = data["task"] as? [String: Any] else { throw BridgeError.skillOutputUnreadable }
        var decoded = try decode(TaskRecord.self, from: record)
        if includeProgress, decoded.state.isActive, let progress = data["progress"] as? [String: Any] {
            decoded.progress = try? decode(TaskProgress.self, from: progress)
        }
        return decoded
    }

    private static func taskError(_ envelope: [String: Any]) -> TaskEngineError? {
        guard envelope["__mlx_cli_response_unreadable"] as? Bool != true,
              envelope["status"] as? String == "error",
              let raw = envelope["error"] as? [String: Any],
              let detail = try? decode(TaskErrorDetail.self, from: raw) else { return nil }
        let rawTask = (envelope["data"] as? [String: Any])?["task"] as? [String: Any]
        let task = rawTask.flatMap { try? decode(TaskRecord.self, from: $0) }
        return TaskEngineError(detail: detail, task: task)
    }

    private final class ChildLaunchState: Sendable {
        private let launched = OSAllocatedUnfairLock(initialState: false)
        var value: Bool { launched.withLock { $0 } }
        func mark() { launched.withLock { $0 = true } }
    }

    private struct TaskInvocationFailure: Error, LocalizedError {
        let launched: Bool
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    func health() -> (ok: Bool, path: String, cli: String, message: String) {
        return cli.agentHealth(agentPath: agentPath)
    }

    /// Experiment operations share the agent's durable store and sealed projections.
    func labWorkspace(request: LabRequest, store: URL, reviewer: String, timeout: TimeInterval? = nil) async throws -> LabResponse {
        let requestDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: requestDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: requestDirectory) }
        let file = requestDirectory.appendingPathComponent("request.json")
        try JSONEncoder().encode(request).write(to: file, options: .atomic)
        return try await runOffActor(LabResponse.self, [
            "lab", "--database", store.appendingPathComponent("experiments.sqlite3").path,
            "--artifacts", store.appendingPathComponent("artifacts").path,
            "--reviewer-id", reviewer, "workspace", "--request", file.path
        ], timeout: timeout ?? (["run", "training-evaluate", "study-run"].contains(request.operation) ? 86_400 : 300))
    }

    func conversionQueue(_ request: LabValue, timeout: TimeInterval = 300) async throws -> QueueResponse {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("request.json")
        try JSONEncoder().encode(request).write(to: file, options: .atomic)
        return try await runOffActor(QueueResponse.self, [
            "lab", "queue", "--receipts-dir", receiptDirectory, "--request", file.path
        ], timeout: timeout)
    }

    // MARK: - Scan

    func scan(ggufRoots: [String], mlxRoots: [String], signatures: Bool,
              limit: Int? = nil, compareAssets: Bool = false, assetExcludeRoots: [String] = []) async throws -> ScanResult {
        var argv = ["convert", "scan"]
        for root in ggufRoots {
            argv.append(contentsOf: ["--gguf-root", root])
        }
        for root in mlxRoots {
            argv.append(contentsOf: ["--mlx-root", root])
        }
        if !signatures {
            argv.append("--no-signature")
        }
        if let limit {
            argv.append(contentsOf: ["--limit", String(limit)])
        }
        if compareAssets { argv.append("--compare-assets") }
        for root in assetExcludeRoots { argv.append(contentsOf: ["--asset-exclude-root", root]) }
        do {
            return try Self.decodeScan(await readCurrent(argv, timeout: compareAssets ? 600 : nil, cancellable: true))
        } catch let BridgeError.remote(code, message, _) where code == "skill_output_unreadable"
            && message.contains("unrecognized arguments:") && message.contains("--asset-exclude-root") {
            throw BridgeError.remote(code: "engine_update_required", message: "This engine cannot exclude quarantine from model-file scanning.",
                                     remediation: "Update the engine in Health, then scan again.")
        } catch BridgeError.skillTimeout {
            throw BridgeError.remote(
                code: "skill_timeout",
                message: "Library scanning timed out.",
                remediation: "Retry the scan. If it times out again, check model folders in Settings for unavailable drives or unnecessarily broad folders."
            )
        }
    }

    // MARK: - Convert

    /// Convert/serve/lora/fuse previews wrap their plan in
    /// `{plan, requires_confirmation}` (observed mlx-agent ≥ v0.5.x); the
    /// preview hash and plan fields live inside `plan`. Older agents returned
    /// the fields at the top level — accept both.
    static func unwrapPlan(_ data: [String: Any]) -> [String: Any] {
        if let plan = data["plan"] as? [String: Any], plan["preview_hash"] != nil {
            return plan
        }
        return data
    }

    func convertPreview(ggufPath: String, qBits: Int, out: String?) async throws -> [String: Any] {
        var argv = ["convert", "start", "--gguf", ggufPath, "--q-bits", String(qBits)]
        if let out { argv.append(contentsOf: ["--out", out]) }
        return Self.unwrapPlan(try await raw(argv))
    }

    func convertRepoPreview(repo: String, qBits: Int, out: String?,
                            hfCache: String?, backend: String? = nil, modelType: String? = nil,
                            subfolder: String? = nil, sourcePath: String? = nil) async throws -> [String: Any] {
        var argv = ["convert", "start", "--repo", repo, "--q-bits", String(qBits)]
        if let out { argv.append(contentsOf: ["--out", out]) }
        if let hfCache { argv.append(contentsOf: ["--hf-cache", hfCache]) }
        if let backend { argv.append(contentsOf: ["--backend", backend]) }
        if let modelType { argv.append(contentsOf: ["--model-type", modelType]) }
        if let subfolder { argv.append(contentsOf: ["--subfolder", subfolder]) }
        if let sourcePath { argv.append(contentsOf: ["--source-path", sourcePath]) }
        return Self.unwrapPlan(try await raw(argv))
    }

    func convertStart(ggufPath: String, qBits: Int, out: String?,
                      previewHash: String) async throws -> [String: Any] {
        var argv = [
            "convert", "start", "--gguf", ggufPath, "--q-bits", String(qBits),
            "--confirm", "--preview-hash", previewHash,
            // Without this the agent derives its receipts dir from the CWD,
            // which for a GUI app is "/" — a read-only filesystem.
            "--receipts-dir", receiptDirectory,
        ]
        if let out { argv.append(contentsOf: ["--out", out]) }
        return try await raw(argv)
    }

    func convertRepoStart(repo: String, qBits: Int, out: String?,
                          hfCache: String?, previewHash: String,
                          backend: String? = nil, modelType: String? = nil, subfolder: String? = nil, sourcePath: String? = nil) async throws -> [String: Any] {
        var argv = [
            "convert", "start", "--repo", repo, "--q-bits", String(qBits),
            "--confirm", "--preview-hash", previewHash,
            "--receipts-dir", receiptDirectory,
        ]
        if let out { argv.append(contentsOf: ["--out", out]) }
        if let hfCache { argv.append(contentsOf: ["--hf-cache", hfCache]) }
        if let backend { argv.append(contentsOf: ["--backend", backend]) }
        if let modelType { argv.append(contentsOf: ["--model-type", modelType]) }
        if let subfolder { argv.append(contentsOf: ["--subfolder", subfolder]) }
        if let sourcePath { argv.append(contentsOf: ["--source-path", sourcePath]) }
        return try await raw(argv)
    }

    // MARK: - Intake

    static func decode<T: Decodable>(_ type: T.Type, from data: [String: Any]) throws -> T {
        let json = try JSONSerialization.data(withJSONObject: data)
        return try JSONDecoder().decode(T.self, from: json)
    }

    /// One clip through a converted speech model (`convert transcribe`, read-only).
    func transcribe(path: String, audio: String, language: String?) async throws -> TranscriptionResult {
        var argv = ["convert", "transcribe", "--path", path, "--audio", audio]
        if let language { argv += ["--language", language] }
        return try await runOffActor(TranscriptionResult.self, argv, timeout: 600)
    }

    /// Typed questions about a state answered by a converted classification model (`convert decide`, read-only).
    func decide(path: String, request: String) async throws -> DecisionResult {
        try await runOffActor(DecisionResult.self, ["convert", "decide", "--path", path, "--request", request], timeout: 600)
    }

    /// One System One request body through `convert decide`; its private request file lasts only for the call.
    func decide(path: String, requestBody: Data) async throws -> DecisionResult {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("mlx-decide-request-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let file = staging.appendingPathComponent("request.json")
        guard FileManager.default.createFile(atPath: file.path, contents: requestBody, attributes: [.posixPermissions: 0o600]) else {
            throw BridgeError.skillUnavailable
        }
        return try await decide(path: path, request: file.path)
    }

    /// One prompt rendered to a new PNG by a converted image model (`convert generate`).
    func generate(path: String, out: String, request: ImageRequest) async throws -> GenerationResult {
        try await runOffActor(GenerationResult.self, [
            "convert", "generate", "--path", path, "--prompt", request.prompt, "--out", out,
            "--width", String(request.size), "--height", String(request.size),
            "--steps", String(request.steps), "--seed", String(request.seed), "--timeout", "3600",
        ], timeout: 3700)
    }

    static func speakArguments(path: String, text: String, out: String) -> [String] {
        ["convert", "speak", "--path", path, "--text=\(text)", "--out", out, "--timeout", "600"]
    }

    static func musicArguments(path: String, caption: String, out: String, parameters: MediaParameters) -> [String] {
        ["convert", "music", "--path", path, "--caption=\(caption)", "--lyrics=\(parameters.lyrics ?? "[instrumental]")",
         "--out", out, "--duration", String(parameters.durationSeconds ?? 15), "--steps", String(parameters.steps ?? 30),
         "--seed", String(parameters.seed ?? 42), "--timeout", "3600"]
    }

    func music(path: String, caption: String, out: String, parameters: MediaParameters) async throws -> SpeakResult {
        try await runOffActor(SpeakResult.self, Self.musicArguments(path: path, caption: caption, out: out, parameters: parameters), timeout: 3700)
    }

    /// One sentence spoken into a new WAV by a converted text-to-speech model (`convert speak`).
    /// The text is one `--text=` token so a sentence that starts with a dash still parses.
    func speak(path: String, text: String, out: String) async throws -> SpeakResult {
        try await runOffActor(SpeakResult.self, Self.speakArguments(path: path, text: text, out: out), timeout: 700)
    }

    /// Videos shrink to this many pixels per frame: at the agent's default cap the 3B vision model mis-describes the clip.
    static let describeVideoMaxPixels = 200_704

    static func describeArguments(path: String, prompt: String, image: String?, video: String?, maxTokens: Int) -> [String] {
        var argv = [
            "convert", "describe", "--path", path, "--prompt=\(prompt)",
            "--max-tokens", String(maxTokens), "--timeout", "900",
        ]
        if let image { argv += ["--image", image] }
        if let video { argv += ["--video", video, "--max-pixels", String(describeVideoMaxPixels)] }
        return argv
    }

    /// One question about an image or a video answered by a converted vision-language model (`convert describe`).
    func describe(path: String, prompt: String, image: String?, video: String?, maxTokens: Int) async throws -> DescribeResult {
        try await runOffActor(
            DescribeResult.self,
            Self.describeArguments(path: path, prompt: prompt, image: image, video: video, maxTokens: maxTokens),
            timeout: 1000
        )
    }

    static func videoArguments(path: String, prompt: String, out: String, parameters: MediaParameters) -> [String] {
        var argv = ["convert", "video", "--path", path, "--prompt=\(prompt)", "--out", out, "--timeout", "3600"]
        if let width = parameters.width ?? parameters.size { argv += ["--width", String(width)] }
        if let height = parameters.height ?? parameters.size { argv += ["--height", String(height)] }
        if let frames = parameters.frames { argv += ["--frames", String(frames)] }
        if let fps = parameters.fps { argv += ["--fps", String(fps)] }
        if let steps = parameters.steps { argv += ["--steps", String(steps)] }
        if let seed = parameters.seed { argv += ["--seed", String(seed)] }
        if let mode = parameters.denoiserCache { argv += ["--denoiser-cache", mode] }
        if let memory = parameters.cacheMemoryMiB { argv += ["--cache-memory-mib", String(memory)] }
        return argv
    }

    /// One prompt rendered into a new MP4 by a converted video model (`convert video`).
    func video(path: String, prompt: String, out: String, parameters: MediaParameters) async throws -> VideoResult {
        try await validateMediaReuse(path: path, kind: .videoGeneration, parameters: parameters)
        return try await runOffActor(
            VideoResult.self,
            Self.videoArguments(path: path, prompt: prompt, out: out, parameters: parameters),
            timeout: 3700
        )
    }

    static func meshArguments(path: String, image: String, out: String, parameters: MediaParameters) -> [String] {
        var argv = ["convert", "mesh", "--path", path, "--image", image, "--out", out, "--timeout", "3600"]
        if let steps = parameters.steps { argv += ["--steps", String(steps)] }
        if let seed = parameters.seed { argv += ["--seed", String(seed)] }
        if let resolution = parameters.meshResolution { argv += ["--resolution", String(resolution)] }
        if let mode = parameters.denoiserCache { argv += ["--denoiser-cache", mode] }
        if let memory = parameters.cacheMemoryMiB { argv += ["--cache-memory-mib", String(memory)] }
        return argv
    }

    func mesh(path: String, image: String, out: String, parameters: MediaParameters) async throws -> MeshResult {
        try await validateMediaReuse(path: path, kind: .meshGeneration, parameters: parameters)
        return try await runOffActor(MeshResult.self, Self.meshArguments(path: path, image: image, out: out, parameters: parameters), timeout: 3700)
    }

    private func validateMediaReuse(path: String, kind: TaskKind, parameters: MediaParameters) async throws {
        let values = try parameters.reuseParameters
        guard parameters.denoiserCache == "adaptive" else { return }
        let capabilities = try await taskMediaCapabilities(modelPath: path)
        try capabilities.validateReuse(TaskRequest(kind: kind, modelPath: path, parameters: values))
    }

    func intakeResolve(source: String, revision: String? = nil) async throws -> IntakeResolution {
        var argv = ["intake", "resolve", source]
        if let revision { argv += ["--revision", revision] }
        return try Self.decode(IntakeResolution.self, from: await raw(argv, timeout: 45))
    }

    func backendList() async throws -> BackendList {
        try Self.decode(BackendList.self, from: await raw(["backend", "list", "--receipts-dir", receiptDirectory]))
    }

    func backendInstallPreview(id: String) async throws -> [String: Any] {
        Self.unwrapPlan(try await raw(["backend", "install", id, "--receipts-dir", receiptDirectory]))
    }

    func backendInstallStart(id: String, previewHash: String) async throws -> [String: Any] {
        try await raw(["backend", "install", id, "--confirm", "--preview-hash", previewHash,
                       "--receipts-dir", receiptDirectory])
    }

    private static func fetchArguments(_ request: IntakeFetchRequest) -> [String] {
        var argv = ["intake", "fetch", request.source, "--revision", request.revision]
        if let file = request.file { argv += ["--file", file] }
        for file in request.additionalFiles { argv += ["--additional-file", file] }
        if let localDir = request.localDir { argv += ["--local-dir", localDir] }
        if request.file == nil, let modelType = request.modelType { argv += ["--model-type", modelType] }
        return argv
    }

    func intakeFetchPreview(_ request: IntakeFetchRequest) async throws -> [String: Any] {
        let generation = engineGeneration
        if request.localDir != nil {
            guard ModelUpdateReview.isCommit(request.revision) else { throw WorkflowEvidenceError.invalid("Resolve an immutable model revision before downloading.") }
            try await requireModelStorageAdmission()
            try requireEngineGeneration(generation)
        }
        return Self.unwrapPlan(try await raw(Self.fetchArguments(request) + ["--receipts-dir", receiptDirectory]))
    }

    func intakeFetchStart(_ request: IntakeFetchRequest, previewHash: String) async throws -> [String: Any] {
        let generation = engineGeneration
        if request.localDir != nil {
            guard ModelUpdateReview.isCommit(request.revision) else { throw WorkflowEvidenceError.invalid("Resolve an immutable model revision before downloading.") }
            try await requireModelStorageAdmission()
            try requireEngineGeneration(generation)
        }
        return try await raw(Self.fetchArguments(request) + ["--confirm", "--preview-hash", previewHash,
                                                      "--receipts-dir", receiptDirectory])
    }

    func intakeStatus() async throws -> [FetchJob] {
        let data = try await raw(["intake", "status", "--receipts-dir", receiptDirectory])
        let jobs = (data["jobs"] as? [[String: Any]]) ?? []
        return try jobs.map { try Self.decode(FetchJob.self, from: $0) }
    }

    func portAnalysis(source: String) async throws -> PortAnalysis {
        try Self.decode(PortAnalysis.self, from: await raw(["intake", "port-analysis", source], timeout: 90))
    }

    func portPlan(source: String, endpoint: String, model: String) async throws -> PortPlanResult {
        try Self.decode(PortPlanResult.self, from: await raw(
            ["intake", "port-plan", source, "--endpoint", endpoint, "--model", model],
            timeout: 960
        ))
    }

    // MARK: - Jobs

    func convertStatus(timeout: TimeInterval? = nil, cancellable: Bool = false) async throws -> [Job] {
        let data = try await readCurrent(["convert", "status", "--receipts-dir", receiptDirectory], timeout: timeout, cancellable: cancellable)
        guard let jobs = Self.jobs(from: data) else {
            throw BridgeError.remote(code: "invalid_conversion_status", message: "The engine returned unreadable conversion status.",
                                     remediation: "Refresh Activity or check the engine in Health.")
        }
        return jobs
    }

    func serveStatus(timeout: TimeInterval? = nil) async throws -> [ServerInfo] {
        try await serveStatus(receiptsDirectory: receiptDirectory, timeout: timeout)
    }

    func serveStatus(receiptsDirectory: String, timeout: TimeInterval? = nil, useWorker: Bool = true) async throws -> [ServerInfo] {
        let data = try await readCurrent(["serve", "status", "--receipts-dir", receiptDirectory], timeout: timeout,
                                         cancellable: timeout != nil, useWorker: useWorker)
        guard let servers = Self.servers(from: data, defaultReceiptsDirectory: receiptDirectory) else {
            throw BridgeError.remote(code: "invalid_service_inventory", message: "The engine returned unreadable server status.", remediation: "Update the engine and refresh serving status.")
        }
        return servers
    }

    func discoverServingServices() async throws -> ServingEngineSnapshot {
        let generation = engineGeneration
        if discoverySupported == false, let discoveryCheckedAt, Date().timeIntervalSince(discoveryCheckedAt) < 60 {
            return ServingEngineSnapshot(servers: try await serveStatus(), supportsDiscovery: false)
        }
        do {
            let data = try await raw(["serve", "discover", "--receipts-dir", receiptDirectory], timeout: 15, cancellable: true)
            try requireEngineGeneration(generation)
            guard data.int("schema_version") == 1, let servers = Self.servers(from: data, key: "services") else {
                throw BridgeError.remote(code: "invalid_service_inventory", message: "The engine returned an unreadable service inventory.", remediation: "Update the engine and refresh serving status.")
            }
            discoverySupported = true
            discoveryCheckedAt = Date()
            scopedDoctorSupported = (data["capabilities"] as? [String: Any])?.bool("scoped_doctor") == true
            scopedWatchSupported = (data["capabilities"] as? [String: Any])?.bool("scoped_watch") == true
            preparedUpdatesSupported = (data["capabilities"] as? [String: Any])?.bool("model_update_preparation") == true
            modelStorageSupported = (data["capabilities"] as? [String: Any])?.bool("model_storage_admission") == true
            var errors: [String: String] = [:]
            for item in data["errors"] as? [[String: Any]] ?? [] {
                if let source = item.string("source"), let message = item.string("message") {
                    let identity = source.hasPrefix("/") ? URL(fileURLWithPath: source).standardizedFileURL.path : source
                    errors["engine:" + identity] = message
                }
            }
            return ServingEngineSnapshot(servers: servers, errors: errors)
        } catch let error as BridgeError where error.code == "skill_output_unreadable" && error.message.contains("discover") &&
            (error.message.contains("invalid choice") || error.message.contains("unrecognized")) {
            try requireEngineGeneration(generation)
            discoverySupported = false
            discoveryCheckedAt = Date()
            return ServingEngineSnapshot(servers: try await serveStatus(), supportsDiscovery: false)
        }
    }

    private func requireEngineGeneration(_ generation: UUID) throws {
        guard engineGeneration == generation else {
            throw BridgeError.remote(code: "engine_changed", message: "The selected engine changed during the check.", remediation: "Refresh to check the selected engine.")
        }
    }

    static func discoveredServiceArguments(action: String, port: Int, receipts: String, pid: Int,
                                           processStart: String, onlyWhenIdle: Bool = false) -> [String] {
        var args = ["serve", action, "--port", String(port), "--receipts-dir", receipts,
                    "--expected-pid", String(pid), "--expected-start", processStart]
        if onlyWhenIdle { args.append("--if-idle") }
        return args
    }

    func changeDiscoveredService(_ expected: ServerInfo, action: String, policy: EndpointMemoryPolicy? = nil, onlyWhenIdle: Bool = false) async throws {
        let generation = engineGeneration
        guard ["stop", "unload", "policy", "reclaim-cache"].contains(action), let port = expected.port, (1...65535).contains(port),
              let pid = expected.pid, pid > 0, let start = expected.processStartedAt, !start.isEmpty,
              let root = expected.receiptsDirectory, root.hasPrefix("/"),
              let receipt = expected.receipt,
              URL(fileURLWithPath: receipt).standardizedFileURL.path ==
                URL(fileURLWithPath: root).appendingPathComponent(".mlx-agent-receipts/serve/\(port).json").standardizedFileURL.path else {
            throw WorkflowEvidenceError.invalid("Service ownership is unavailable. Refresh serving status.")
        }
        let current = try await discoverServingServices()
        try requireEngineGeneration(generation)
        guard current.supportsDiscovery, current.problem(reading: root) == nil,
              let live = current.servers.first(where: { $0.receiptsDirectory == root && $0.port == port }),
              live.pid == pid, live.processStartedAt == start, live.startedAt == expected.startedAt,
              live.modelIdentity == expected.modelIdentity, live.runtime == expected.runtime, live.state == "running" else {
            throw WorkflowEvidenceError.invalid("The serving process changed. Refresh and review it again.")
        }
        if onlyWhenIdle {
            guard action == "stop", live.jit == true, live.activeRequests == 0, live.sameProcess(as: expected) else {
                throw WorkflowEvidenceError.invalid("Endpoint generation or activity changed. Refresh and review again.")
            }
        }
        if action == "unload", live.jit != true || live.activeRequests != 0 {
            throw WorkflowEvidenceError.invalid("Finish active requests before unloading this model.")
        }
        if action == "reclaim-cache", live.jit != true || live.activeRequests != 0 || live.allocatorCache?.canRelease != true {
            throw WorkflowEvidenceError.invalid("This model's cache cannot be released now. Finish active requests and refresh.")
        }
        var argv = Self.discoveredServiceArguments(action: action, port: port, receipts: root, pid: pid,
                                                   processStart: start, onlyWhenIdle: onlyWhenIdle)
        if action == "policy" {
            guard live.jit == true, let policy, policy.isValid else { throw WorkflowEvidenceError.invalid("Review a valid load-on-request memory policy.") }
            argv += policy.policyUpdateArguments
            if policy.modelMemoryBudgetGB == nil, live.memoryPolicy?.modelMemoryBudgetGB != nil { argv.append("--clear-memory-budget") }
        }
        _ = try await raw(argv, timeout: onlyWhenIdle ? 25 : 20)
        try requireEngineGeneration(generation)
        let after = try await discoverServingServices()
        try requireEngineGeneration(generation)
        guard after.problem(reading: root) == nil else { throw WorkflowEvidenceError.invalid("The service action could not be confirmed. Refresh serving status.") }
        let remaining = after.servers.first { $0.receiptsDirectory == root && $0.port == port && $0.state == "running" }
        switch action {
        case "stop":
            guard remaining == nil else { throw WorkflowEvidenceError.invalid("A server is still running on this port. Refresh before another action.") }
        case "unload":
            guard remaining?.pid == pid, remaining?.processStartedAt == start, remaining?.modelState == "unloaded" else {
                throw WorkflowEvidenceError.invalid("Model unload could not be confirmed. Refresh serving status.")
            }
        case "reclaim-cache":
            guard remaining?.pid == pid, remaining?.processStartedAt == start, remaining?.allocatorCache?.lastReleasedBytes != nil else {
                throw WorkflowEvidenceError.invalid("The cache release could not be confirmed. Refresh serving status.")
            }
        default:
            guard remaining?.pid == pid, remaining?.processStartedAt == start,
                  let observedPolicy = remaining?.memoryPolicy, let expectedPolicy = policy,
                  observedPolicy.matchesEffective(expectedPolicy) else {
                throw WorkflowEvidenceError.invalid("Memory policy readback did not match. Refresh before changing it again.")
            }
        }
    }

    static func servingPathsForRemoval(from data: [String: Any]) throws -> [String] {
        guard let servers = Self.servers(from: data), servers.allSatisfy({ !$0.modelIdentity.isEmpty }) else {
            throw BridgeError.remote(code: "invalid_serve_status", message: "Serving status could not be read safely; model deletion was refused.", remediation: "Refresh Health and retry.")
        }
        return servers.map(\.modelIdentity)
    }

    func allJobs() async throws -> [Job] {
        let data = try await raw(["convert", "status", "--receipts-dir", receiptDirectory])
        return Self.jobs(from: data, key: "jobs") ?? []
    }

    // MARK: - Discover

    func discover(role: String?, limit: Int?, fast: Bool, new: Bool,
                  sort: String? = nil, search: String? = nil) async throws -> DiscoverResult {
        var argv = ["discover"]
        if let role { argv.append(contentsOf: ["--role", role]) }
        if let limit { argv.append(contentsOf: ["--limit", String(limit)]) }
        if fast { argv.append("--fast") }
        if new { argv.append("--new") }
        if let sort { argv.append(contentsOf: ["--sort", sort]) }
        if let search { argv.append(contentsOf: ["--search", search]) }
        let data = try await raw(argv, isScout: true, cancellable: true)
        return DiscoverResult(candidates: Self.candidates(from: data))
    }

    func requireModelStorageAdmission() async throws {
        if !modelStorageSupported { _ = try await discoverServingServices() }
        guard modelStorageSupported else {
            throw BridgeError.remote(code: "engine_update_required", message: "This engine cannot coordinate model storage safely.", remediation: "Update the engine in Health, then review the download again.")
        }
    }

    func requireModelUpdatePreparation() async throws {
        if !preparedUpdatesSupported { _ = try await discoverServingServices() }
        guard preparedUpdatesSupported else {
            throw BridgeError.remote(code: "engine_update_required", message: "This engine cannot safely prepare model revision updates.", remediation: "Update the engine in Health, then review the update again.")
        }
    }

    func modelUpdateConversionPreview(_ preparation: ModelUpdatePreparationReview, subfolder: String?) async throws -> [String: Any] {
        try await requireModelUpdatePreparation()
        var argv = ["convert", "start", "--q-bits", String(preparation.recipe.qBits), "--out", preparation.outputPath,
            "--fetch-receipt", preparation.fetchReceipt, "--require-completion", "--receipts-dir", receiptDirectory]
        if preparation.recipe.kind == .gguf { argv += ["--gguf", preparation.sourcePath] }
        else {
            argv += ["--repo", preparation.repo, "--source-path", preparation.sourcePath]
            if let backend = preparation.recipe.backend { argv += ["--backend", backend] }
            if let modelType = preparation.recipe.modelType { argv += ["--model-type", modelType] }
            if let subfolder { argv += ["--subfolder", subfolder] }
        }
        if let downloads = preparation.downloadsDirectory { argv += ["--downloads-dir", downloads] }
        if let projector = preparation.projectorPath { argv += ["--projector", projector] }
        if preparation.requireProjector { argv += ["--require-projector"] }
        for receipt in preparation.dependencyFetchReceipts { argv += ["--dependency-fetch-receipt", receipt] }
        return Self.unwrapPlan(try await raw(argv, timeout: 90, cancellable: true))
    }

    // MARK: - Watch

    func watchDiff(stateDirectory: String, scope: WatchInventoryScope) async throws -> [[String: Any]] {
        let data = try await scopedWatch("diff", stateDirectory: stateDirectory, scope: scope)
        return (data["findings"] as? [[String: Any]]) ?? []
    }

    func watchSnapshot(stateDirectory: String, scope: WatchInventoryScope) async throws {
        _ = try await scopedWatch("snapshot", stateDirectory: stateDirectory, scope: scope)
    }

    private func scopedWatch(_ action: String, stateDirectory: String, scope: WatchInventoryScope) async throws -> [String: Any] {
        if !scopedWatchSupported {
            _ = try await discoverServingServices()
            guard scopedWatchSupported else {
                throw BridgeError.remote(code: "engine_update_required", message: "This engine cannot contain Watch checks to selected model locations.", remediation: "Update the engine in Health to enable Watch.")
            }
        }
        var argv = ["watch", action, "--state-dir", stateDirectory]
        for root in clientConfigurationRoots {
            argv.append(contentsOf: ["--wired-root", root])
        }
        if let cache = scope.hfCache { argv.append(contentsOf: ["--hf-cache", cache]) }
        else { argv.append("--no-hf-cache") }
        for repo in Set(scope.ownedRepos).sorted() { argv.append(contentsOf: ["--owned-repo", repo]) }
        return try await raw(argv, isScout: true, timeout: 30, cancellable: true)
    }

    private var clientConfigurationRoots: [String] {
        ClientAdapters.all.compactMap {
            $0.configPath(home: WorkbenchStatePaths.userHome(), directory: ClientConfigLocations.live.directory(for: $0.clientID))
        } + [receiptDirectory]
    }

    // MARK: - Doctor

    func doctor(wiredRoots: [String], hfCache: String?, excludeHFCache: Bool = false) async throws -> DoctorResult {
        if excludeHFCache && !scopedDoctorSupported {
            _ = try await discoverServingServices()
            guard scopedDoctorSupported else {
                throw BridgeError.remote(code: "engine_update_required", message: "This engine cannot exclude unselected model caches.", remediation: "Update the engine in Health, or select the Hugging Face cache folder in Settings.")
            }
        }
        var argv = ["doctor", "models", "--project", receiptDirectory]
        let roots = wiredRoots.isEmpty ? clientConfigurationRoots : wiredRoots
        for root in roots {
            argv.append(contentsOf: ["--wired-root", root])
        }
        if let hfCache { argv.append(contentsOf: ["--hf-cache", hfCache]) }
        if excludeHFCache { argv.append("--no-hf-cache") }
        let data = try await raw(argv, timeout: 30, cancellable: true)
        return Self.doctor(from: data)
    }

    func doctorPrunePreview(hfCache: String?) async throws -> DoctorResult {
        guard let hfCache else { throw WorkflowEvidenceError.invalid("Select the Hugging Face cache folder in Settings before checking cache cleanup.") }
        let argv = ["doctor", "models", "--project", receiptDirectory, "--wired-root", receiptDirectory, "--prune", "--hf-cache", hfCache]
        let data = try await raw(argv)
        return Self.doctor(from: data)
    }

    func doctorPruneConfirm(previewHash: String, hfCache: String?) async throws -> DoctorResult {
        guard let hfCache else { throw WorkflowEvidenceError.invalid("Select the Hugging Face cache folder in Settings before checking cache cleanup.") }
        var argv = [
            "doctor", "models", "--prune",
            "--project", receiptDirectory, "--wired-root", receiptDirectory,
            "--confirm", "--preview-hash", previewHash,
        ]
        argv.append(contentsOf: ["--hf-cache", hfCache])
        let data = try await raw(argv)
        return Self.doctor(from: data)
    }

    // MARK: - Adopt

    func adoptStart(role: String?, state: String, fast: Bool, offline: Bool) async throws -> AdoptResult {
        let parent = URL(fileURLWithPath: state).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var argv = ["adopt", "start"]
        if let role { argv.append(contentsOf: ["--role", role]) }
        argv.append(contentsOf: ["--state", state])
        if fast { argv.append("--fast") }
        if offline { argv.append("--offline") }
        let data = try await raw(argv, isScout: true, cancellable: true)
        return Self.adopt(from: data, statePath: state)
    }

    func adoptStatus(state: String) async throws -> AdoptResult {
        let data = try await raw(["adopt", "status", "--state", state])
        return Self.adopt(from: data, statePath: state)
    }

    static func adopt(from data: [String: Any], statePath: String? = nil) -> AdoptResult {
        let nestedState = data["state"] as? [String: Any]
        let s = nestedState ?? data
        let request = (s["request"] as? [String: Any]) ?? [:]
        let role = (request["roles"] as? [String])?.first ?? s.string("role")
        let recommendations = (s["recommendations"] as? [[String: Any]]) ?? []
        let model = recommendations.first?.string("repo")
            ?? (nestedState == nil ? s.string("model") : nil)
        return AdoptResult(
            state: statePath ?? (nestedState == nil ? s.string("state") : nil),
            role: role,
            model: model,
            status: s.string("status"),
            message: s.string("message") ?? data.string("message"),
            manager: s.string("manager"),
            workflowID: s.string("workflow_id"),
            phase: s.string("phase"),
            evidenceStrength: recommendations.first?.string("evidence_strength")
        )
    }

    // MARK: - Wire

    func wirePreview(model: String, path: String, target: String) async throws -> WireResult {
        let data = try await raw(["wire", "apply", model, "--path", path, "--target", target])
        let preview = (data["preview"] as? [String: Any]) ?? data
        return WireResult(preview_hash: preview.string("preview_hash"),
                          config: preview["config"] as? [String: Any]
                              ?? (preview["diff"] as? [String: Any]),
                          applied: data.bool("applied"))
    }

    func wireApply(model: String, path: String, previewHash: String,
                   target: String) async throws -> WireResult {
        let data = try await raw([
            "wire", "apply", model, "--path", path, "--target", target,
            "--confirm", "--preview-hash", previewHash,
        ])
        let preview = (data["preview"] as? [String: Any]) ?? data
        let applied = data.bool("applied") ?? (data["receipt"] != nil)
        return WireResult(preview_hash: preview.string("preview_hash"),
                          config: preview["config"] as? [String: Any]
                              ?? (preview["diff"] as? [String: Any]),
                          applied: applied)
    }

    // MARK: - Fleet router (spec 09 P4)

    /// Render the per-role router config without mutating anything.
    /// Requires an mlx-agent with `--port-map` support (fleet ≥ the
    /// port-map change); older agents fail the call with a classified
    /// argparse error the UI surfaces as "update mlx-agent".
    func fleetRender(path: String, assignments: [(role: String, repo: String, port: Int)]) async throws -> [String: Any] {
        try await raw(fleetArgv("render", path: path, assignments: assignments))
    }

    /// Preview the router-config write (no --confirm): data carries
    /// `preview.preview_hash` and `preview.diff` for review.
    func fleetApplyPreview(path: String, assignments: [(role: String, repo: String, port: Int)]) async throws -> [String: Any] {
        try await raw(fleetArgv("apply", path: path, assignments: assignments))
    }

    /// Apply a previously reviewed preview; the hash must match exactly.
    func fleetApplyConfirm(path: String, assignments: [(role: String, repo: String, port: Int)],
                           previewHash: String) async throws -> [String: Any] {
        try await raw(fleetArgv("apply", path: path, assignments: assignments,
                                extra: ["--confirm", "--preview-hash", previewHash]))
    }

    private func fleetArgv(_ action: String, path: String,
                           assignments: [(role: String, repo: String, port: Int)],
                           extra: [String] = []) -> [String] {
        var argv = ["fleet", action, "--path", path]
        for assignment in assignments {
            argv.append(contentsOf: ["--assign", "\(assignment.role)=\(assignment.repo)"])
        }
        for assignment in assignments {
            argv.append(contentsOf: ["--port-map", "\(assignment.role)=\(assignment.port)"])
        }
        // Models are served locally by our own endpoints; the agent's
        // inventory check runs against HF-cache/runtime inventories and may
        // not see them — record a reviewed warning instead of failing.
        argv.append("--allow-missing")
        argv.append(contentsOf: extra)
        return argv
    }

    // MARK: - Serve

    /// Preserve the selected local directory, including its cache and revision.
    /// Replacing a snapshot with a repo id can resolve a different revision or
    /// cache and cause the runtime to fetch a second copy.
    static func serveModelArguments(for model: String) -> [String] {
        if model.hasPrefix("/") || model.hasPrefix("~") { return ["--path", model] }
        return ["--repo", model]
    }

    /// Client deadline for `serve start`, past the engine's 900 s readiness wait for Strata and Splash.
    static func serveStartTimeout(runtime: String) -> TimeInterval? {
        ["auto", "strata", "splash"].contains(runtime) ? 960 : nil
    }

    static func serveArguments(model: String, runtime: String, port: Int?, receipts: String,
                               jit: Bool = false, memoryPolicy: EndpointMemoryPolicy? = nil,
                               previewHash: String? = nil, m5Prefill: Bool = false, promptLookup: Bool = false, visionCache: Bool = false,
                               maximumTokens: Int? = nil, apiKeySHA256: String? = nil, requestDefaults: LocalInferenceOptions? = nil, profileName: String? = nil,
                               sharedPrefixCacheMiB: Int? = nil, apiKeyFile: String? = nil) -> [String] {
        var args = ["serve", "start"] + serveModelArguments(for: model)
            + ["--runtime", runtime, "--receipts-dir", receipts]
        if let port { args += ["--port", String(port)] }
        if let profileName { args += ["--profile", profileName] }
        if jit {
            args.append("--jit")
            if let policy = ServeLaunch.retainedMemoryPolicy(memoryPolicy, jit: true, splashPresetName: profileName) {
                args += policy.arguments
            }
        }
        if m5Prefill { args += ["--m5-prefill"] }
        if promptLookup { args += ["--prompt-lookup"] }
        if visionCache { args += ["--vision-cache"] }
        if let mib = sharedPrefixCacheMiB ?? requestDefaults?.sharedPrefixCacheMiB {
            args += ["--shared-prefix-cache-mib", String(mib)]
            switch requestDefaults?.sharedPrefixScheduling {
            case "serial": args.append("--serial-prefix-scheduling")
            case "adaptive": args.append("--adaptive-prefix-scheduling")
            case "auto": args.append("--auto-prefix-scheduling")
            case "capacity": args.append("--capacity-prefix-scheduling")
            default: break
            }
        }
        if let ssdGB = requestDefaults?.ssdMoEExpertMemoryGB {
            args += ["--ssd-moe-expert-memory-gb", String(ssdGB)]
        }
        if let visionPrefixGiB = requestDefaults?.visionPrefixCacheGiB {
            args += ["--prefix-cache-gib", String(visionPrefixGiB)]
        }
        if let maximumTokens { args += ["--max-tokens", String(maximumTokens)] }
        if let defaults = requestDefaults {
            if !defaults.systemPrompt.isEmpty { args += ["--system-prompt", defaults.systemPrompt] }
            if let value = defaults.temperature { args += ["--default-temperature", String(value)] }
            if let value = defaults.topP { args += ["--default-top-p", String(value)] }
            if let value = defaults.topK { args += ["--default-top-k", String(value)] }
            if let value = defaults.minP { args += ["--default-min-p", String(value)] }
            if let value = defaults.repetitionPenalty { args += ["--default-repetition-penalty", String(value)] }
            if let value = defaults.presencePenalty { args += ["--default-presence-penalty", String(value)] }
            if let value = defaults.frequencyPenalty { args += ["--default-frequency-penalty", String(value)] }
            if let value = defaults.seed { args += ["--default-seed", String(value)] }
            if runtime == "splash" {
                if let memoryGB = defaults.splashMaxMemoryGB { args += ["--splash-max-memory-gb", String(memoryGB)] }
                if let contextTokens = defaults.splashMaxContextTokens { args += ["--splash-max-context", String(contextTokens)] }
                if let tuning = defaults.splashTuning { args += tuning.arguments }
                if let path = defaults.splashDraftModel { args += ["--splash-draft-model", path] }
                if let path = defaults.splashChatTemplate { args += ["--splash-chat-template", path] }
            } else {
                if let path = defaults.splashDraftModel { args += ["--splash-draft-model", path] }
                if let path = defaults.splashChatTemplate { args += ["--splash-chat-template", path] }
            }
        }
        if let apiKeyFile { args += ["--api-key-file", apiKeyFile] }
        else if let apiKeySHA256 { args += ["--api-key-sha256", apiKeySHA256] }
        if let previewHash { args += ["--confirm", "--preview-hash", previewHash] }
        return args
    }

    func loginItemPlan(slot: EndpointSlot, fleetURL: URL, storedSlot: EndpointSlot? = nil,
                       defaultsRevision: LoginDefaultsRevision? = nil) async throws -> LoginItemPlan {
        guard slot.enabled, !slot.modelPath.isEmpty else { throw WorkflowEvidenceError.invalid("Enable an endpoint before installing its login item.") }
        let generation = engineGeneration
        let capturedAgent = agentPath
        if let receipt = slot.trainingReceipt {
            if slot.usesJIT || slot.apiKeySHA256 != nil {
                throw WorkflowEvidenceError.invalid("Login items for trained adapters do not yet support Load on request or API key protection.")
            }
            let plan = try await trainedAdapterPreview(receipt: receipt, port: slot.port, runtime: "mlx_lm")
            try requireEngineGeneration(generation)
            guard let binding = TrainedAdapterBinding.decode(plan["training_binding"]),
                  binding.receiptPath == receipt, binding.basePath == slot.modelPath, binding.isValid,
                  let hash = plan["preview_hash"] as? String, TrainedAdapterBinding.isHash(hash) else {
                throw WorkflowEvidenceError.invalid("The training receipt no longer matches this endpoint. Review it again.")
            }
            return LoginItemPlan(slot: storedSlot ?? slot, resolvedSlot: slot, fleetURL: fleetURL, agentPath: capturedAgent,
                arguments: Self.trainedAdapterArguments(receipt: receipt, port: slot.port, receipts: receiptDirectory, previewHash: hash),
                defaultsRevision: defaultsRevision)
        }
        let launch = try ServeLaunch.saved(slot)
        let runtime = launch.runtime
        let policy = launch.includesMemoryPolicy ? slot.memoryPolicy : nil
        let options = slot.servingProfile?.options
        var resolvedKeyFile: String? = nil
        if slot.inferenceOptions.sharedPrefixCacheRequested {
            guard let digest = slot.apiKeySHA256,
                  let keyFile = try? endpointKeyFile(digest) else {
                throw WorkflowEvidenceError.invalid("Shared prefix cache login items require a saved API key in Keychain.")
            }
            resolvedKeyFile = keyFile
        }
        let effectiveDigest = resolvedKeyFile == nil ? slot.apiKeySHA256 : nil
        let preview: [String: Any]
        if let profile = slot.servingProfile {
            guard profile.modelPath == slot.modelPath else { throw WorkflowEvidenceError.invalid("Serving profile model changed.") }
            preview = try await profile.preview(api: self, port: slot.port, jit: slot.usesJIT, policy: policy, apiKeySHA256: effectiveDigest, inference: slot.inferenceOptions)
        } else {
            preview = try await servePreview(repo: slot.modelPath, runtime: runtime, port: slot.port,
                jit: slot.usesJIT, memoryPolicy: policy, thinkingOff: slot.inferenceOptions.thinkingOff, maximumTokens: slot.inferenceOptions.maximumTokens,
                m5Prefill: slot.inferenceOptions.m5Prefill, promptLookup: slot.inferenceOptions.promptLookup, visionCache: slot.inferenceOptions.visionCache, apiKeySHA256: effectiveDigest, requestDefaults: slot.inferenceOptions, profileName: slot.splashPresetName, sharedPrefixCacheMiB: slot.inferenceOptions.sharedPrefixCacheMiB, apiKeyFile: resolvedKeyFile)
        }
        try requireEngineGeneration(generation)
        guard let hash = preview["preview_hash"] as? String, !hash.isEmpty else {
            throw ServeProbeError.servePreviewMissingHash
        }
        var args = Self.serveArguments(model: slot.modelPath, runtime: runtime, port: slot.port,
            receipts: receiptDirectory, jit: slot.usesJIT, memoryPolicy: policy, previewHash: hash,
            m5Prefill: slot.inferenceOptions.m5Prefill, promptLookup: slot.inferenceOptions.promptLookup, visionCache: slot.inferenceOptions.visionCache, maximumTokens: slot.inferenceOptions.maximumTokens, apiKeySHA256: effectiveDigest, requestDefaults: slot.inferenceOptions, profileName: slot.splashPresetName, sharedPrefixCacheMiB: slot.inferenceOptions.sharedPrefixCacheMiB, apiKeyFile: resolvedKeyFile)
        if let options { args += options.arguments }
        if slot.inferenceOptions.thinkingOff { args += ["--thinking", "off"] }
        return LoginItemPlan(slot: storedSlot ?? slot, resolvedSlot: slot, fleetURL: fleetURL, agentPath: capturedAgent,
                             arguments: args, defaultsRevision: defaultsRevision)
    }

    func servePreview(repo: String, runtime: String, port: Int?, jit: Bool = false, memoryPolicy: EndpointMemoryPolicy? = nil,
                      strataOptions: StrataComparisonOptions? = nil, timeout: TimeInterval? = nil,
                      thinkingOff: Bool = false, maximumTokens: Int? = nil, m5Prefill: Bool = false, promptLookup: Bool = false, visionCache: Bool = false,
                      apiKeySHA256: String? = nil, requestDefaults: LocalInferenceOptions? = nil, profileName: String? = nil,
                      sharedPrefixCacheMiB: Int? = nil, apiKeyFile: String? = nil) async throws -> [String: Any] {
        let effectivePrefixCacheMiB = sharedPrefixCacheMiB ?? requestDefaults?.sharedPrefixCacheMiB
        let resolvedRuntime = (effectivePrefixCacheMiB != nil && runtime == "auto") ? "mlx_lm" : runtime
        try Self.checkSplashLaunch(runtime: resolvedRuntime, options: requestDefaults)
        var resolvedKeyFile = apiKeyFile
        if let mib = effectivePrefixCacheMiB {
            if resolvedKeyFile == nil, let digest = apiKeySHA256 {
                resolvedKeyFile = try? endpointKeyFile(digest)
            }
            let checkOptions = LocalInferenceOptions(
                m5Prefill: m5Prefill, promptLookup: promptLookup, visionCache: visionCache,
                thinkingOff: thinkingOff, maximumTokens: maximumTokens,
                systemPrompt: requestDefaults?.systemPrompt ?? "",
                temperature: requestDefaults?.temperature, topP: requestDefaults?.topP,
                sharedPrefixCacheMiB: mib
            )
            guard resolvedKeyFile != nil,
                  ServeLaunch.sharedPrefixCacheIsLegal(
                    runtime: resolvedRuntime, jit: jit, hasAPIKey: true,
                    hasSplashPreset: profileName != nil, hasServingProfile: strataOptions != nil,
                    hasTrainingReceipt: false, options: checkOptions
                  ) else {
                throw BridgeError.remote(code: "invalid_arguments", message: "Shared prefix cache requires a keyed MLX-LM JIT endpoint with a private API key file and a 16–2048 MiB budget.", remediation: "Use an API key and remove incompatible runtime options.")
            }
        }
        let effectiveDigest = resolvedKeyFile == nil ? apiKeySHA256 : nil
        var argv = Self.serveArguments(model: repo, runtime: resolvedRuntime, port: port, receipts: receiptDirectory,
                                      jit: jit, memoryPolicy: memoryPolicy, m5Prefill: m5Prefill, promptLookup: promptLookup, visionCache: visionCache, maximumTokens: maximumTokens, apiKeySHA256: effectiveDigest, requestDefaults: requestDefaults, profileName: profileName, sharedPrefixCacheMiB: effectivePrefixCacheMiB, apiKeyFile: resolvedKeyFile)
        if thinkingOff { argv += ["--thinking", "off"] }
        if let strataOptions {
            if let error = strataOptions.validationError { throw BridgeError.remote(code: "invalid_arguments", message: error, remediation: "Correct the Strata settings.") }
            argv += strataOptions.arguments
        }
        let plan = Self.unwrapPlan(try await readCurrent(argv, timeout: timeout))
        if let maximumTokens {
            guard LocalInferenceBounds.maximumTokens.contains(maximumTokens), let resolvedRuntime = plan.string("runtime"), ["mlx_lm", "strata"].contains(resolvedRuntime),
                  plan.int("max_tokens") == maximumTokens else {
                throw WorkflowEvidenceError.invalid("Default output length is supported by MLX-LM and Strata. Set output length in the client for other runtimes.")
            }
        }
        if let mib = effectivePrefixCacheMiB {
            let configuredPrefix = plan["shared_prefix_cache"] as? [String: Any]
            guard configuredPrefix?.int("mib") == mib else {
                throw WorkflowEvidenceError.invalid("The engine did not confirm the requested shared prefix cache budget.")
            }
        }
        if let defaults = requestDefaults, defaults.hasRequestDefaults {
            let configured = plan["request_defaults"] as? [String: Any] ?? [:]
            guard defaults.validationError == nil, jit, plan.string("runtime") != "tasks",
                  configured["system_prompt"] as? String == (defaults.systemPrompt.isEmpty ? nil : defaults.systemPrompt),
                  (configured["temperature"] as? NSNumber)?.doubleValue == defaults.temperature,
                  (configured["top_p"] as? NSNumber)?.doubleValue == defaults.topP,
                  (configured["top_k"] as? NSNumber)?.doubleValue == defaults.topK.map(Double.init),
                  (configured["min_p"] as? NSNumber)?.doubleValue == defaults.minP,
                  (configured["repetition_penalty"] as? NSNumber)?.doubleValue == defaults.repetitionPenalty,
                  (configured["presence_penalty"] as? NSNumber)?.doubleValue == defaults.presencePenalty,
                  (configured["frequency_penalty"] as? NSNumber)?.doubleValue == defaults.frequencyPenalty,
                  (configured["seed"] as? NSNumber)?.doubleValue == defaults.seed.map(Double.init) else {
                throw WorkflowEvidenceError.invalid("The engine did not confirm these request defaults. Review the endpoint settings.")
            }
        }
        if let defaults = requestDefaults, defaults.splashLaunchRequested {
            func confirms(_ key: String, _ requested: String?) -> Bool {
                guard let requested else { return true }
                guard let reported = plan[key] as? String else { return false }
                return URL(fileURLWithPath: reported).standardizedFileURL.path == URL(fileURLWithPath: requested).standardizedFileURL.path
            }
            guard plan.string("runtime") == "splash", confirms("splash_draft_model", defaults.splashDraftModel),
                  confirms("splash_chat_template", defaults.splashChatTemplate) else {
                throw WorkflowEvidenceError.invalid("The engine did not confirm the Splash draft model and chat template. Review the Splash files.")
            }
        }
        return plan
    }

    /// Splash launch files reach the engine only with a runtime that can use them.
    static func checkSplashLaunch(runtime: String, options: LocalInferenceOptions?) throws {
        guard ServeLaunch.splashLaunchIsLegal(runtime: runtime, options: options) else {
            throw BridgeError.remote(code: "invalid_arguments", message: ServeLaunch.splashLaunchMessage, remediation: "Review the Splash settings.")
        }
    }

    func serveStart(repo: String, runtime: String, port: Int?,
                    previewHash: String, jit: Bool = false, memoryPolicy: EndpointMemoryPolicy? = nil,
                    timeout: TimeInterval? = nil, strataOptions: StrataComparisonOptions? = nil,
                    thinkingOff: Bool = false, maximumTokens: Int? = nil, m5Prefill: Bool = false, promptLookup: Bool = false, visionCache: Bool = false,
                    apiKeySHA256: String? = nil, requestDefaults: LocalInferenceOptions? = nil, profileName: String? = nil,
                    sharedPrefixCacheMiB: Int? = nil, apiKeyFile: String? = nil) async throws -> [String: Any] {
        let effectivePrefixCacheMiB = sharedPrefixCacheMiB ?? requestDefaults?.sharedPrefixCacheMiB
        let resolvedRuntime = (effectivePrefixCacheMiB != nil && runtime == "auto") ? "mlx_lm" : runtime
        try Self.checkSplashLaunch(runtime: resolvedRuntime, options: requestDefaults)
        var resolvedKeyFile = apiKeyFile
        if effectivePrefixCacheMiB != nil, resolvedKeyFile == nil {
            guard let apiKeySHA256 else {
                throw WorkflowEvidenceError.invalid("The shared prefix cache requires a saved API key.")
            }
            resolvedKeyFile = try endpointKeyFile(apiKeySHA256)
        }
        let effectiveDigest = resolvedKeyFile == nil ? apiKeySHA256 : nil
        var argv = Self.serveArguments(model: repo, runtime: resolvedRuntime, port: port, receipts: receiptDirectory,
                                      jit: jit, memoryPolicy: memoryPolicy, previewHash: previewHash, m5Prefill: m5Prefill, promptLookup: promptLookup, visionCache: visionCache, maximumTokens: maximumTokens, apiKeySHA256: effectiveDigest, requestDefaults: requestDefaults, profileName: profileName, sharedPrefixCacheMiB: effectivePrefixCacheMiB, apiKeyFile: resolvedKeyFile)
        if thinkingOff { argv += ["--thinking", "off"] }
        if let strataOptions {
            if let error = strataOptions.validationError { throw BridgeError.remote(code: "invalid_arguments", message: error, remediation: "Correct the Strata settings.") }
            argv += strataOptions.arguments
        }
        return try await raw(argv, timeout: timeout)
    }

    func splashPresets() async throws -> [SplashPreset] {
        let data = try await raw(["serve", "profile", "list", "--receipts-dir", receiptDirectory])
        guard let profiles = data["profiles"] as? [String: [String: Any]] else {
            throw WorkflowEvidenceError.invalid("Serving presets are unavailable.")
        }
        return profiles.compactMap { SplashPreset(name: $0.key, settings: $0.value) }.sorted { $0.name < $1.name }
    }

    func splashPreset(named name: String) async throws -> SplashPreset {
        let data = try await raw(["serve", "profile", "show", name, "--receipts-dir", receiptDirectory])
        guard let settings = data["settings"] as? [String: Any], let profile = SplashPreset(name: name, settings: settings) else {
            throw WorkflowEvidenceError.invalid("This preset does not contain Splash settings.")
        }
        return profile
    }

    func saveSplashPreset(_ preset: SplashPreset, replace: Bool = false) async throws {
        var argv = ["serve", "profile", "save", preset.name, "--receipts-dir", receiptDirectory,
                    "--min-headroom-gb", String(preset.headroomGB), "--idle-timeout", String(preset.idleSeconds)]
        if let memory = preset.memoryGB { argv += ["--splash-max-memory-gb", String(memory)] }
        if let context = preset.contextTokens { argv += ["--splash-max-context", String(context)] }
        argv += preset.tuning.arguments
        if preset.keepLoaded { argv.append("--keep-loaded") }
        if let release = preset.releaseAfterRequest { argv.append(release ? "--release-after-request" : "--no-release-after-request") }
        if let wait = preset.executionWaitSeconds { argv += ["--execution-wait", String(wait)] }
        argv.append(preset.unloadUnderPressure ? "--unload-under-pressure" : "--no-unload-under-pressure")
        if replace { argv.append("--replace") }
        _ = try await raw(argv)
    }

    func serveStop(port: Int) async throws -> [String: Any] {
        return try await raw([
            "serve", "stop", "--port", String(port),
            "--receipts-dir", receiptDirectory,
        ])
    }

    func stopStaleServeReceipt(_ expected: ServerInfo) async throws {
        let root = URL(fileURLWithPath: receiptDirectory).standardizedFileURL
        guard expected.state?.lowercased() == "stopped", expected.jit == true,
              let port = expected.port, (1...65535).contains(port), let pid = expected.pid, pid > 0,
              let expectedRoot = expected.receiptsDirectory, URL(fileURLWithPath: expectedRoot).standardizedFileURL.path == root.path,
              let receipt = expected.receipt, URL(fileURLWithPath: receipt).standardizedFileURL.path ==
                root.appendingPathComponent(".mlx-agent-receipts/serve/\(port).json").standardizedFileURL.path else {
            throw WorkflowEvidenceError.invalid("The stopped endpoint receipt could not be identified.")
        }
        _ = try await raw([
            "serve", "stop", "--port", String(port), "--receipts-dir", receiptDirectory, "--expected-pid", String(pid),
        ])
    }

    /// Recover a recorded comparison's server through the existing receipt-owned stop boundary.
    func recoverComparisonServer(_ expected: ComparisonServerReceipt,
        mayBeAlive: @Sendable (Int) -> Bool = WorkbenchAPI.processOrGroupMayBeAlive) async throws {
        guard expected.isValid else { throw WorkflowEvidenceError.invalid("Recorded comparison server ownership is invalid.") }
        let generation = engineGeneration
        // A recovery check must not queue behind periodic fleet polling.
        let data = try await raw(["serve", "status", "--receipts-dir", receiptDirectory],
                                 timeout: 5, useWorker: false)
        try requireEngineGeneration(generation)
        guard let rows = data["servers"] as? [[String: Any]], let servers = Self.servers(from: data), rows.count == servers.count,
              servers.allSatisfy({ ($0.pid ?? 0) > 0 && (1...65535).contains($0.port ?? 0) && $0.state != nil }) else {
            throw WorkflowEvidenceError.invalid("Server status is unavailable; comparison cleanup remains pending.")
        }
        let matching = servers.filter { $0.port == expected.port }
        guard matching.count <= 1 else { throw WorkflowEvidenceError.invalid("Server ownership is ambiguous; no process was stopped.") }
        if let server = matching.first, expected.matches(server), server.state == "running",
           let start = server.processStartedAt, !start.isEmpty,
           server.receipt.map({ URL(fileURLWithPath: $0).standardizedFileURL == URL(fileURLWithPath: receiptDirectory)
                .appendingPathComponent(".mlx-agent-receipts/serve/\(expected.port).json").standardizedFileURL }) == true,
           ServingProfile.matchesReceipt(server, previewHash: expected.previewHash, startedAt: expected.startedAt) {
            let stop = Self.discoveredServiceArguments(action: "stop", port: expected.port, receipts: receiptDirectory,
                                                       pid: expected.pid, processStart: start)
            // The engine gives Splash 20 seconds and other runtimes 10 seconds to stop.
            do { _ = try await raw(stop, timeout: server.runtime == "splash" ? 24 : 14); return }
            catch {
                // The stop may have removed its receipt before its reply was lost.
                if !mayBeAlive(expected.pid) { return }
                throw error
            }
        }
        guard !mayBeAlive(expected.pid) else {
            throw WorkflowEvidenceError.invalid("The original comparison server's ownership cannot be confirmed. No process was stopped.")
        }
    }

    nonisolated static func processOrGroupMayBeAlive(_ pid: Int) -> Bool {
        guard pid > 0, pid <= Int(Int32.max) else { return true }
        if kill(pid_t(pid), 0) == 0 || errno != ESRCH { return true }
        return killpg(pid_t(pid), 0) == 0 || errno != ESRCH
    }

    func serveUnload(port: Int, expectedPID: Int) async throws -> [String: Any] {
        try await raw(["serve", "unload", "--port", String(port), "--expected-pid", String(expectedPID),
                       "--receipts-dir", receiptDirectory])
    }

    func serveMemoryPolicy(port: Int, expectedPID: Int, policy: EndpointMemoryPolicy) async throws -> [String: Any] {
        var argv = ["serve", "policy", "--port", String(port), "--expected-pid", String(expectedPID),
                    "--receipts-dir", receiptDirectory] + policy.policyUpdateArguments
        if policy.modelMemoryBudgetGB == nil { argv.append("--clear-memory-budget") }
        return try await raw(argv)
    }

    // MARK: - LoRA / Fuse

    func trainingInspection(repo: String?, data: String?, batchSize: Int) async throws -> TrainingInspection {
        var argv = ["lora", "inspect", "--batch-size", String(batchSize)]
        if let repo, !repo.isEmpty { argv += ["--repo", repo] }
        if let data, !data.isEmpty { argv += ["--data", data] }
        return try await runOffActor(TrainingInspection.self, argv, timeout: 120)
    }

    func trainedAdapterPreview(receipt: String, port: Int?, runtime: String = "auto",
                               jit: Bool = false, memoryPolicy: EndpointMemoryPolicy? = nil, apiKeySHA256: String? = nil) async throws -> [String: Any] {
        var argv = ["serve", "start", "--training-receipt", receipt, "--runtime", runtime, "--receipts-dir", receiptDirectory]
        if let port { argv += ["--port", String(port)] }
        if jit {
            argv.append("--jit")
            if let memoryPolicy { argv += memoryPolicy.arguments }
        }
        if let apiKeySHA256 { argv += ["--api-key-sha256", apiKeySHA256] }
        return Self.unwrapPlan(try await readCurrent(argv))
    }

    func trainedAdapterStart(receipt: String, port: Int, hash: String, runtime: String = "auto",
                             jit: Bool = false, memoryPolicy: EndpointMemoryPolicy? = nil, apiKeySHA256: String? = nil) async throws -> [String: Any] {
        var argv = ["serve", "start", "--training-receipt", receipt, "--runtime", runtime, "--receipts-dir", receiptDirectory,
            "--port", String(port)]
        if jit {
            argv.append("--jit")
            if let memoryPolicy { argv += memoryPolicy.arguments }
        }
        if let apiKeySHA256 { argv += ["--api-key-sha256", apiKeySHA256] }
        argv += ["--confirm", "--preview-hash", hash]
        return try await raw(argv)
    }

    static func trainedAdapterArguments(receipt: String, port: Int, receipts: String, previewHash: String) -> [String] {
        ["serve", "start", "--training-receipt", receipt, "--runtime", "mlx_lm", "--receipts-dir", receipts,
         "--port", String(port), "--confirm", "--preview-hash", previewHash]
    }

    func loraPreview(repo: String, data: String, iters: Int?, out: String?, batchSize: Int? = nil) async throws -> [String: Any] {
        var argv = ["lora", "start", "--repo", repo, "--data", data, "--receipts-dir", receiptDirectory]
        if let iters { argv.append(contentsOf: ["--iters", String(iters)]) }
        if let batchSize { argv.append(contentsOf: ["--batch-size", String(batchSize)]) }
        if let out { argv.append(contentsOf: ["--out", out]) }
        return Self.unwrapPlan(try await raw(argv))
    }

    func loraStart(repo: String, data: String, previewHash: String,
                   iters: Int?, out: String?, batchSize: Int? = nil) async throws -> [String: Any] {
        var argv = [
            "lora", "start", "--repo", repo, "--data", data, "--receipts-dir", receiptDirectory,
            "--confirm", "--preview-hash", previewHash,
        ]
        if let iters { argv.append(contentsOf: ["--iters", String(iters)]) }
        if let batchSize { argv.append(contentsOf: ["--batch-size", String(batchSize)]) }
        if let out { argv.append(contentsOf: ["--out", out]) }
        return try await raw(argv)
    }

    func trainingStatus() async throws -> TrainingSnapshot {
        try await runOffActor(TrainingSnapshot.self, ["lora", "status", "--receipts-dir", receiptDirectory], timeout: 30)
    }

    func trainingStop(pid: Int) async throws -> [String: Any] {
        try await raw(["lora", "stop", "--pid", String(pid), "--receipts-dir", receiptDirectory])
    }

    func fusePreview(repo: String, adapter: String, out: String?) async throws -> [String: Any] {
        var argv = ["fuse", "start", "--repo", repo, "--adapter", adapter]
        if let out { argv.append(contentsOf: ["--out", out]) }
        return Self.unwrapPlan(try await raw(argv))
    }

    func fuseStart(repo: String, adapter: String, previewHash: String,
                   out: String?) async throws -> [String: Any] {
        var argv = [
            "fuse", "start", "--repo", repo, "--adapter", adapter,
            "--confirm", "--preview-hash", previewHash,
        ]
        if let out { argv.append(contentsOf: ["--out", out]) }
        return try await raw(argv)
    }

    // MARK: - Generic

    func runCLI(_ argv: [String]) async throws -> [String: Any] {
        guard !argv.isEmpty else { throw BridgeError.skillFailed }
        return try await raw(argv)
    }

    // MARK: - Decoders

    static func jobs(from data: [String: Any], key: String = "jobs") -> [Job]? {
        guard let rawJobs = data[key] as? [[String: Any]] else { return nil }
        return rawJobs.map { raw in
            Job(receipt: raw.string("receipt"), repo: raw.string("repo"), source: raw.string("source"),
                qBits: raw.int("q_bits"), out: raw.string("out"), pid: raw.int("pid"), logPath: raw.string("log_path"),
                startedAt: raw.string("started_at"), completedAt: raw.string("completed_at"), state: raw.string("state") ?? "unknown",
                previewHash: raw.string("preview_hash"), sourceDetails: (raw["source_details"] as? [String: Any]).flatMap { try? Self.decode(ModelConversionSourceDetails.self, from: $0) },
                backend: raw.string("backend"), modelType: raw.string("model_type"), completionObserved: raw.bool("completion_observed"), exitCode: raw.int("exit_code"), processesQuiescent: raw.bool("processes_quiescent"))
        }
    }

    static func servers(from data: [String: Any], key: String = "servers", defaultReceiptsDirectory: String? = nil) -> [ServerInfo]? {
        guard let raw = data[key] as? [[String: Any]] else { return nil }
        for row in raw {
            if let value = row["api_key_sha256"], !(value is NSNull) {
                guard let hash = value as? String,
                      hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
            }
        }
        return raw.map { r in
            let adapterFields = r.filter { ["adapter_path", "adapter_identity", "adapter_status", "training_binding", "prefill_kernel", "decode_profile", "vision_profile", "shared_prefix_cache", "memory_allocation"].contains($0.key) }
            let adapter = (try? JSONSerialization.data(withJSONObject: adapterFields))
                .flatMap { try? JSONDecoder().decode(ServerInfo.self, from: $0) }
            var server = ServerInfo(
                repo: r.string("repo"),
                path: r.string("path"),
                runtime: r.string("runtime"),
                port: r.int("port"),
                pid: r.int("pid"),
                state: Self.serveProcessState(r),
                logPath: r.string("log_path"),
                startedAt: r.string("started_at"),
                receipt: r.string("receipt"),
                jit: r["jit"] as? Bool,
                modelState: r.string("model_state"),
                workerPid: r.int("worker_pid"),
                activeRequests: r.int("active_requests"),
                memoryPolicy: Self.memoryPolicy(from: r["memory_policy"]),
                loadBlockedReason: r.string("load_blocked_reason"),
                adapterPath: adapter?.adapterPath,
                adapterIdentity: adapter?.adapterIdentity,
                adapterStatus: adapter == nil ? "unknown" : adapter?.adapterStatus,
                trainingBinding: adapter?.trainingBinding,
                prefillKernel: adapter?.prefillKernel,
                decodeProfile: adapter?.decodeProfile,
                visionProfile: adapter?.visionProfile,
                sharedPrefixCache: adapter?.sharedPrefixCache,
                receiptsDirectory: r.string("receipts_dir") ?? defaultReceiptsDirectory,
                serviceID: r.string("service_id"),
                processStartedAt: r.string("process_started_at"),
                memoryAllocation: adapter?.memoryAllocation,
                requestBlockedReason: r.string("request_blocked_reason"),
                lastUnloadReason: r.string("last_unload_reason"),
                taskKinds: r["task_kinds"] as? [String],
                apiKeySHA256: r.string("api_key_sha256"),
                inferenceTelemetry: (r["inference_telemetry"] as? [String: Any]).flatMap { try? Self.decode(LabValue.self, from: $0) },
                requestDefaults: (r["request_defaults"] as? [String: Any]).flatMap { try? Self.decode(LabValue.self, from: $0) },
                lastError: r.string("last_error")
            )
            server.splashConfiguredContextTokens = r.int("splash_configured_context_tokens")
            server.splashEffectiveContextTokens = r.int("splash_effective_context_tokens")
            server.splashLaunchMemoryGB = r.double("splash_launch_memory_gb")
            server.splashLaunchDraftPath = r.string("splash_launch_draft_path")
            server.workerMemory = WorkerMemoryReading(r["worker_memory"])
            server.allocatorCache = AllocatorCacheReading(r["allocator_cache"])
            return server
        }
    }

    private static func memoryPolicy(from value: Any?) -> EndpointMemoryPolicy? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let policy = try? JSONDecoder().decode(EndpointMemoryPolicy.self, from: data), policy.isValid else { return nil }
        return policy
    }

    private static func serveProcessState(_ row: [String: Any]) -> String? {
        if let alive = row["alive"] as? Bool {
            if !alive { return "stopped" }
            if let matches = row["argv_match"] as? Bool { return matches ? "running" : "mismatch" }
            return nil
        }
        return row.string("state")
    }

    /// The agent's discovery roles in its own order; buckets merge in this order, unknown roles after, alphabetically.
    static let discoveryRoleOrder = ["vision", "embedding", "coding", "reasoning", "general", "tool-use"]

    static func candidates(from data: [String: Any], key: String = "candidates") -> [DiscoverCandidate]? {
        var raw: [[String: Any]] = []
        if let list = data[key] as? [[String: Any]] {
            raw = list
        } else if let roles = data["roles"] as? [String: Any] {
            let order = discoveryRoleOrder
            let rank: (String) -> Int = { order.firstIndex(of: $0) ?? order.count }
            for role in roles.keys.sorted(by: { (rank($0), $0) < (rank($1), $1) }) {
                if let items = roles[role] as? [[String: Any]] {
                    raw.append(contentsOf: items)
                }
            }
        }
        let all = raw.compactMap { r -> DiscoverCandidate? in
            guard let repo = r.string("repo") else { return nil }
            return DiscoverCandidate(
                repo: repo,
                base: r.string("base") ?? r.string("name"),
                roles: (r["roles"] as? [String]) ?? (r["tags"] as? [String]),
                estRamGb: r.double("est_ram_gb") ?? r.double("estimated_ram_gb"),
                fits: r.bool("fits"),
                license: r.string("license"),
                wiring: r.string("wiring"),
                downloads: r.int("downloads"),
                likes: r.int("likes"),
                listRank: r.int("list_rank")
            )
        }
        // dedupe by repo id, keep first
        var seen = Set<String>()
        var out: [DiscoverCandidate] = []
        for c in all where !seen.contains(c.repo) {
            seen.insert(c.repo)
            out.append(c)
        }
        // A ranked listing merges every role into the engine's Hugging Face order.
        guard out.contains(where: { $0.listRank != nil }) else { return out }
        return out.enumerated().sorted {
            ($0.element.listRank ?? Int.max, $0.offset) < ($1.element.listRank ?? Int.max, $1.offset)
        }.map(\.element)
    }

    static func findings(from data: [String: Any], key: String = "findings") -> [DoctorFinding]? {
        guard let raw = data[key] as? [[String: Any]] else { return nil }
        return raw.compactMap { r -> DoctorFinding? in
            guard let path = r.string("path") ?? r.string("model") ?? r.string("repo") else { return nil }
            return DoctorFinding(
                path: path,
                kind: r.string("code") ?? r.string("kind"),
                message: r.string("message") ?? r.string("remediation"),
                size: r.int("size").map(Int64.init)
                    ?? r.int("bytes").map(Int64.init),
                model: r.string("model") ?? r.string("repo")
            )
        }
    }

    static func doctor(from data: [String: Any]) -> DoctorResult {
        // `doctor models` emits findings directly; `--prune` wraps its plan in `{plan, requires_confirmation}`.
        let plan = (data["plan"] as? [String: Any]) ?? data
        let findings = Self.findings(from: plan)
            ?? Self.findings(from: plan, key: "models")
        let candidates = (plan["candidates"] as? [[String: Any]]) ?? []
        let pruneCount = plan.int("prune_count")
            ?? (findings.map { $0.filter(\.isIncompleteDownload).count } ?? candidates.count)
        let summary = (plan["summary"] as? [String: Any]).map { raw in
            DoctorSummary(
                models: raw.int("models"),
                hfCacheBytes: raw.int("hf_cache_bytes").map(Int64.init),
                wiredConfigs: raw.int("wired_configs"),
                findings: raw.int("findings"),
                hfCacheChecked: raw.bool("hf_cache_checked")
            )
        }
        var reclaimed: Int64?
        if let bytes = plan.int("total_bytes") {
            reclaimed = Int64(bytes)
        } else if let rc = plan.int("reclaimed_bytes") {
            reclaimed = Int64(rc)
        }
        let removedItems = (plan["removed"] as? [[String: Any]])?
            .compactMap { r -> PrunedItem? in
                PrunedItem(repo: r.string("repo"), removed: r.bool("removed"),
                           bytes: r.int("bytes").map(Int64.init))
            }
        return DoctorResult(
            findings: findings,
            prune_count: pruneCount,
            preview_hash: plan.string("preview_hash"),
            reclaimedBytes: reclaimed,
            removed: removedItems,
            summary: summary
        )
    }

    static func decodeScan(_ data: [String: Any]) throws -> ScanResult {
        guard let modelsRaw = data["models"] as? [[String: Any]] else {
            throw ScanContractError.invalidRequiredField("models")
        }
        let repos = ((data["local_models"] as? [[String: Any]]) ?? []).reduce(into: [String: String]()) { found, record in
            if let path = record.string("path"), let repo = record.string("repo"), found[path] == nil { found[path] = repo }
        }
        let models = try modelsRaw.enumerated().map { index, raw in
            var item = ModelItem(
                path: try raw.requiredString("path", at: "models[\(index)].path"),
                name: try raw.requiredString("name", at: "models[\(index)].name"),
                bytes: try raw.requiredInt64("bytes", at: "models[\(index)].bytes"),
                modifiedAt: raw.int("modified_at"),
                shard: raw.string("shard"),
                modelKey: raw.string("model_key"),
                architecture: raw.string("architecture"),
                quantization: raw.string("quantization"),
                parameters: raw.string("parameters"),
                structure: raw.string("structure"),
                signature: raw.string("signature"),
                companion: raw.bool("companion"),
                readable: raw.bool("readable"),
                status: raw.string("status") ?? "pending",
                outputs: raw["outputs"] as? [String] ?? [],
                tensorCount: raw.int("tensor_count"),
                error: raw.string("error"),
                task: (raw.bool("companion") == true || raw.string("status") == "companion")
                    && raw["draft"] as? [String: Any] == nil
                    && (raw["task"] as? [String: Any])?["type"] as? String != "vision_projector"
                    ? ModelTask(type: .visionProjector, useCases: [], source: "scan_companion", confidence: "reported")
                    : ModelTask(dictionary: raw["task"] as? [String: Any]),
                draft: ModelDraft(dictionary: raw["draft"] as? [String: Any])
            )
            item.identity = ModelIdentity(dictionary: raw["identity"] as? [String: Any])
            item.qBits = raw["q_bits"] as? [Int]
            item.repo = repos[item.path]
            return item
        }
        let outputsRaw = (data["outputs"] as? [[String: Any]]) ?? []
        let outputs = outputsRaw.compactMap { raw -> MLXOutput? in
            guard let path = raw.string("path") else { return nil }
            let quantization = raw["quantization"] as? [String: Any]
            let info = quantization.flatMap { value -> QuantInfo? in
                guard let bits = value.int("bits") else { return nil }
                return QuantInfo(
                    bits: bits,
                    groupSize: value.int("group_size"),
                    modelType: value.string("model_type")
                )
            }
            let backend = (raw["backend"] as? [String: Any]).flatMap { value -> OutputBackend? in
                guard let id = value.string("id"), let installed = value.bool("installed") else { return nil }
                return OutputBackend(id: id, installed: installed)
            }
            let provenance = raw["provenance"] as? [String: Any]
            let projector = (provenance?["projector"] as? [String: Any]).flatMap { value -> MLXOutput.Projector? in
                guard provenance?.string("tool") == "mlx-agent.gguf",
                      let path = value.string("path"), path.hasPrefix("/"),
                      let bytes = try? value.requiredInt64("bytes", at: "outputs.provenance.projector.bytes"), bytes > 0 else { return nil }
                return MLXOutput.Projector(path: path, bytes: bytes)
            }
            return MLXOutput(
                path: path,
                name: raw.string("name") ?? path,
                modelKey: raw.string("model_key"),
                quantization: info,
                provenance: raw.string("provenance"),
                task: ModelTask(dictionary: raw["task"] as? [String: Any]),
                runtime: raw.string("runtime"),
                backend: backend,
                splashFamily: (raw["splash"] as? [String: Any])?.string("family"),
                precision: raw.string("precision"),
                projector: projector,
                repo: repos[path] ?? raw.string("repo")
            )
        }
        guard let totalsDict = data["totals"] as? [String: Any] else {
            throw ScanContractError.invalidRequiredField("totals")
        }
        let totals = ScanTotals(
            gguf: totalsDict.int("gguf") ?? models.count,
            pending: totalsDict.int("pending") ?? 0,
            converted: totalsDict.int("converted") ?? 0,
            unreadable: totalsDict.int("unreadable") ?? 0,
            bytes: try totalsDict.requiredInt64("bytes", at: "totals.bytes"),
            reclaimableBytes: try totalsDict.optionalInt64(
                "reclaimable_bytes", at: "totals.reclaimable_bytes"
            ) ?? 0
        )
        let dupRaw = (data["duplicates"] as? [[String: Any]]) ?? []
        let dups = dupRaw.map { d -> DuplicateGroup in
            DuplicateGroup(kind: d.string("kind"), modelKey: d.string("model_key"),
                           quantization: d.string("quantization"),
                           quantizations: d["quantizations"] as? [String],
                           reclaimableBytes: d.int("reclaimable_bytes").map(Int64.init),
                           keep: d.string("keep"),
                           redundant: d["redundant"] as? [String],
                           members: d["members"] as? [String],
                           count: d.int("count"),
                           groupId: d.string("group_id"), verification: d.string("verification"), identity: d.string("identity"))
        }
        let roots = (data["roots"] as? [String: Any]).map { raw in
            ScanRoots(
                gguf: raw["gguf"] as? [String] ?? [],
                mlx: raw["mlx"] as? [String] ?? []
            )
        }
        return ScanResult(
            roots: roots,
            models: models,
            outputs: outputs,
            pending: (data["pending"] as? [String]) ?? [],
            duplicates: dups,
            totals: totals,
            rootErrors: (data["root_errors"] as? [[String: Any]])?.compactMap { raw in
                guard let path = raw.string("path"), let message = raw.string("message") else { return nil }
                return ScanRootError(path: path, message: message)
            },
            storage: try (data["storage"] as? [String: Any]).map(decodeStorage),
            families: (data["families"] as? [[String: Any]])?.compactMap { raw in
                guard let id = raw.string("family_id"), let name = raw.string("name"),
                      let members = raw["members"] as? [String], !members.isEmpty,
                      let bytes = try? raw.requiredInt64("bytes", at: "families.bytes") else { return nil }
                return ModelFamily(familyID: id, name: name, members: members, bytes: bytes)
            },
            assetScan: try (data["asset_scan"] as? [String: Any]).map { raw in
                guard let compared = raw["compared"] as? Bool, let candidates = raw["candidates"] as? Int,
                      let checked = raw["checked"] as? Int, let errors = raw["errors"] as? [[String: Any]],
                      candidates >= 0, checked >= 0, checked <= candidates else {
                    throw ScanContractError.invalidRequiredField("asset_scan")
                }
                return AssetScan(compared: compared, candidates: candidates, checked: checked, errors: try errors.map { error in
                    ScanRootError(path: try error.requiredString("path", at: "asset_scan.errors.path"),
                                  message: try error.requiredString("message", at: "asset_scan.errors.message"))
                }, excludedRoots: raw["excluded_roots"] as? [String] ?? [])
            }
        )
    }

    /// Storage is optional: an engine without it leaves Reclaim on its file-level view.
    static func decodeStorage(_ raw: [String: Any]) throws -> ScanStorage {
        let items = try ((raw["items"] as? [[String: Any]]) ?? []).enumerated().map { index, item in
            StoredModel(
                path: try item.requiredString("path", at: "storage.items[\(index)].path"),
                kind: try item.requiredString("kind", at: "storage.items[\(index)].kind"),
                format: item.string("format"),
                name: item.string("name") ?? URL(fileURLWithPath: item.string("path") ?? "").lastPathComponent,
                modelKey: item.string("model_key"),
                root: item.string("root"),
                store: try item.requiredString("store", at: "storage.items[\(index)].store"),
                bytes: try item.requiredInt64("bytes", at: "storage.items[\(index)].bytes"),
                files: try ((item["files"] as? [[String: Any]]) ?? []).enumerated().map { fileIndex, file in
                    let at = "storage.items[\(index)].files[\(fileIndex)]"
                    return StoredFile(id: try file.requiredString("id", at: at + ".id"),
                                      path: try file.requiredString("path", at: at + ".path"),
                                      bytes: try file.requiredInt64("bytes", at: at + ".bytes"))
                },
                asset: try (item["asset"] as? [String: Any]).map { raw in
                    AssetEvidence(sha256: raw.string("sha256"),
                        mtimeNS: try raw.requiredInt64("mtime_ns", at: "asset.mtime_ns"),
                        ctimeNS: try raw.requiredInt64("ctime_ns", at: "asset.ctime_ns"),
                        nlink: try raw.requiredInt64("nlink", at: "asset.nlink"))
                }
            )
        }
        let roots = try ((raw["roots"] as? [[String: Any]]) ?? []).enumerated().map { index, root in
            RootUsage(
                root: try root.requiredString("root", at: "storage.roots[\(index)].root"),
                bytes: try root.requiredInt64("bytes", at: "storage.roots[\(index)].bytes"),
                totalBytes: try root.requiredInt64("total_bytes", at: "storage.roots[\(index)].total_bytes"),
                other: try ((root["other"] as? [[String: Any]]) ?? []).map { place in
                    OtherPlace(path: try place.requiredString("path", at: "storage.roots[\(index)].other.path"),
                               bytes: try place.requiredInt64("bytes", at: "storage.roots[\(index)].other.bytes"))
                }
            )
        }
        let stores = try ((raw["stores"] as? [[String: Any]]) ?? []).map { store in
            StoreUsage(store: try store.requiredString("store", at: "storage.stores.store"),
                       bytes: try store.requiredInt64("bytes", at: "storage.stores.bytes"))
        }
        return ScanStorage(diskBytes: try raw.requiredInt64("disk_bytes", at: "storage.disk_bytes"),
                           roots: roots, stores: stores, items: items)
    }
}

extension WorkbenchAPI: InferenceTaskAPI {}

private extension Dictionary where Key == String, Value == Any {
    func bool(_ key: String) -> Bool? {
        guard let v = value(key) else { return nil }
        if let b = v as? Bool { return b }
        if let i = v as? Int { return i != 0 }
        return nil
    }
}
