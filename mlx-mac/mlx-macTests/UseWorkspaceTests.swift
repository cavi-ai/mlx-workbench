import AppKit
import Combine
import CoreText
import Foundation
import XCTest
@testable import mlx_workbench

final class UseWorkspaceTests: XCTestCase {
    func testRecoveryKeepsPartialAnswerWithoutReplayingRequest() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("use-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = UseSessionStore(url: folder.appendingPathComponent("sessions.json"))
        var session = UseSession(title: "A conversation", modelPath: "/Models/chat", modelName: "Local chat", mode: .chat)
        var turn = UseTurn(prompt: "Explain the change", images: [], endpoint: ServerInfo(path: "/Models/chat", port: 8085), settings: UseRequestDefaults())
        turn.answer = "The partial answer"
        session.turns = [turn]; session.wasSending = true
        try await store.save(session)
        try await store.recoverInterrupted()
        let record = try await store.record(id: session.id)
        let restored = try XCTUnwrap(record)
        XCTAssertEqual(restored.turns.first?.answer, "The partial answer")
        XCTAssertEqual(restored.turns.first?.state, .interrupted)
        XCTAssertFalse(restored.wasSending)
        let list = try await store.list()
        XCTAssertEqual(list.count, 1)
        XCTAssertTrue(list[0].turns.isEmpty, "History navigation must not load every answer")
    }
    @MainActor
    func testConversationPersistsBeforeSendAndRestoresCompleteContext() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        coordinator.updateDraft("First question")
        coordinator.isPresentingPanel = true
        XCTAssertFalse(coordinator.canSend)
        coordinator.isPresentingPanel = false
        let first = try XCTUnwrap(coordinator.send()); await first.value
        XCTAssertEqual(coordinator.selected?.turns.last?.state, .complete)
        coordinator.updateDraft("Follow up")
        let second = try XCTUnwrap(coordinator.send()); await second.value
        let requests = await recorder.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[1].map { $0["role"]?.stringValue }, ["user", "assistant", "user"])
        XCTAssertEqual(requests[1][0]["content"], .string("First question"))
        XCTAssertEqual(requests[1][1]["content"], .string("A saved answer"))
        let restored = fixture.coordinator(recorder)
        await restored.load()
        XCTAssertEqual(restored.selected?.id, coordinator.selected?.id)
        XCTAssertEqual(restored.selected?.turns.count, 2)
        XCTAssertEqual(restored.selected?.turns.last?.answer, "A saved answer")
        let count = await recorder.requests.count
        XCTAssertEqual(count, 2, "Opening history must not replay inference")
    }

    @MainActor
    func testDefaultsAndDraftsPersistWithoutSending() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat)
        let settings = UseRequestDefaults(maximumTokens: 512, temperature: 0, systemPrompt: "Keep answers brief.")
        try await coordinator.setSettings(settings, saveDefaults: true)
        coordinator.updateDraft("An unsent draft")
        try await coordinator.flushDraft()
        let restored = fixture.coordinator(recorder); await restored.load()
        XCTAssertEqual(restored.selected?.draft, "An unsent draft")
        try await restored.create(modelPath: "/Models/other", modelName: "Other", mode: .chat)
        XCTAssertEqual(restored.selected?.settings, settings)
        let count = await recorder.requests.count
        XCTAssertEqual(count, 0)
    }

    @MainActor
    func testMissingCredentialAndDriftNeverSubmitOrLoseDraft() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        await recorder.setPrepareError(true)
        coordinator.updateDraft("Keep this input")
        let first = try XCTUnwrap(coordinator.send()); await first.value
        XCTAssertEqual(coordinator.selected?.draft, "Keep this input")
        await recorder.setPrepareError(false)
        await recorder.setDrift(true)
        let second = try XCTUnwrap(coordinator.send()); await second.value
        XCTAssertEqual(coordinator.selected?.draft, "Keep this input")
        let count = await recorder.requests.count
        XCTAssertEqual(count, 0)
        XCTAssertEqual(coordinator.selected?.turns.last?.state, .failed)
    }

    @MainActor
    func testStopRetainsPartialAnswerAndOnlyExplicitRetrySendsAgain() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let started = expectation(description: "Owned request started")
        let recorder = Recorder(store: fixture.store, started: started)
        await recorder.setHold(true)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        coordinator.updateDraft("A long answer")
        let task = try XCTUnwrap(coordinator.send())
        await fulfillment(of: [started], timeout: 5)
        coordinator.stop(); await task.value
        XCTAssertEqual(coordinator.selected?.turns.last?.state, .stoppedWaiting)
        XCTAssertEqual(coordinator.selected?.turns.last?.answer, "A saved answer")
        XCTAssertTrue(coordinator.selected?.turns.last?.notice?.contains("server may still") == true)
        let restored = fixture.coordinator(recorder); await restored.load()
        var count = await recorder.requests.count
        XCTAssertEqual(count, 1)
        await recorder.setHold(false)
        restored.updateDraft("A new unsent question")
        let retry = try XCTUnwrap(restored.retryLastTurn()); await retry.value
        count = await recorder.requests.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(restored.selected?.draft, "A new unsent question")
        XCTAssertEqual(restored.selected?.turns.last?.retryOf, restored.selected?.turns.first?.id)
        let request = await recorder.requests.last
        XCTAssertEqual(request?.count, 1, "Unconfirmed replies must not become conversation context")
    }

    @MainActor
    func testEarlyEOFIsInterruptedAndSaveFailureBlocksInference() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        await recorder.setFinish(nil)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        coordinator.updateDraft("Explain")
        let task = try XCTUnwrap(coordinator.send()); await task.value
        XCTAssertEqual(coordinator.selected?.turns.last?.state, .interrupted)
        let database = fixture.url.appendingPathExtension("sqlite")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: database.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: database.path) }
        coordinator.updateDraft("Must remain unsent")
        let blocked = try XCTUnwrap(coordinator.send()); await blocked.value
        XCTAssertTrue(coordinator.hasUnsavedChanges)
        XCTAssertEqual(coordinator.selected?.draft, "Must remain unsent")
        let count = await recorder.requests.count
        XCTAssertEqual(count, 1)
    }

    func testImageReuseAndContextRequireAnEligibleServerAndUnchangedBytes() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let source = fixture.folder.appendingPathComponent("input.png"); try png.write(to: source)
        let first = try await fixture.images.importImage(source)
        let second = try await fixture.images.importImage(source)
        XCTAssertEqual(first, second)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.inputRoot.path).count, 1)
        let session = UseSession(title: "Vision", modelPath: "/Models/chat", modelName: "Vision", mode: .chat)
        do {
            _ = try await UseChatRequest.messages(session: session, prompt: "Describe", images: [first], inputs: fixture.images, server: Self.server())
            XCTFail("A text server accepted image input")
        } catch {}
        let messages = try await UseChatRequest.messages(session: session, prompt: "Describe", images: [first], inputs: fixture.images, server: Self.server(runtime: "mlx-vlm"))
        let parts = try XCTUnwrap(messages.first?["content"]?.arrayValue)
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts[1].objectValue?["image_url"]?.objectValue?["url"]?.stringValue?.hasPrefix("data:image/png;base64,") == true)
        try Data("changed".utf8).write(to: fixture.inputRoot.appendingPathComponent(first.filename))
        do { _ = try await fixture.images.bytes(first); XCTFail("Changed input reused") } catch {}
        XCTAssertEqual(try Data(contentsOf: source), png)
    }

    @MainActor
    func testExportsKeepAnswerAndOriginWithoutCredentials() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        coordinator.updateDraft("Export this")
        let task = try XCTUnwrap(coordinator.send()); await task.value
        let markdown = fixture.folder.appendingPathComponent("chat.md")
        let json = fixture.folder.appendingPathComponent("chat.json")
        try await coordinator.export(to: markdown, json: false)
        try await coordinator.export(to: json, json: true)
        XCTAssertTrue(try String(contentsOf: markdown, encoding: .utf8).contains("A saved answer"))
        let bytes = try Data(contentsOf: json)
        let exported = try JSONDecoder().decode(UseSession.self, from: bytes)
        XCTAssertEqual(exported.turns.first?.endpoint.pid, 51)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture-key"))
        let linked = fixture.folder.appendingPathComponent("linked.md")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: markdown)
        do { try await coordinator.export(to: linked, json: false); XCTFail("Export followed a symbolic link") } catch {}
    }

    func testRequestBoundsAndActiveWorkClaims() throws {
        for settings in [UseRequestDefaults(maximumTokens: 0), UseRequestDefaults(temperature: .nan), UseRequestDefaults(temperature: 3),
                         UseRequestDefaults(systemPrompt: String(repeating: "x", count: 8193))] { XCTAssertThrowsError(try settings.validate()) }
        var occupancy = ModelOccupancy()
        occupancy.add(["/Models/chat"], for: .workSession)
        occupancy.add(["/Models/task"], for: .servedTask)
        XCTAssertTrue(occupancy.blocksStop(modelIdentity: "/Models/chat"))
        XCTAssertTrue(occupancy.blocksStop(modelIdentity: "/Models/task"))
    }

    @MainActor
    func testQuitFlushesTheLatestDraftBeforeDebounce() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat)
        coordinator.updateDraft("Last keystroke")
        let saved = await coordinator.prepareForQuit()
        XCTAssertTrue(saved)
        let restored = fixture.coordinator(recorder); await restored.load()
        XCTAssertEqual(restored.selected?.draft, "Last keystroke")
        let count = await recorder.requests.count
        XCTAssertEqual(count, 0)
    }

    func testConversationTransportSendsHistoryAndStreamsUpdates() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UseChatHTTPFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let messages: [[String: JSONValue]] = [["role": .string("user"), "content": .string("First")],
            ["role": .string("assistant"), "content": .string("Saved")], ["role": .string("user"), "content": .string("Follow up")]]
        let updates = Updates()
        let answer = try await OpenAIEndpointProber(session: session, bearerToken: "fixture-inference-key")
            .conversation(baseURL: URL(string: "http://127.0.0.1:8085")!, model: "/Models/chat", messages: messages,
                          settings: UseRequestDefaults(maximumTokens: 512, temperature: 0.2)) { text, _ in await updates.append(text) }
        XCTAssertEqual(answer.text, "Hello there")
        XCTAssertEqual(answer.finishReason, "stop")
        let chunks = await updates.values
        XCTAssertEqual(chunks, ["Hello", "Hello there"])
    }

    actor Updates {
        var values: [String] = []
        func append(_ value: String) { values.append(value) }
    }

    private actor StreamGate {
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor
    func testFullHistoryRefusesAnotherTurnWithoutPoisoningSavedWork() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        var session = UseSession(title: "Full conversation", modelPath: "/Models/chat", modelName: "Local", mode: .chat, endpoint: Self.server())
        session.turns = (0..<100).map { index in
            var turn = UseTurn(prompt: "Question \(index)", images: [], endpoint: Self.server(), settings: UseRequestDefaults())
            turn.answer = "Answer"; turn.state = .complete
            return turn
        }
        try await fixture.store.save(session); try await fixture.store.select(session.id)
        let coordinator = fixture.coordinator(recorder); await coordinator.load()
        coordinator.updateDraft("Keep this draft")
        let task = try XCTUnwrap(coordinator.send()); await task.value
        XCTAssertEqual(coordinator.selected?.turns.count, 100)
        XCTAssertEqual(coordinator.selected?.draft, "Keep this draft")
        XCTAssertFalse(coordinator.hasUnsavedChanges)
        XCTAssertTrue(coordinator.canChange)
        let count = await recorder.requests.count
        XCTAssertEqual(count, 0)
    }

    @MainActor
    func testUnsaveableDraftCanStillBeExportedAndEdited() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local", mode: .chat)
        let draft = String(repeating: "x", count: 32769)
        coordinator.updateDraft(draft)
        do { try await coordinator.flushDraft(); XCTFail("Expected draft limit") } catch {}
        let export = fixture.folder.appendingPathComponent("draft.md")
        try await coordinator.export(to: export, json: false)
        XCTAssertTrue(try String(contentsOf: export, encoding: .utf8).contains(draft))
        coordinator.updateDraft("A corrected draft")
        try await coordinator.flushDraft()
        XCTAssertFalse(coordinator.hasUnsavedChanges)
        XCTAssertNil(coordinator.error)
    }

    @MainActor
    func testNewChatTakesTheModelNameAsItsTitle() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let coordinator = fixture.coordinator(Recorder(store: fixture.store))
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat)
        XCTAssertEqual(coordinator.selected?.title, "Local chat")
    }

    @MainActor
    func testOpeningASnapshotSessionAdoptsTheLibraryName() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let hash = "a49db27f5d4190db44ee3e38db8cd2f864b75af4"
        let session = UseSession(title: UseSession.defaultChatTitle, modelPath: "/Models/moondream", modelName: hash, mode: .chat)
        try await fixture.store.save(session)
        let coordinator = fixture.coordinator(Recorder(store: fixture.store))
        try await coordinator.open(model: Self.readyChatModel(path: "/Models/moondream", storedName: hash, displayName: "moondream3-preview-mlx-4bit"))
        XCTAssertEqual(coordinator.selected?.id, session.id)
        XCTAssertEqual(coordinator.selected?.modelName, "moondream3-preview-mlx-4bit")
        XCTAssertEqual(coordinator.selected?.title, "moondream3-preview-mlx-4bit")
        let stored = try await fixture.store.record(id: session.id)
        XCTAssertEqual(stored?.modelName, "moondream3-preview-mlx-4bit")
        XCTAssertEqual(stored?.title, "moondream3-preview-mlx-4bit")
    }

    @MainActor
    func testATitledSessionWithTurnsKeepsItsTitleWhenTheLibraryNameChanges() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let hash = "a49db27f5d4190db44ee3e38db8cd2f864b75af4"
        var session = UseSession(title: "Ceiling height", modelPath: "/Models/moondream", modelName: hash, mode: .chat)
        var turn = UseTurn(prompt: "What is a reasonable ceiling height?", images: [], endpoint: Self.server(), settings: UseRequestDefaults())
        turn.answer = "Nine feet"
        turn.state = .complete
        session.turns = [turn]
        try await fixture.store.save(session)
        let coordinator = fixture.coordinator(Recorder(store: fixture.store))
        try await coordinator.open(model: Self.readyChatModel(path: "/Models/moondream", storedName: hash, displayName: "moondream3-preview-mlx-4bit"))
        XCTAssertEqual(coordinator.selected?.title, "Ceiling height")
        XCTAssertEqual(coordinator.selected?.modelName, "moondream3-preview-mlx-4bit")
        XCTAssertEqual(coordinator.selected?.turns.count, 1)
    }

    func testLibraryIndexLooksUpAModelOncePerSnapshot() {
        let model = Self.readyChatModel(path: "/Models/moondream", storedName: "a49db27f5d4190db44ee3e38db8cd2f864b75af4", displayName: "moondream3-preview-mlx-4bit")
        let skipped = LibraryModel(item: model.item, displayName: "Not ready", readiness: .needsConversion)
        let first = LibraryModel(item: model.item, displayName: "First name", readiness: .ready)
        let second = LibraryModel(item: model.item, displayName: "Second name", readiness: .ready)
        let index = UseLibraryIndex([skipped, first, second])
        let session = UseSession(title: UseSession.defaultChatTitle, modelPath: model.item.path, modelName: "a49db27f5d4190db44ee3e38db8cd2f864b75af4", mode: .chat)
        XCTAssertEqual(index.usable.map(\.displayName), ["First name", "Second name"])
        XCTAssertEqual(index.model(for: model.item.path)?.displayName, "First name")
        XCTAssertEqual(index.displayName(for: session), "First name")
        let missing = UseSession(title: "Kept", modelPath: "/Models/missing", modelName: "Stored name", mode: .chat)
        XCTAssertEqual(index.displayName(for: missing), "Stored name")
        XCTAssertNil(index.model(for: missing.modelPath))
    }

    @MainActor
    func testEndpointSelectionRejectsADifferentSessionForTheSameModel() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let coordinator = fixture.coordinator(Recorder(store: fixture.store))
        let path = "/Models/chat"
        try await coordinator.create(modelPath: path, modelName: "Local chat", mode: .chat)
        let original = try XCTUnwrap(coordinator.selected?.id)
        try await coordinator.create(modelPath: path, modelName: "Local chat", mode: .chat)
        let other = try XCTUnwrap(coordinator.selected?.id)

        do {
            try await coordinator.setEndpoint(Self.server(), forSessionID: original)
            XCTFail("A late startup must not set the endpoint in the newly selected chat")
        } catch UseSessionError.changed {}
        XCTAssertEqual(coordinator.selected?.id, other)
        XCTAssertNil(coordinator.selected?.endpoint)
        let stored = try await fixture.store.record(id: other)
        XCTAssertNil(stored?.endpoint)

        try await coordinator.select(id: original)
        try await coordinator.setEndpoint(Self.server(), forSessionID: original)
        let connected = try await fixture.store.record(id: original)
        XCTAssertEqual(connected?.endpoint?.port, Self.server().port)
    }

    @MainActor
    func testDraftTypingIsolatesCoordinatorInvalidationsAndPersistsOnFlush() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())

        var coordinatorChanges = 0
        var composerChanges = 0
        var cancellables: Set<AnyCancellable> = []
        coordinator.objectWillChange.sink { coordinatorChanges += 1 }.store(in: &cancellables)
        coordinator.composer.objectWillChange.sink { composerChanges += 1 }.store(in: &cancellables)

        coordinator.updateDraft("H")
        XCTAssertEqual(coordinatorChanges, 1, "Empty-to-non-empty transition updates canSend once")
        XCTAssertEqual(composerChanges, 1)

        for text in ["He", "Hel", "Hell", "Hello"] {
            coordinator.updateDraft(text)
        }
        XCTAssertEqual(coordinatorChanges, 1, "Typing subsequent characters must not invalidate UseWorkspaceCoordinator")
        XCTAssertEqual(composerChanges, 5)
        XCTAssertEqual(coordinator.composer.text, "Hello")
        XCTAssertEqual(coordinator.selected?.draft, "Hello")

        try await coordinator.flushDraft()
        let reopened = fixture.coordinator(recorder)
        await reopened.load()
        XCTAssertEqual(reopened.selected?.draft, "Hello")
        XCTAssertEqual(reopened.composer.text, "Hello")
    }

    @MainActor
    func testStreamingThrottlesUIUpdatesDebouncesSavesAndFlushesOnCompletionAndQuit() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let midStreamReached = expectation(description: "mid-stream chunks emitted")
        let releaseStream = StreamGate()
        let streamClient = UseChatClient(
            prepare: { _ in "fixture-key" },
            assertCurrent: { _ in },
            stream: { _, _, _, _, update in
                for index in 1...25 {
                    try await update("chunk-\(index)", "reason-\(index)")
                }
                midStreamReached.fulfill()
                await releaseStream.wait()
                return ProbeSample(
                    text: "final answer",
                    completionTokens: 25,
                    timeToFirstTokenSeconds: 0.01,
                    durationSeconds: 0.1,
                    metricsEstimated: false,
                    finishReason: "stop"
                )
            }
        )
        let coordinator = UseWorkspaceCoordinator(
            store: fixture.store,
            images: fixture.images,
            client: streamClient,
            streamUIThrottleInterval: 0.05,
            streamSaveInterval: 5.0
        )
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        coordinator.updateDraft("Stream test")

        var coordinatorChanges = 0
        var streamChanges = 0
        var cancellables: Set<AnyCancellable> = []
        coordinator.objectWillChange.sink { coordinatorChanges += 1 }.store(in: &cancellables)
        coordinator.stream.objectWillChange.sink { streamChanges += 1 }.store(in: &cancellables)

        let sendTask = try XCTUnwrap(coordinator.send())
        await fulfillment(of: [midStreamReached], timeout: 5)
        let coordinatorChangesMidStream = coordinatorChanges
        // Wait long enough for the 50ms trailing UI throttle flush to deliver chunk-25.
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(coordinator.stream.answer, "chunk-25")
        XCTAssertEqual(coordinator.stream.reasoning, "reason-25")
        XCTAssertLessThan(streamChanges, 25, "Rapid streamed tokens must be throttled rather than publishing every chunk")
        XCTAssertEqual(coordinatorChanges, coordinatorChangesMidStream, "Throttle flush must only invalidate StreamState, not UseWorkspaceCoordinator")

        // Verify the 5s save debounce did not write intermediate chunks to disk yet.
        let sessionID = try XCTUnwrap(coordinator.selected?.id)
        let onDiskMidStream = try await fixture.store.record(id: sessionID)
        XCTAssertEqual(onDiskMidStream?.turns.last?.answer, "")

        await releaseStream.release()
        await sendTask.value
        XCTAssertEqual(coordinator.selected?.turns.last?.state, .complete)
        XCTAssertEqual(coordinator.selected?.turns.last?.answer, "final answer")
        let persisted = try await fixture.store.record(id: sessionID)
        XCTAssertEqual(persisted?.turns.last?.answer, "final answer")

        // Verify prepareForQuit flushes buffered stream output immediately.
        let quitStreamStarted = expectation(description: "quit stream emitted partial")
        let quitGate = StreamGate()
        let quitClient = UseChatClient(
            prepare: { _ in "fixture-key" },
            assertCurrent: { _ in },
            stream: { _, _, _, _, update in
                try await update("partial streamed", "")
                quitStreamStarted.fulfill()
                await quitGate.wait()
                return ProbeSample(text: "partial streamed", completionTokens: 2, timeToFirstTokenSeconds: 0.01, durationSeconds: 0.1, metricsEstimated: false, finishReason: "stop")
            }
        )
        let quitCoordinator = UseWorkspaceCoordinator(
            store: fixture.store,
            images: fixture.images,
            client: quitClient,
            streamUIThrottleInterval: 0.033,
            streamSaveInterval: 5.0
        )
        await quitCoordinator.load()
        quitCoordinator.updateDraft("Interrupted by quit")
        let quitTask = try XCTUnwrap(quitCoordinator.send())
        await fulfillment(of: [quitStreamStarted], timeout: 5)
        let saved = await quitCoordinator.prepareForQuit()
        await quitGate.release()
        await quitTask.value
        XCTAssertTrue(saved)

        let reopenedStore = UseSessionStore(url: fixture.url)
        let restored = try await reopenedStore.record(id: sessionID)
        XCTAssertEqual(restored?.turns.last?.state, .interrupted)
        XCTAssertEqual(restored?.turns.last?.answer, "partial streamed")
        XCTAssertFalse(restored?.wasSending ?? true)
    }

    static func readyChatModel(path: String, storedName: String, displayName: String) -> LibraryModel {
        let item = ModelItem(path: path, name: storedName, bytes: 1, modifiedAt: nil, shard: nil, modelKey: nil,
            architecture: nil, quantization: nil, parameters: nil, structure: nil, signature: nil, companion: nil,
            readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil,
            task: ModelTask(type: .textLLM, useCases: [], source: "test", confidence: "known"))
        return LibraryModel(item: item, displayName: displayName, readiness: .ready)
    }

    static func server(runtime: String = "mlx_lm") -> ServerInfo {
        ServerInfo(path: "/Models/chat", runtime: runtime, port: 8085, pid: 51, state: "running",
                   startedAt: "2026-11-10T12:00:00Z", receipt: "/state/.mlx-agent-receipts/serve/8085.json",
                   receiptsDirectory: "/state", processStartedAt: "Tue Nov 10 07:00:00 2026")
    }
    struct Fixture {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/use-workspace-\(UUID())")
        var url: URL { folder.appendingPathComponent("sessions.json") }
        var inputRoot: URL { folder.appendingPathComponent("inputs") }
        var store: UseSessionStore { UseSessionStore(url: url) }
        var images: UseImageStore { UseImageStore(root: inputRoot) }
        func remove() { try? FileManager.default.removeItem(at: folder) }
        @MainActor func coordinator(_ recorder: Recorder) -> UseWorkspaceCoordinator {
            UseWorkspaceCoordinator(store: store, images: images, client: UseChatClient(
                prepare: { try await recorder.prepare($0) }, assertCurrent: { try await recorder.check($0) },
                stream: { server, messages, settings, _, update in try await recorder.stream(server, messages, settings, update) }))
        }
    }
    actor Recorder {
        let store: UseSessionStore
        let started: XCTestExpectation?
        var requests: [[[String: JSONValue]]] = []
        var hold = false
        var prepareError = false
        var drift = false
        var finish: String? = "stop"
        init(store: UseSessionStore, started: XCTestExpectation? = nil) { self.store = store; self.started = started }
        func setPrepareError(_ value: Bool) { prepareError = value }
        func setDrift(_ value: Bool) { drift = value }
        func setHold(_ value: Bool) { hold = value }
        func setFinish(_ value: String?) { finish = value }
        func prepare(_ server: ServerInfo) throws -> String? {
            if prepareError { throw ProbeHTTPError.httpStatus(401) }
            return "fixture-key"
        }
        func check(_ server: ServerInfo) throws { if drift { throw UseSessionError.changed } }
        func stream(_ server: ServerInfo, _ messages: [[String: JSONValue]], _ settings: UseRequestDefaults,
                    _ update: UseStreamUpdate) async throws -> ProbeSample {
            let selectedID = try await store.selectedID()
            let id = try XCTUnwrap(selectedID)
            let pending = try await store.record(id: id)
            XCTAssertEqual(pending?.turns.last?.state, .sending)
            XCTAssertEqual(pending?.wasSending, true)
            requests.append(messages)
            try await update("A saved answer", "")
            if requests.count == 1 { started?.fulfill() }
            if hold { try await Task.sleep(for: .seconds(30)) }
            return ProbeSample(text: "A saved answer", completionTokens: 3, timeToFirstTokenSeconds: 0.1,
                               durationSeconds: 0.2, metricsEstimated: false, finishReason: finish)
        }
    }

    // MARK: Chat server role choice

    @MainActor
    private func roleHost() async throws -> (AppHost, LibraryModel) {
        let taken = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/Alder", role: .general)
        let app = try await ServingWorld.host(populated: false, initialSlots: [taken])
        let model = try XCTUnwrap(app.library.snapshot?.models.first { $0.item.path == ServingWorld.selectedModel })
        return (app, model)
    }

    @MainActor
    func testUnservedModelChoosesRoleInsteadOfNextPort() async throws {
        let (app, model) = try await roleHost()
        guard case .chooseRole(let chosen) = UseChatServerSetup.review(model: model, appHost: app) else {
            return XCTFail("An unserved model must ask for a chat role")
        }
        XCTAssertEqual(chosen.item.path, model.item.path)
        let choices = UseChatServerSetup.roleChoices(for: model, appHost: app)
        XCTAssertEqual(choices.map(\.role), ServingRole.allCases.filter { $0.isChat && $0 != .vision })
        XCTAssertFalse(choices.contains { $0.role == .vision }, "A text-only model has no vision choice")
        XCTAssertEqual(choices.first { $0.role == .general }?.replacesName, "Alder")
        XCTAssertNil(choices.first { $0.role == .coding }?.replacesName)
    }

    @MainActor
    func testFreeChatRoleReviewsOnItsPort() async throws {
        let (app, model) = try await roleHost()
        guard case .review(let review) = UseChatServerSetup.review(model: model, role: .coding, appHost: app) else {
            return XCTFail("A free role should review an add")
        }
        XCTAssertEqual(review.role, .coding)
        XCTAssertEqual(review.port, ServingRole.coding.defaultPort)
        XCTAssertNil(review.slot)
        XCTAssertTrue(review.loadOnRequest)
    }

    @MainActor
    func testTakenChatRoleReviewsSwapOfThatSlot() async throws {
        let (app, model) = try await roleHost()
        guard case .review(let review) = UseChatServerSetup.review(model: model, role: .general, appHost: app) else {
            return XCTFail("A taken role should review a swap")
        }
        XCTAssertEqual(review.slot?.role, .general)
        XCTAssertEqual(review.slot?.modelPath, "/models/Alder")
        XCTAssertEqual(review.swapTo?.item.path, model.item.path)
        XCTAssertEqual(review.port, 8766)
    }

    // MARK: - UseChatClient repo, symlinked receipts, and eager local servers

    func testUseChatClientSupportsRepoAndSymlinkedReceiptPaths() {
        let repoServer = ServerInfo(
            repo: "mlx-community/Qwen3-0.6B-4bit",
            path: nil,
            runtime: "mlx_lm",
            port: 8085,
            pid: 77,
            state: "running",
            startedAt: "2026-11-10T12:00:00Z",
            receipt: "/var/tmp/use-receipts/.mlx-agent-receipts/serve/8085.json",
            receiptsDirectory: "/private/var/tmp/use-receipts",
            processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        XCTAssertTrue(UseChatClient.supports(repoServer))
        XCTAssertTrue(UseChatClient.matches(repoServer, modelPath: "mlx-community/Qwen3-0.6B-4bit"))
        XCTAssertTrue(UseChatClient.matches(
            repoServer,
            modelPath: "/Users/tester/.cache/huggingface/hub/models--mlx-community--Qwen3-0.6B-4bit/snapshots/abc123"
        ))
        XCTAssertFalse(UseChatClient.matches(repoServer, modelPath: "/Models/unrelated"))

        let missingTarget = ServerInfo(
            repo: nil,
            path: nil,
            runtime: "mlx_lm",
            port: 8085,
            pid: 77,
            state: "running",
            startedAt: "2026-11-10T12:00:00Z",
            receipt: "/state/.mlx-agent-receipts/serve/8085.json",
            receiptsDirectory: "/state",
            processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        XCTAssertFalse(UseChatClient.supports(missingTarget))
        XCTAssertFalse(UseChatClient.matches(missingTarget, modelPath: "/Models/chat"))

        let wrongPortReceipt = ServerInfo(
            repo: nil,
            path: "/Models/chat",
            runtime: "mlx_lm",
            port: 8085,
            pid: 77,
            state: "running",
            startedAt: "2026-11-10T12:00:00Z",
            receipt: "/state/.mlx-agent-receipts/serve/8086.json",
            receiptsDirectory: "/state",
            processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        XCTAssertFalse(UseChatClient.supports(wrongPortReceipt))

        let symlinkedLocalServer = ServerInfo(
            repo: nil,
            path: "/var/tmp/use-local-model",
            runtime: "mlx_lm",
            port: 8085,
            pid: 77,
            state: "running",
            startedAt: "2026-11-10T12:00:00Z",
            receipt: "/state/.mlx-agent-receipts/serve/8085.json",
            receiptsDirectory: "/state",
            processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        XCTAssertTrue(UseChatClient.matches(symlinkedLocalServer, modelPath: "/private/var/tmp/use-local-model"))
    }

    func testLiveClientPreparesAndStreamsEagerLocalServerWithUnrelatedHFCacheModels() async throws {
        let port = 18081
        let server = ServerInfo(
            repo: nil,
            path: "/Models/local-qwen",
            runtime: "mlx_lm",
            port: port,
            pid: 101,
            state: "running",
            startedAt: "2026-11-10T12:00:00Z",
            receipt: "/state/.mlx-agent-receipts/serve/\(port).json",
            jit: false,
            receiptsDirectory: "/state",
            processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        let api = Self.serveStatusAPI(returning: server)
        let recordedModel = Box<String?>(nil)
        UseChatLiveHTTPStub.register(port: port) { request in
            if request.url?.path == "/v1/models" {
                let json = #"{"data":[{"id":"mlx-community/some-other-hf-cache-model"}]}"#
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            let body = try UseChatLiveHTTPStub.jsonBody(from: request)
            recordedModel.value = body["model"] as? String
            let sse = #"data: {"choices":[{"delta":{"content":"Hi"}}]}"# + "\n\n"
                + #"data: {"choices":[{"delta":{"content":" there"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, Data(sse.utf8))
        }
        defer { UseChatLiveHTTPStub.unregister(port: port) }

        let client = Self.liveClient(api: api)
        let token = try await client.prepare(server)
        XCTAssertNil(token)

        let updates = Updates()
        let sample = try await client.stream(
            server,
            [["role": .string("user"), "content": .string("Hello")]],
            UseRequestDefaults(),
            token
        ) { text, _ in await updates.append(text) }

        XCTAssertEqual(recordedModel.value, "/Models/local-qwen")
        XCTAssertEqual(sample.text, "Hi there")
        XCTAssertEqual(sample.finishReason, "stop")
    }

    func testLiveClientPreparesAndStreamsRepoServerWithoutLocalPath() async throws {
        let port = 18082
        let server = ServerInfo(
            repo: "mlx-community/Qwen3-0.6B-4bit",
            path: nil,
            runtime: "mlx_lm",
            port: port,
            pid: 102,
            state: "running",
            startedAt: "2026-11-10T12:00:00Z",
            receipt: "/state/.mlx-agent-receipts/serve/\(port).json",
            jit: false,
            receiptsDirectory: "/state",
            processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        let api = Self.serveStatusAPI(returning: server)
        let recordedModel = Box<String?>(nil)
        UseChatLiveHTTPStub.register(port: port) { request in
            if request.url?.path == "/v1/models" {
                let json = #"{"data":[{"id":"mlx-community/Qwen3-0.6B-4bit"}]}"#
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            let body = try UseChatLiveHTTPStub.jsonBody(from: request)
            recordedModel.value = body["model"] as? String
            let sse = #"data: {"choices":[{"delta":{"content":"Repo ok"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!, Data(sse.utf8))
        }
        defer { UseChatLiveHTTPStub.unregister(port: port) }

        let client = Self.liveClient(api: api)
        let token = try await client.prepare(server)
        XCTAssertNil(token)

        let sample = try await client.stream(
            server,
            [["role": .string("user"), "content": .string("Ping")]],
            UseRequestDefaults(),
            token
        ) { _, _ in }

        XCTAssertEqual(recordedModel.value, "mlx-community/Qwen3-0.6B-4bit")
        XCTAssertEqual(sample.text, "Repo ok")
    }

    func testLiveClientPrepareStillRequiresIdentityMatchForRepoAndJITServers() async throws {
        let port = 18083
        let jitServer = ServerInfo(
            repo: nil,
            path: "/Models/jit-model",
            runtime: "mlx_lm",
            port: port,
            pid: 103,
            state: "running",
            startedAt: "2026-11-10T12:00:00Z",
            receipt: "/state/.mlx-agent-receipts/serve/\(port).json",
            jit: true,
            receiptsDirectory: "/state",
            processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        let api = Self.serveStatusAPI(returning: jitServer)
        UseChatLiveHTTPStub.register(port: port) { request in
            let json = #"{"data":[{"id":"mlx-community/different-model"}]}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        defer { UseChatLiveHTTPStub.unregister(port: port) }

        let client = Self.liveClient(api: api)
        do {
            _ = try await client.prepare(jitServer)
            XCTFail("Expected JIT server missing its model identity from /v1/models to throw UseSessionError.changed")
        } catch UseSessionError.changed {}
    }

    private static func liveClient(api: WorkbenchAPI) -> UseChatClient {
        let makeSession: @Sendable () -> URLSession = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [UseChatLiveHTTPStub.self]
            return URLSession(configuration: configuration)
        }
        return UseChatClient.live(
            api: api,
            httpClient: HostHTTPClient(session: makeSession()),
            sessionFactory: makeSession
        )
    }

    private static func serveStatusAPI(returning server: ServerInfo) -> WorkbenchAPI {
        WorkbenchAPI(cli: CLIProcess(), agentPath: "/fixture", command: { _, _, _, _ in
            var row: [String: Any] = [:]
            if let repo = server.repo { row["repo"] = repo }
            if let path = server.path { row["path"] = path }
            if let runtime = server.runtime { row["runtime"] = runtime }
            if let port = server.port { row["port"] = port }
            if let pid = server.pid { row["pid"] = pid }
            if let state = server.state { row["state"] = state }
            if let startedAt = server.startedAt { row["started_at"] = startedAt }
            if let receipt = server.receipt { row["receipt"] = receipt }
            if let jit = server.jit { row["jit"] = jit }
            if let receiptsDirectory = server.receiptsDirectory { row["receipts_dir"] = receiptsDirectory }
            if let processStartedAt = server.processStartedAt { row["process_started_at"] = processStartedAt }
            if let apiKeySHA256 = server.apiKeySHA256 { row["api_key_sha256"] = apiKeySHA256 }
            return ["servers": [row]]
        })
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T
        init(_ value: T) { storage = value }
        var value: T {
            get { lock.lock(); defer { lock.unlock() }; return storage }
            set { lock.lock(); defer { lock.unlock() }; storage = newValue }
        }
    }

    func testFirstVisitGivesTheModelChooserTheEntireContentWidth() {
        for width: CGFloat in [500, 1200, 2000] {
            let initial = UseWorkspaceLayout.columns(forWidth: width, mode: nil, hasSessions: false)
            XCTAssertFalse(initial.showHistory)
            XCTAssertFalse(initial.showHistoryButton)
            XCTAssertFalse(initial.showContext)
        }
    }

    func testWideUseWorkspaceKeepsHistoryVisibleEvenInChatMode() {
        let compact = UseWorkspaceLayout.columns(forWidth: WorkbenchSize.Use.historyBreakpoint - 1, mode: .chat)
        XCTAssertFalse(compact.showHistory)
        XCTAssertFalse(compact.showContext)
        XCTAssertTrue(compact.showHistoryButton)

        let mediumWide = UseWorkspaceLayout.columns(forWidth: WorkbenchSize.Use.historyBreakpoint, mode: .chat)
        XCTAssertTrue(mediumWide.showHistory)
        XCTAssertFalse(mediumWide.showContext)
        XCTAssertFalse(mediumWide.showHistoryButton)

        let roomyWide = UseWorkspaceLayout.columns(forWidth: WorkbenchSize.Use.historyBreakpoint + 280, mode: .chat)
        XCTAssertTrue(roomyWide.showHistory)
        XCTAssertTrue(roomyWide.showContext)
        XCTAssertFalse(roomyWide.showHistoryButton)

        let roomyTasks = UseWorkspaceLayout.columns(forWidth: WorkbenchSize.Use.historyBreakpoint + 280, mode: .tasks)
        XCTAssertTrue(roomyTasks.showHistory)
        XCTAssertFalse(roomyTasks.showContext)
        XCTAssertFalse(roomyTasks.showHistoryButton)
    }

    @MainActor
    func testInlineDirectReviewStartsWithoutSheetOnlyWhenSavedVerifiedAndFit() async throws {
        let (app, model) = try await roleHost()
        if case .ready = UseChatServerSetup.inlineDirectReview(model: model, appHost: app) {
            return XCTFail("An unserved model requiring role choice must open the confirmation sheet")
        }

        let store = VerificationStore(fileURL: WorkbenchStatePaths.hostedTestRoot.appendingPathComponent("use-inline-verify-\(UUID().uuidString).json"))
        try store.upsert(VerificationReport(
            id: UUID(),
            modelPath: ServingWorld.selectedModel,
            modelSignature: "weights-Dune",
            workflowRecordID: nil,
            suiteVersion: CanarySuite.version,
            canaries: [],
            tokensPerSecond: nil,
            timeToFirstTokenSeconds: nil,
            metricsEstimated: false,
            startedAt: Date(),
            finishedAt: Date(),
            outcome: .passed
        ))
        let probe = ServeProbe(
            lifecycle: ServeLifecycle(preview: { _, _ in "hash" }, start: { _, _, _ in }, stop: { _ in }),
            prober: OpenAIEndpointProber(),
            readyPollIntervalNanoseconds: 1_000_000,
            pickPort: { 9999 }
        )
        let verification = VerificationCoordinator(probe: probe, store: store)
        await verification.waitForHistory()

        let slot = EndpointSlot(enabled: false, port: 8768, modelPath: ServingWorld.selectedModel, role: .coding)
        let resources = SystemResourceMonitor(probe: {
            MemorySnapshot(totalBytes: 32_000_000_000, availableBytes: 24_000_000_000)
        })
        let verifiedHost = try await ServingWorld.host(populated: false, verification: verification, initialSlots: [slot],
                                                       resources: resources)
        let savedModel = try XCTUnwrap(verifiedHost.library.snapshot?.models.first { $0.item.path == ServingWorld.selectedModel })
        if case .ready = UseChatServerSetup.inlineDirectReview(model: savedModel, appHost: verifiedHost) {
            return XCTFail("Without a live memory reading, Start & Chat must open the review sheet")
        }
        await resources.refreshMemory()
        guard case .ready(let review) = UseChatServerSetup.inlineDirectReview(model: savedModel, appHost: verifiedHost) else {
            return XCTFail("A single verified stopped slot fitting in memory should be ready for one-click Start & Chat")
        }
        XCTAssertEqual(review.port, 8768)
        XCTAssertEqual(review.slot?.id, slot.id)
    }

}

private final class UseChatHTTPFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-inference-key")
            var bytes = request.httpBody
            if bytes == nil, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var body = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }; body.append(contentsOf: buffer.prefix(count))
                }
                bytes = body
            }
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(bytes)) as? [String: Any])
            let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
            XCTAssertEqual(messages.compactMap { $0["role"] as? String }, ["user", "assistant", "user"])
            XCTAssertEqual(messages[1]["content"] as? String, "Saved")
            XCTAssertEqual(object["max_tokens"] as? Int, 512)
            XCTAssertEqual(object["temperature"] as? Double, 0.2)
            XCTAssertNil(object["previous_response_id"])
            XCTAssertNil(object["tools"])
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = #"data: {"choices":[{"delta":{"content":"Hello"}}]}"# + "\n\n"
                + #"data: {"choices":[{"delta":{"content":" there"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private final class UseChatLiveHTTPStub: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private static var handlers: [Int: Handler] = [:]

    static func register(port: Int, handler: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        handlers[port] = handler
    }

    static func unregister(port: Int) {
        lock.lock(); defer { lock.unlock() }
        handlers.removeValue(forKey: port)
    }

    static func jsonBody(from request: URLRequest) throws -> [String: Any] {
        var bytes = request.httpBody
        if bytes == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var body = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
            bytes = body
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(bytes)) as? [String: Any])
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let port = request.url?.port ?? 0
            let handler: Handler? = Self.lock.withLock { Self.handlers[port] }
            let resolved = try XCTUnwrap(handler, "No stub handler registered for port \(port)")
            let (response, data) = try resolved(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

extension UseWorkspaceTests {
    func testLocalReplyContractDistinguishesIncompleteMissingInvalidAndUnsupported() {
        var turn = UseTurn(prompt: "Record", images: [], endpoint: Self.server(), settings: UseRequestDefaults())
        let fields: [ReplyContract.Field] = [.init(key: "ok", type: "boolean"), .init(key: "count", type: "number")]
        turn.answer = #"{"ok":true,"count":1,"extra":[]}"#
        turn.state = .limited
        XCTAssertEqual(ReplyContract.check(turn, fields: fields), .incomplete)
        turn.state = .complete
        XCTAssertEqual(ReplyContract.check(turn, fields: fields), .valid)
        turn.answer = #"{"ok":1}"#
        guard case .invalid(let issues) = ReplyContract.check(turn, fields: fields) else { return XCTFail() }
        XCTAssertEqual(issues.count, 2)
        XCTAssertTrue(issues.last?.contains(#"$["count"]"#) == true)
        turn.answer = "bad"
        guard case .invalid = ReplyContract.check(turn, fields: fields) else { return XCTFail() }
        guard case .unsupported = ReplyContract.check(turn, fields: [.init(key: "price", type: "currency")]) else { return XCTFail() }
        guard case .unsupported = ReplyContract.check(turn, fields: fields + fields) else { return XCTFail() }
    }
}

extension UseWorkspaceTests {
    @MainActor
    func testSourceChecksDriftBeforeSendingAndKeepsOneTurnAfterRestart() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        let server = Self.server()
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: server)
        let id = try XCTUnwrap(coordinator.selected?.id)
        let url = fixture.folder.appendingPathComponent("notes.md")
        let bytes = Data("Hidden\r\nCafé 🌿\r\nAlso hidden".utf8)
        try bytes.write(to: url)
        let document = try await LocalTextDocument.open(url)
        let source = try document.select(first: 2, last: 2, server: server)
        XCTAssertEqual(source.startByte, 8)
        XCTAssertEqual(source.text, "Café 🌿\r\n")
        XCTAssertEqual(Data(bytes[source.startByte..<source.endByte]), Data(source.text.utf8))
        coordinator.updateDraft("Explain")
        try await coordinator.setSource(source, sessionID: id)
        XCTAssertNil(coordinator.selected?.summary.draftSource)
        try Data("Edited\r\nCafé 🌿\r\nAlso hidden".utf8).write(to: url)
        let restored = fixture.coordinator(recorder)
        await restored.load()
        XCTAssertEqual(restored.selected?.draftSource, source)
        let blocked = try XCTUnwrap(restored.send())
        await blocked.value
        XCTAssertTrue(restored.error?.contains("changed") == true)
        XCTAssertEqual(restored.selected?.draftSource, source)
        let count = await recorder.requests.count
        XCTAssertEqual(count, 0)
        try bytes.write(to: url)
        let first = try XCTUnwrap(restored.send())
        await first.value
        XCTAssertNil(restored.selected?.draftSource)
        XCTAssertEqual(restored.selected?.turns.first?.source, source)
        restored.updateDraft("Continue")
        let second = try XCTUnwrap(restored.send())
        await second.value
        let requests = await recorder.requests
        XCTAssertEqual(requests.first?.last?["content"], .string("Explain\n\n" + source.context))
        XCTAssertEqual(requests.last?.first?["content"], .string("Explain"))
        let json = fixture.folder.appendingPathComponent("export.json")
        try await restored.export(to: json, json: true)
        let exported = try JSONDecoder().decode(UseSession.self, from: Data(contentsOf: json))
        XCTAssertNil(exported.turns.first?.source?.path)
        XCTAssertEqual(exported.turns.first?.source?.text, source.text)
        try FileManager.default.removeItem(at: url)
        let offline = fixture.coordinator(recorder)
        await offline.load()
        XCTAssertEqual(offline.selected?.turns.first?.source, source)
        do { try await source.check(server: server); XCTFail("Missing file accepted") } catch LocalTextError.changed {}
    }

    func testSourceRejectsCrossServerReuseSymlinksExcessAndCancellation() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        let url = fixture.folder.appendingPathComponent("notes.txt")
        try Data(("ok\n" + String(repeating: "x", count: 8193)).utf8).write(to: url)
        let document = try await LocalTextDocument.open(url)
        XCTAssertThrowsError(try document.select(first: 1, last: 2, server: Self.server()))
        XCTAssertThrowsError(try document.select(first: 2, last: 1, server: Self.server()))
        let source = try document.select(first: 1, last: 1, server: Self.server())
        do {
            try await source.check(server: Self.server(runtime: "different"))
            XCTFail("Reused approval with a different runtime")
        } catch LocalTextError.destination {}
        let link = fixture.folder.appendingPathComponent("other.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        do { _ = try await LocalTextDocument.open(link); XCTFail("Followed link") } catch LocalTextError.invalid {}
        try Data(repeating: 65, count: LocalTextDocument.limit + 1).write(to: url)
        do { _ = try await LocalTextDocument.open(url); XCTFail("Unbounded file") } catch LocalTextError.oversized {}
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await LocalTextDocument.open(url)
        }
        do { _ = try await cancelled.value; XCTFail("Read after cancellation") } catch is CancellationError {}
    }
}

extension UseWorkspaceTests {
    @MainActor
    func testRetryRequiresOriginalSourceAndPreservesTheNewDraft() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let started = expectation(description: "First request started")
        let recorder = Recorder(store: fixture.store, started: started)
        await recorder.setHold(true)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        let id = try XCTUnwrap(coordinator.selected?.id)
        let url = fixture.folder.appendingPathComponent("notes.txt")
        try Data("First line".utf8).write(to: url)
        let doc = try await LocalTextDocument.open(url)
        let source = try doc.select(first: 1, last: 1, server: Self.server())
        do { try await coordinator.setSource(source, sessionID: UUID()); XCTFail("Changed session") }
        catch LocalTextError.destination {}
        try await coordinator.setSource(source, sessionID: id)
        try await coordinator.setSource(nil, sessionID: id)
        XCTAssertNil(coordinator.selected?.draftSource)
        try await coordinator.setSource(source, sessionID: id)
        coordinator.updateDraft("Describe")
        let first = try XCTUnwrap(coordinator.send())
        await fulfillment(of: [started], timeout: 5)
        coordinator.stop()
        await first.value
        await recorder.setHold(false)
        coordinator.updateDraft("A different message")
        try Data("Changed".utf8).write(to: url)
        let retry = try XCTUnwrap(coordinator.retryLastTurn())
        await retry.value
        let count = await recorder.requests.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(coordinator.selected?.turns.count, 1)
        XCTAssertEqual(coordinator.selected?.draft, "A different message")
        XCTAssertNil(coordinator.selected?.draftSource)
        XCTAssertTrue(coordinator.error?.contains("changed") == true)
    }
}

extension UseWorkspaceTests {
    @MainActor
    func testEditingAfterDispatchDoesNotInvalidateTheRecordedAnswer() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let url = fixture.folder.appendingPathComponent("request.txt")
        let coordinator = UseWorkspaceCoordinator(store: fixture.store, images: fixture.images, client: UseChatClient(
            prepare: { try await recorder.prepare($0) }, assertCurrent: { try await recorder.check($0) },
            stream: { server, messages, settings, _, update in
                let sample = try await recorder.stream(server, messages, settings, update)
                try Data("Edited while waiting".utf8).write(to: url)
                return sample
            }))
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        try Data("Selected before sending".utf8).write(to: url)
        let doc = try await LocalTextDocument.open(url)
        let source = try doc.select(first: 1, last: 1, server: Self.server())
        try await coordinator.setSource(source, sessionID: XCTUnwrap(coordinator.selected?.id))
        coordinator.updateDraft("Summarize")
        let sent = try XCTUnwrap(coordinator.send())
        await sent.value
        let turn = try XCTUnwrap(coordinator.selected?.turns.last)
        XCTAssertEqual(turn.state, .complete)
        XCTAssertEqual(turn.source?.text, "Selected before sending")
        XCTAssertEqual(turn.answer, "A saved answer")
    }
}

extension UseWorkspaceTests {
    func testStrictReplyChecksTheSameFieldsItRequests() throws {
        let schema = try ReplySchema("title: string\nscore: number\ncount: integer\nready: boolean")
        XCTAssertEqual(try ReplySchema(schema.definition), schema)
        XCTAssertThrowsError(try ReplySchema("name: string\nname: boolean"))
        XCTAssertThrowsError(try ReplySchema(" items: array"))
        let envelope = try XCTUnwrap(try schema.responseFormat()["json_schema"] as? [String: Any])
        XCTAssertEqual(envelope["strict"] as? Bool, true)
        let object = try XCTUnwrap(envelope["schema"] as? [String: Any])
        XCTAssertEqual(object["required"] as? [String], ["count", "ready", "score", "title"])
        XCTAssertEqual(object["additionalProperties"] as? Bool, false)
        let valid = #"{"title":"A","score":0.25,"count":3,"ready":true}"#
        XCTAssertTrue(schema.accepts(valid))
        XCTAssertTrue(schema.accepts(#"{"title":"\"count\": 3.1","score":0.25,"c\u006funt":1.2e1,"ready":true}"#))
        XCTAssertTrue(schema.accepts(valid.replacingOccurrences(of: "3", with: "9007199254740993")))
        let longTitle = String(repeating: "🧪", count: 200_000)
        XCTAssertTrue(schema.accepts(valid.replacingOccurrences(of: "\"A\"", with: "\"\(longTitle)\"")))
        for wrong in [valid.replacingOccurrences(of: "true", with: "1"),
                      valid.replacingOccurrences(of: "0.25", with: "false"),
                      valid.replacingOccurrences(of: "3", with: "3.1"),
                      valid.replacingOccurrences(of: "3", with: "9007199254740993.5"),
                      valid.replacingOccurrences(of: "3", with: "1e-200"),
                      valid.replacingOccurrences(of: #""count":3"#, with: #""count":3,"count":4"#),
                      valid.replacingOccurrences(of: "}", with: ",}"),
                      valid.replacingOccurrences(of: "}", with: ",\"extra\":1}"),
                      "~~~\(valid)~~~", "{}"] {
            XCTAssertFalse(schema.accepts(wrong))
        }
    }

    @MainActor
    func testIgnoredSchemaIsRecordedAsFailureAndExcludedFromHistory() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        try await coordinator.create(modelPath: "/Models/chat", modelName: "Local chat", mode: .chat, endpoint: Self.server())
        let schema = try ReplySchema("status: string")
        try await coordinator.setSettings(UseRequestDefaults(schema: schema), saveDefaults: false)
        coordinator.updateDraft("Status")
        let first = try XCTUnwrap(coordinator.send()); await first.value
        XCTAssertEqual(coordinator.selected?.turns.last?.state, .failed)
        XCTAssertEqual(coordinator.selected?.turns.last?.settings.schema, schema)
        XCTAssertEqual(coordinator.selected?.turns.last?.notice, ReplySchema.Issue.mismatch.localizedDescription)
        let restored = fixture.coordinator(recorder)
        await restored.load()
        XCTAssertEqual(restored.selected?.settings.schema, schema)
        try await restored.setSettings(UseRequestDefaults(), saveDefaults: false)
        restored.updateDraft("Second question")
        let next = try XCTUnwrap(restored.send()); await next.value
        let requests = await recorder.requests
        XCTAssertEqual(requests.last?.count, 1)
        XCTAssertEqual(requests.last?.first?["content"], .string("Second question"))
    }

    @MainActor
    func testQuickChatUsesReadinessOnlyForTheInitialDestination() {
        for status in [OnDeviceChat.Availability.olderSystem, .unsupported, .disabled, .preparing, .unavailable] {
            let chat = QuickChatSession()
            chat.updateAvailability(status)
            XCTAssertEqual(chat.destination, .server)
            chat.select(.device)
            chat.prompt = "Private draft"
            XCTAssertNil(chat.submit())
            chat.updateAvailability(.ready)
            XCTAssertTrue(chat.canSend)
            chat.updateAvailability(status)
            XCTAssertEqual(chat.destination, .device)
            XCTAssertFalse(chat.canSend)
            XCTAssertEqual(chat.prompt, "Private draft")
            chat.select(.server)
            chat.updateAvailability(.ready)
            XCTAssertEqual(chat.destination, .server)
            XCTAssertFalse(chat.busy)
        }
    }

    @MainActor
    func testQuickChatKeepsDraftsSeparateAndRequiresServerModelSelection() async throws {
        let chat = QuickChatSession()
        chat.updateAvailability(.ready)
        XCTAssertEqual(chat.destination, .device)
        chat.prompt = "On-device question"
        XCTAssertTrue(chat.canSend)
        XCTAssertNil(chat.submit(checkOnly: true))
        chat.select(.server)
        XCTAssertEqual(chat.prompt, "")
        chat.prompt = "Server question"
        chat.address = "https://example.invalid"
        chat.structured = true
        chat.definition = "value: integer"
        XCTAssertNil(chat.submit())
        let check = try XCTUnwrap(chat.submit(checkOnly: true))
        await check.value
        XCTAssertNotNil(chat.issue)
        chat.select(.device)
        XCTAssertNil(chat.issue)
        XCTAssertEqual(chat.prompt, "On-device question")
        XCTAssertTrue(chat.canSend)
        chat.select(.server)
        XCTAssertEqual(chat.prompt, "Server question")
        XCTAssertTrue(chat.structured)
        XCTAssertEqual(chat.definition, "value: integer")
        XCTAssertFalse(chat.canSend)
    }

    @MainActor
    func testQuickChatStopDiscardsPendingWorkBeforeItCanSend() async throws {
        let chat = QuickChatSession()
        chat.updateAvailability(.ready)
        chat.prompt = "Draft"
        let attempt = try XCTUnwrap(chat.submit())
        XCTAssertNil(chat.submit())
        chat.select(.server)
        XCTAssertEqual(chat.destination, .device)
        chat.stop()
        chat.select(.server)
        await attempt.value
        XCTAssertFalse(chat.busy)
        XCTAssertTrue(attempt.isCancelled)
        XCTAssertNil(chat.issue)
        XCTAssertTrue(chat.reply.isEmpty)
        XCTAssertTrue(chat.prompt.isEmpty)
    }

    func testQuickChatChecksUTF8SizeBeforeModelAccess() async {
        XCTAssertThrowsError(try LocalChat.validatePrompt("  \n"))
        let limit = String(repeating: "é", count: 4096)
        XCTAssertNoThrow(try LocalChat.validatePrompt(limit))
        do {
            _ = try await OnDeviceChat.reply(to: limit + "!") { _ in XCTFail("Unexpected reply") }
            XCTFail("Expected an input error")
        } catch LocalChat.Issue.prompt {
            // The same input limit applies before any on-device or server request.
        } catch {
            XCTFail("Expected a prompt error, got \(error)")
        }
    }

    func testQuickChatLimitsInventoryToUnambiguousModelIDsAndRequiresCompleteResponses() throws {
        XCTAssertThrowsError(try LocalChat(address: "https://example.invalid/v1"))
        XCTAssertThrowsError(try LocalChat(address: "http://user@localhost/v1"))
        XCTAssertThrowsError(try LocalChat(address: "http://localhost/v1/other"))
        XCTAssertThrowsError(try LocalChat.modelIDs(Data(#"{"data":[{"id":"a"},{"id":"a"}]}"#.utf8)))
        XCTAssertEqual(try LocalChat.modelIDs(Data(#"{"data":[{"id":"first"},{"id":"second"}]}"#.utf8)), ["first", "second"])
        let complete = #"{"choices":[{"message":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#
        XCTAssertEqual(try LocalChat.answer(Data(complete.utf8), schema: nil), "OK")
        XCTAssertThrowsError(try LocalChat.answer(Data(complete.utf8), schema: ReplySchema("answer: string")))
        let limited = complete.replacingOccurrences(of: "stop", with: "length")
        XCTAssertThrowsError(try LocalChat.answer(Data(limited.utf8), schema: nil))
    }

    func testPDFExcerptTracksOriginalPagesAndRejectsChangesAnywhereInTheFile() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        let url = fixture.folder.appendingPathComponent("notes.pdf")
        func write(_ pages: [String]) throws {
            var rect = CGRect(x: 0, y: 0, width: 300, height: 200)
            let data = NSMutableData()
            let context = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(data: data)), mediaBox: &rect, nil))
            for page in pages {
                context.beginPDFPage(nil)
                context.textPosition = CGPoint(x: 10, y: 100)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: page))
                CTLineDraw(line, context)
                context.endPDFPage()
            }
            context.closePDF()
            try (data as Data).write(to: url, options: .atomic)
        }
        try write(["Private", "", "Selected text"])
        let document = try await LocalTextDocument.open(url)
        let source = try document.select(first: 2, last: 2, server: Self.server())
        XCTAssertTrue(source.location.contains("page 3"))
        XCTAssertTrue(source.context.contains("Selected text"))
        XCTAssertFalse(source.context.contains("Private"))
        try await source.check(server: Self.server())
        try write(["Changed", "", "Selected text"])
        do {
            try await source.check(server: Self.server())
            XCTFail("A change outside the selection must still require review")
        } catch LocalTextError.changed {}
        try write([""])
        do {
            _ = try await LocalTextDocument.open(url)
            XCTFail("A PDF with no text must not create an excerpt")
        } catch LocalTextError.pdf {}
    }

    @MainActor
    func testSwitchModelPreservesDraftOnEmptySessionAndAllowsHighTokenLimit() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let recorder = Recorder(store: fixture.store)
        let coordinator = fixture.coordinator(recorder)
        let first = LibraryModel(item: ModelItem(path: "/Models/first", name: "First", bytes: 1, modifiedAt: nil, shard: nil,
            modelKey: "first", architecture: "llama", quantization: "4bit", parameters: "7B", structure: nil, signature: "s1",
            companion: nil, readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil,
            task: ModelTask(type: .textLLM, useCases: ["general_chat"], source: "scan", confidence: "reported")), readiness: .ready)
        let second = LibraryModel(item: ModelItem(path: "/Models/second", name: "Second", bytes: 1, modifiedAt: nil, shard: nil,
            modelKey: "second", architecture: "llama", quantization: "4bit", parameters: "8B", structure: nil, signature: "s2",
            companion: nil, readable: true, status: "ready", outputs: [], tensorCount: nil, error: nil,
            task: ModelTask(type: .textLLM, useCases: ["general_chat"], source: "scan", confidence: "reported")), readiness: .ready)

        let secondEndpoint = ServerInfo(
            path: second.item.path, runtime: "mlx_lm", port: 8086, pid: 52, state: "running",
            startedAt: "2026-11-10T12:00:00Z", receipt: "/state/.mlx-agent-receipts/serve/8086.json",
            receiptsDirectory: "/state", processStartedAt: "Tue Nov 10 07:00:00 2026"
        )
        try await coordinator.create(modelPath: first.item.path, modelName: first.displayName, mode: .chat, endpoint: nil)
        coordinator.updateDraft("Keep my unsent prompt")
        try await coordinator.switchModel(to: second, mode: .chat, endpoint: secondEndpoint)

        XCTAssertEqual(coordinator.selected?.modelPath, second.item.path)
        XCTAssertEqual(coordinator.selected?.draft, "Keep my unsent prompt")
        XCTAssertEqual(coordinator.composer.text, "Keep my unsent prompt")
        XCTAssertNoThrow(try UseRequestDefaults(maximumTokens: 1_048_576).validate())
        XCTAssertThrowsError(try UseRequestDefaults(maximumTokens: 1_048_577).validate())
    }

    func testResolveWidthsConservesAvailableWidthAndProtectsMainPaneMinimum() {
        for width: CGFloat in [800, 900, 1050, 1180, 1440] {
            let cols = UseWorkspaceLayout.columns(forWidth: width, mode: .chat, hasSessions: true)
            let resolved = UseWorkspaceLayout.resolveWidths(
                availableWidth: width,
                columns: cols,
                sidebarHidden: false,
                preferredHistory: 600,
                preferredContext: 600
            )
            XCTAssertEqual(
                resolved.history + resolved.main + resolved.context + resolved.dividerWidth,
                width,
                accuracy: 0.001,
                "Width \(width) must be conserved without overflow or clipping"
            )
            if cols.showHistory {
                XCTAssertGreaterThanOrEqual(resolved.history, WorkbenchSize.Use.historyMinWidth)
                XCTAssertLessThanOrEqual(resolved.history, resolved.maxHistory)
                XCTAssertGreaterThanOrEqual(resolved.main, WorkbenchSize.Use.taskComposerMinWidth)
            }
            if cols.showContext {
                XCTAssertGreaterThanOrEqual(resolved.context, WorkbenchSize.Use.contextMinWidth)
                XCTAssertLessThanOrEqual(resolved.context, resolved.maxContext)
                XCTAssertGreaterThanOrEqual(resolved.main, WorkbenchSize.Use.taskComposerMinWidth)
            }
            XCTAssertLessThanOrEqual(
                resolved.maxHistory + WorkbenchSize.Use.taskComposerMinWidth + resolved.context + resolved.dividerWidth,
                width + 0.001
            )
            XCTAssertLessThanOrEqual(
                resolved.history + WorkbenchSize.Use.taskComposerMinWidth + resolved.maxContext + resolved.dividerWidth,
                width + 0.001
            )

            let hidden = UseWorkspaceLayout.resolveWidths(
                availableWidth: width,
                columns: cols,
                sidebarHidden: true,
                preferredHistory: WorkbenchSize.Use.historyIdealWidth,
                preferredContext: WorkbenchSize.Use.contextIdealWidth
            )
            XCTAssertEqual(hidden.history, 0)
            XCTAssertEqual(hidden.maxHistory, 0)
            XCTAssertEqual(
                hidden.main + hidden.context + hidden.dividerWidth,
                width,
                accuracy: 0.001
            )
        }
    }

    func testRequestSettingsDraftParsesAllFieldsAndValidatesBounds() throws {
        var draft = UseRequestSettingsDraft()
        draft.limit = "1,048,576"
        draft.temperature = "1.15"
        draft.topP = "0.92"
        draft.topK = "40"
        draft.minP = "0.05"
        draft.repetitionPenalty = "1.1"
        draft.presencePenalty = "0.25"
        draft.frequencyPenalty = "-0.25"
        draft.seed = "42"
        draft.instructions = "Respond concisely."
        draft.structured = true
        draft.definition = "answer: string\ncount: integer"

        XCTAssertTrue(draft.hasAdvancedSampling)
        let built = try draft.build()
        XCTAssertEqual(built.maximumTokens, 1_048_576)
        XCTAssertEqual(built.temperature, 1.15)
        XCTAssertEqual(built.topP, 0.92)
        XCTAssertEqual(built.topK, 40)
        XCTAssertEqual(built.minP, 0.05)
        XCTAssertEqual(built.repetitionPenalty, 1.1)
        XCTAssertEqual(built.presencePenalty, 0.25)
        XCTAssertEqual(built.frequencyPenalty, -0.25)
        XCTAssertEqual(built.seed, 42)
        XCTAssertEqual(built.systemPrompt, "Respond concisely.")
        XCTAssertEqual(built.schema?.fields.count, 2)
        XCTAssertTrue(draft.matches(built))

        draft.limit = "2048"
        XCTAssertFalse(draft.matches(built))

        draft.clearAdvancedSampling()
        XCTAssertFalse(draft.hasAdvancedSampling)
        let cleared = try draft.build()
        XCTAssertNil(cleared.topP)
        XCTAssertNil(cleared.topK)
        XCTAssertNil(cleared.minP)
        XCTAssertNil(cleared.repetitionPenalty)
        XCTAssertNil(cleared.presencePenalty)
        XCTAssertNil(cleared.frequencyPenalty)
        XCTAssertNil(cleared.seed)

        var invalidLimit = UseRequestSettingsDraft()
        invalidLimit.limit = "1,048,577"
        XCTAssertThrowsError(try invalidLimit.build())

        var invalidSampling = UseRequestSettingsDraft()
        invalidSampling.topP = "abc"
        XCTAssertThrowsError(try invalidSampling.build())
    }
}
