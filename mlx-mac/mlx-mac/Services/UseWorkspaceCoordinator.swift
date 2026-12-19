import Darwin
import Foundation

@MainActor
final class UseWorkspaceCoordinator: ObservableObject {
    @MainActor
    final class ComposerState: ObservableObject {
        @Published var text = ""
    }

    @MainActor
    final class StreamState: ObservableObject {
        @Published private(set) var turnID: UUID?
        @Published private(set) var answer = ""
        @Published private(set) var reasoning = ""

        func begin(turnID: UUID) {
            self.turnID = turnID
            answer = ""
            reasoning = ""
        }

        func apply(answer: String, reasoning: String) {
            if self.answer != answer { self.answer = answer }
            if self.reasoning != reasoning { self.reasoning = reasoning }
        }

        func reset() {
            turnID = nil
            answer = ""
            reasoning = ""
        }
    }

    @Published private(set) var sessions: [UseSession] = []
    @Published private(set) var hasDraft = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var isChanging = false
    @Published private(set) var isSending = false
    @Published var isPresentingPanel = false
    @Published private(set) var activeServer: ServerInfo?
    @Published private(set) var error: String?
    @Published private(set) var hasUnsavedChanges = false

    let composer = ComposerState()
    let stream = StreamState()

    private var _selected: UseSession?
    var selected: UseSession? {
        guard var session = _selected else { return nil }
        if session.draft != composer.text {
            session.draft = composer.text
        }
        if let turnID = activeTurnID,
           let index = session.turns.firstIndex(where: { $0.id == turnID }) {
            session.turns[index].answer = pendingStreamText
            session.turns[index].reasoning = pendingStreamReasoning
        }
        return session
    }

    private let store: UseSessionStore
    let images: UseImageStore
    private let client: UseChatClient
    private let streamUIThrottleInterval: TimeInterval
    private let streamSaveInterval: TimeInterval
    private var loadTask: Task<Void, Never>?
    private var draftTask: Task<Void, Never>?
    private var requestTask: Task<Void, Never>?
    private var streamFlushTask: Task<Void, Never>?
    private var activeTurnID: UUID?
    private var activeTurnPriorBytes = 0
    private var activeTurnPromptBytes = 0
    private var pendingStreamText = ""
    private var pendingStreamReasoning = ""
    private var lastStreamUIFlush = Date.distantPast
    private var terminating = false
    private var lastCheckpoint = Date.distantPast

    init(
        store: UseSessionStore = UseSessionStore(),
        images: UseImageStore = UseImageStore(),
        client: UseChatClient,
        streamUIThrottleInterval: TimeInterval = 0.033,
        streamSaveInterval: TimeInterval = 5.0
    ) {
        self.store = store
        self.images = images
        self.client = client
        self.streamUIThrottleInterval = streamUIThrottleInterval
        self.streamSaveInterval = streamSaveInterval
    }
    deinit { draftTask?.cancel(); requestTask?.cancel(); streamFlushTask?.cancel() }

    var canSend: Bool {
        hasLoaded && !isPresentingPanel && !isChanging && !isSending && !hasUnsavedChanges && _selected?.mode == .chat
            && _selected?.endpoint != nil && hasDraft
    }
    var canChange: Bool { hasLoaded && !isChanging && !isSending && !hasUnsavedChanges }

    func load() async {
        if hasLoaded { return }
        if let loadTask { await loadTask.value; return }
        let task = Task {
            do {
                try await store.recoverInterrupted()
                sessions = try await store.list()
                let saved = try await store.selectedID()
                if let id = saved ?? sessions.first?.id {
                    setSelected(try await store.record(id: id))
                }
                hasLoaded = true; error = nil
            } catch { self.error = "History could not be opened: " + error.localizedDescription }
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    func open(model: LibraryModel, server: ServerInfo? = nil) async throws {
        await load()
        guard canChange else { throw UseSessionError.busy }
        guard let first = UseMode.modes(for: model).first else { throw UseSessionError.modelUnavailable }
        let mode: UseMode = server?.runtime == "tasks" && UseMode.modes(for: model).contains(.tasks) ? .tasks : first
        if let recent = sessions.first(where: { Quarantine.resolve($0.modelPath) == Quarantine.resolve(model.item.path) && $0.mode == mode }) {
            try await select(id: recent.id)
            await adoptLibraryName(model.displayName, modelPath: model.item.path)
            if let server { try await setEndpoint(server) }
        } else {
            try await create(modelPath: model.item.path, modelName: model.displayName, mode: mode, endpoint: server)
        }
    }

    func create(modelPath: String, modelName: String, mode: UseMode, endpoint: ServerInfo? = nil) async throws {
        await load()
        guard canChange else { throw UseSessionError.busy }
        isChanging = true
        defer { isChanging = false }
        try await flushDraft()
        if let endpoint, !UseChatClient.matches(endpoint, modelPath: modelPath) { throw UseSessionError.changed }
        var session = UseSession(title: mode == .chat ? UseSession.chatTitle(for: modelName) : modelName + " tasks", modelPath: modelPath, modelName: modelName, mode: mode, endpoint: endpoint)
        session.settings = try await store.defaults()
        try await store.save(session)
        try await store.select(session.id)
        setSelected(session)
        await refreshList()
        error = nil
    }

    /// Switches the active empty session to a different model without losing the unsent draft,
    /// or creates a new session if the current one already has conversation turns.
    func switchModel(to model: LibraryModel, mode: UseMode, endpoint: ServerInfo? = nil) async throws {
        await load()
        guard canChange else { throw UseSessionError.busy }
        guard UseMode.modes(for: model).contains(mode) else { throw UseSessionError.modelUnavailable }
        if let endpoint {
            guard UseChatClient.matches(endpoint, modelPath: model.item.path),
                  mode == .tasks ? endpoint.runtime == "tasks" : UseChatClient.supports(endpoint) else {
                throw UseSessionError.changed
            }
        }
        if var current = _selected, current.turns.isEmpty, current.mode == mode {
            isChanging = true
            defer { isChanging = false }
            try await flushDraft()
            current.modelPath = model.item.path
            current.modelName = model.displayName
            current.title = mode == .chat ? UseSession.chatTitle(for: model.displayName) : model.displayName + " tasks"
            current.endpoint = endpoint
            current.updatedAt = Date()
            setSelected(current, syncComposer: false)
            try await saveSelected()
            await refreshList()
            error = nil
        } else {
            try await create(modelPath: model.item.path, modelName: model.displayName, mode: mode, endpoint: endpoint)
        }
    }

    func select(id: UUID) async throws {
        guard canChange else { throw UseSessionError.busy }
        isChanging = true
        defer { isChanging = false }
        try await flushDraft()
        guard let session = try await store.record(id: id) else { throw UseSessionError.history }
        try await store.select(id)
        setSelected(session)
        error = nil
    }

    /// Replaces a stored snapshot id with the current Library name, and names a still-empty "New conversation" after that model.
    func adoptLibraryName(_ name: String, modelPath: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, canChange, var session = selected,
              Quarantine.resolve(session.modelPath) == Quarantine.resolve(modelPath) else { return }
        let renamed = session.modelName != trimmed
        let retitle = session.mode == .chat && session.turns.isEmpty && session.title == UseSession.defaultChatTitle
        guard renamed || retitle else { return }
        if renamed { session.modelName = trimmed }
        if retitle { session.title = UseSession.chatTitle(for: trimmed) }
        isChanging = true
        defer { isChanging = false }
        setSelected(session, syncComposer: false)
        do {
            try await saveSelected()
            await refreshList()
        } catch {
            recordSaveFailure(error)
        }
    }

    func setEndpoint(_ server: ServerInfo?, forSessionID sessionID: UUID? = nil) async throws {
        if let sessionID, _selected?.id != sessionID { throw UseSessionError.changed }
        guard canChange, let session = _selected else { throw UseSessionError.history }
        if let server {
            guard UseChatClient.matches(server, modelPath: session.modelPath),
                  session.mode == .tasks ? server.runtime == "tasks" : server.supportsChatCompletions else { throw UseSessionError.changed }
        }
        isChanging = true
        defer { isChanging = false }
        try await flushDraft()
        if var updated = _selected {
            updated.endpoint = server
            setSelected(updated, syncComposer: false)
        }
        try await saveSelected()
        error = nil
    }
    func setSettings(_ value: UseRequestDefaults, saveDefaults: Bool) async throws {
        guard canChange else { throw UseSessionError.busy }
        try value.validate()
        isChanging = true
        defer { isChanging = false }
        try await flushDraft()
        if var updated = _selected {
            updated.settings = value
            setSelected(updated, syncComposer: false)
        }
        try await saveSelected()
        if saveDefaults { try await store.saveDefaults(value) }
    }
    func updateDraft(_ text: String) {
        guard !isSending, !isChanging, _selected != nil else { return }
        if composer.text != text {
            composer.text = text
        }
        let nonEmpty = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasDraft != nonEmpty {
            hasDraft = nonEmpty
        }
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
                try Task.checkCancellation()
                try await self?.saveSelected()
            } catch is CancellationError {} catch { self?.recordSaveFailure(error) }
        }
    }
    func flushDraft() async throws {
        draftTask?.cancel()
        await draftTask?.value
        draftTask = nil
        if _selected != nil {
            _selected?.draft = composer.text
            try await saveSelected()
        }
    }
    func flushPendingSave() async throws {
        draftTask?.cancel()
        await draftTask?.value
        draftTask = nil
        if _selected != nil {
            _selected?.draft = composer.text
            if let turnID = activeTurnID,
               let index = _selected?.turns.firstIndex(where: { $0.id == turnID }) {
                _selected?.turns[index].answer = pendingStreamText
                _selected?.turns[index].reasoning = pendingStreamReasoning
            }
            try await saveSelected()
        }
    }
    func retrySave() async {
        do { try await saveSelected(); hasUnsavedChanges = false; error = nil }
        catch { recordSaveFailure(error) }
    }
    func setSource(_ source: LocalTextSource?, sessionID: UUID) async throws {
        guard canChange, _selected?.id == sessionID, _selected?.mode == .chat else { throw LocalTextError.destination }
        isChanging = true
        defer { isChanging = false }
        try await flushDraft()
        if let source {
            guard let server = _selected?.endpoint else { throw LocalTextError.destination }
            try await source.check(server: server)
        }
        try Task.checkCancellation()
        guard var session = _selected, session.id == sessionID else { throw LocalTextError.destination }
        session.draftSource = source
        setSelected(session, syncComposer: false)
        do { try await saveSelected() }
        catch { recordSaveFailure(error); throw error }
    }

    func addImage(_ url: URL) async {
        guard canChange, UseChatClient.supportsImages(_selected?.endpoint), (_selected?.draftImages.count ?? 4) < 4 else { return }
        isChanging = true
        defer { isChanging = false }
        do {
            try await flushDraft()
            let image = try await images.importImage(url)
            if var updated = _selected, updated.draftImages.contains(where: { $0.id == image.id }) != true {
                updated.draftImages.append(image)
                setSelected(updated, syncComposer: false)
            }
            try await saveSelected()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    func removeImage(_ image: UseImage) async {
        guard canChange else { return }
        isChanging = true
        defer { isChanging = false }
        do {
            try await flushDraft()
            if var updated = _selected {
                updated.draftImages.removeAll { $0.id == image.id }
                setSelected(updated, syncComposer: false)
            }
            try await saveSelected()
            try await images.trashIfUnused(image, retainedHashes: store.retainedImageHashes())
        } catch { self.error = error.localizedDescription }
    }

    @discardableResult
    func send() -> Task<Void, Never>? {
        guard canSend, let session = selected else { return nil }
        return begin(prompt: session.draft, inputImages: session.draftImages, source: session.draftSource, retryOf: nil)
    }
    @discardableResult
    func retryLastTurn() -> Task<Void, Never>? {
        guard canChange, let last = _selected?.turns.last, last.state.canRetry else { return nil }
        return begin(prompt: last.prompt, inputImages: last.images, source: last.source, retryOf: last.id)
    }
    func stop() { requestTask?.cancel() }
    func showError(_ error: Error) { self.error = error.localizedDescription }

    func prepareForQuit() async -> Bool {
        terminating = true
        draftTask?.cancel(); requestTask?.cancel(); streamFlushTask?.cancel(); streamFlushTask = nil
        guard var session = selected else { return true }
        session.wasSending = false
        for index in session.turns.indices where session.turns[index].state == .sending {
            session.turns[index].state = .interrupted
            session.turns[index].notice = UseSessionError.interrupted.localizedDescription
        }
        activeTurnID = nil
        pendingStreamText = ""
        pendingStreamReasoning = ""
        stream.reset()
        setSelected(session)
        do {
            try await store.save(session)
            hasUnsavedChanges = false
            return true
        } catch {
            terminating = false
            recordSaveFailure(error)
            return false
        }
    }

    func export(to destination: URL, json: Bool) async throws {
        draftTask?.cancel()
        await draftTask?.value
        guard let session = selected else { throw UseSessionError.history }
        try await Task.detached(priority: .utility) {
            let data: Data
            if json {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                data = try encoder.encode(session.exportCopy)
            } else { data = Data(session.markdown().utf8) }
            let parent = destination.deletingLastPathComponent()
            guard (try? destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { throw UseSessionError.history }
            let temporary = parent.appendingPathComponent(".use-export-\(UUID())")
            let descriptor = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? output.close(); try? FileManager.default.removeItem(at: temporary) }
            try output.write(contentsOf: data); try output.synchronize(); try output.close()
            guard rename(temporary.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }.value
    }

    private func begin(prompt: String, inputImages: [UseImage], source: LocalTextSource?, retryOf: UUID?) -> Task<Void, Never>? {
        guard let session = _selected, let server = session.endpoint,
              UseChatClient.supports(server), UseChatClient.matches(server, modelPath: session.modelPath),
              !isSending, !isChanging, !hasUnsavedChanges else { error = UseSessionError.noEndpoint.localizedDescription; return nil }
        isSending = true
        activeServer = server
        error = nil
        let task = Task { await perform(prompt: prompt, inputImages: inputImages, source: source, retryOf: retryOf, server: server) }
        requestTask = task
        return task
    }
    private func perform(prompt: String, inputImages: [UseImage], source: LocalTextSource?, retryOf: UUID?, server: ServerInfo) async {
        var dispatched = false
        defer {
            streamFlushTask?.cancel()
            streamFlushTask = nil
            pendingStreamText = ""
            pendingStreamReasoning = ""
            stream.reset()
            isSending = false
            activeServer = nil
            activeTurnID = nil
            activeTurnPriorBytes = 0
            activeTurnPromptBytes = 0
            requestTask = nil
        }
        do {
            try await flushDraft()
            try Task.checkCancellation()
            guard let session = _selected else { throw UseSessionError.history }
            try await source?.check(server: server)
            let userInput = source.map { prompt + "\n\n" + $0.context } ?? prompt
            guard userInput.utf8.count <= 32768 else { throw UseSessionError.requestTooLarge }
            let token = try await client.prepare(server)
            let messages = try await UseChatRequest.messages(session: session, prompt: userInput, images: inputImages, inputs: images, server: server)
            try Task.checkCancellation()
            var turn = UseTurn(prompt: prompt, images: inputImages, endpoint: server, settings: session.settings)
            turn.retryOf = retryOf
            turn.source = source
            var pending = session
            pending.turns.append(turn)
            if retryOf == nil { pending.draft = ""; pending.draftImages = []; pending.draftSource = nil }
            pending.wasSending = true
            if session.turns.isEmpty { pending.title = String(prompt.split(whereSeparator: \.isNewline).first.map(String.init)?.prefix(64) ?? "Conversation") }
            try pending.validate()
            let turnID = turn.id
            activeTurnID = turnID
            pendingStreamText = ""
            pendingStreamReasoning = ""
            lastStreamUIFlush = .distantPast
            stream.begin(turnID: turnID)
            setSelected(pending)
            activeTurnPriorBytes = session.turns.reduce(0) {
                $0 + $1.promptBytes + $1.answer.utf8.count + $1.reasoning.utf8.count
            }
            activeTurnPromptBytes = turn.promptBytes
            // The durable pending turn precedes the only inference request.
            try await saveSelected()
            lastCheckpoint = Date()
            try await source?.check(server: server)
            try await client.assertCurrent(server)
            try Task.checkCancellation()
            dispatched = true
            let result = try await client.stream(server, messages, session.settings, token, { [weak self] text, reasoning in
                guard let self else { throw CancellationError() }
                try await self.receive(text: text, reasoning: reasoning, turnID: turnID)
            })
            let matchesSchema: Bool
            if let schema = session.settings.schema, result.finishReason == "stop" {
                let answer = result.text
                matchesSchema = await WorkbenchIO.perform { schema.accepts(answer) }
            } else {
                matchesSchema = true
            }
            // The answer belongs to the frozen excerpt already sent. Later edits affect retries only.
            try await client.assertCurrent(server)
            try Task.checkCancellation()
            streamFlushTask?.cancel()
            streamFlushTask = nil
            if var completed = _selected {
                if let index = completed.turns.firstIndex(where: { $0.id == turnID }) {
                    completed.turns[index].answer = result.text
                    completed.turns[index].reasoning = result.reasoningText ?? ""
                    switch result.finishReason {
                    case "stop" where !matchesSchema:
                        completed.turns[index].state = .failed
                        completed.turns[index].notice = ReplySchema.Issue.mismatch.localizedDescription
                    case "stop" where !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: completed.turns[index].state = .complete
                    case "stop": completed.turns[index].state = .interrupted; completed.turns[index].notice = "The server returned no answer text."
                    case "length": completed.turns[index].state = .limited
                    default: completed.turns[index].state = .interrupted; completed.turns[index].notice = UseSessionError.interrupted.localizedDescription
                    }
                }
                completed.wasSending = false
                activeTurnID = nil
                pendingStreamText = ""
                pendingStreamReasoning = ""
                stream.reset()
                setSelected(completed, syncComposer: false)
            }
            try await saveSelected()
            await refreshList()
        } catch {
            if terminating { return }
            streamFlushTask?.cancel()
            streamFlushTask = nil
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            let requestRejected: Bool
            if case UseSessionError.requestTooLarge = error { requestRejected = true }
            else { requestRejected = false }
            let refusal = requestRejected || (error as? ProbeHTTPError).map { value in
                if case .httpStatus(let status, _) = value { return [400, 401, 403, 404, 409, 422].contains(status) }
                return false
            } ?? false
            let notice = cancelled
                ? (dispatched ? "Stopped waiting. The server may still be finishing this request. The partial answer is retained." : "Cancelled before sending.")
                : error.localizedDescription
            let restoreDraft = retryOf == nil && (!dispatched || refusal)
            if var failed = _selected {
                if let turnID = activeTurnID, let index = failed.turns.firstIndex(where: { $0.id == turnID }) {
                    failed.turns[index].answer = pendingStreamText
                    failed.turns[index].reasoning = pendingStreamReasoning
                    failed.turns[index].state = cancelled ? .stoppedWaiting : (dispatched && !refusal ? .interrupted : .failed)
                    failed.turns[index].notice = notice
                }
                if restoreDraft { failed.draft = prompt; failed.draftImages = inputImages; failed.draftSource = source }
                failed.wasSending = false
                activeTurnID = nil
                pendingStreamText = ""
                pendingStreamReasoning = ""
                stream.reset()
                setSelected(failed, syncComposer: restoreDraft)
            }
            self.error = notice
            do { try await saveSelected(); await refreshList() }
            catch { recordSaveFailure(error) }
        }
    }
    private func receive(text: String, reasoning: String, turnID: UUID) async throws {
        guard !terminating, activeTurnID == turnID else { throw CancellationError() }
        try Task.checkCancellation()
        guard _selected != nil else { throw UseSessionError.history }
        guard activeTurnPriorBytes + activeTurnPromptBytes + text.utf8.count + reasoning.utf8.count <= 8_388_608 else { throw UseSessionError.history }
        pendingStreamText = text
        pendingStreamReasoning = reasoning
        let now = Date()
        let elapsed = now.timeIntervalSince(lastStreamUIFlush)
        if elapsed >= streamUIThrottleInterval {
            flushStreamUI(now: now)
        } else if streamFlushTask == nil {
            let remaining = max(0, streamUIThrottleInterval - elapsed)
            streamFlushTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(remaining))
                    try Task.checkCancellation()
                    self?.flushStreamUI(now: Date())
                } catch {}
            }
        }
        if now.timeIntervalSince(lastCheckpoint) >= streamSaveInterval {
            lastCheckpoint = now
            try await saveSelected()
        }
    }
    private func flushStreamUI(now: Date) {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        lastStreamUIFlush = now
        if activeTurnID != nil {
            stream.apply(answer: pendingStreamText, reasoning: pendingStreamReasoning)
        }
    }
    private func setSelected(_ newValue: UseSession?, syncComposer: Bool = true) {
        objectWillChange.send()
        _selected = newValue
        if syncComposer {
            let draft = newValue?.draft ?? ""
            if composer.text != draft {
                composer.text = draft
            }
            let nonEmpty = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasDraft != nonEmpty {
                hasDraft = nonEmpty
            }
        }
    }
    private func saveSelected() async throws {
        guard var session = selected else { return }
        session.updatedAt = Date()
        do {
            try await store.save(session)
            if _selected?.id == session.id {
                _selected?.draft = session.draft
                _selected?.updatedAt = session.updatedAt
            }
            if hasUnsavedChanges { error = nil }
            hasUnsavedChanges = false
        } catch { recordSaveFailure(error); throw error }
    }
    private func recordSaveFailure(_ error: Error) {
        hasUnsavedChanges = true
        self.error = "History could not be saved: " + error.localizedDescription
    }
    private func refreshList() async {
        do { sessions = try await store.list() }
        catch { self.error = "History could not be refreshed: " + error.localizedDescription }
    }
}
