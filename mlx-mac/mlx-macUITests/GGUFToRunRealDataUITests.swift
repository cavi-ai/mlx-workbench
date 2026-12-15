import XCTest
import AppKit

final class GGUFToRunRealDataUITests: XCTestCase {
    private struct ActivityRecordEvidence {
        let state: String
        let receipt: String
    }

    private struct ServerReceiptEvidence: Equatable {
        let receipt: String
        let repo: String
        let runtime: String
        let port: Int
        let pid: Int
        let processStart: String
        let alive: Bool
        let argvMatch: Bool

        var isLive: Bool { alive && argvMatch && !processStart.isEmpty }
    }

    private var app: XCUIApplication!
    private var evidenceDirectory: URL!
    private var observations: [String] = []
    private var runtimeValues: [String: String] = [:]
    private var runtimeManifest: [String: String] = [:]
    private var ownedServer: ServerReceiptEvidence?

    override func setUpWithError() throws {
        try NativeUITestEnvironment.requireIsolatedAquaSession()
        continueAfterFailure = false
        runtimeManifest = loadRuntimeManifest()

        let required = [
            "TASK6_EVIDENCE_DIR",
            "TASK6_SOURCE_PATH",
            "TASK6_MODEL_QUERY",
            "TASK6_AGENT_HOME",
            "TASK6_CONFIG_PATH",
        ]
        for key in required {
            guard let value = configuredValue(key) else {
                throw XCTSkip("Missing required real-data runtime value: \(key)")
            }
            runtimeValues[key] = value
        }

        evidenceDirectory = URL(fileURLWithPath: runtimeValues["TASK6_EVIDENCE_DIR"]!, isDirectory: true)
        try FileManager.default.createDirectory(at: evidenceDirectory, withIntermediateDirectories: true)

        launchConfiguredApp()

        addTeardownBlock { [weak self] in
            self?.stopServerIfNeeded()
        }
    }

    @MainActor
    func testRealGGUFToRunningMLXGoldenPath() async throws {
        let sourcePath = try XCTUnwrap(runtimeValues["TASK6_SOURCE_PATH"])
        let modelQuery = try XCTUnwrap(runtimeValues["TASK6_MODEL_QUERY"])
        let sourceDirectory = URL(fileURLWithPath: sourcePath).deletingLastPathComponent().standardizedFileURL.path

        let libraryButton = app.buttons["Library"]
        guard libraryButton.waitForExistence(timeout: 30) else {
            capture("00-launch-navigation-missing", note: "The launched app did not expose Library navigation.")
            XCTFail("Library navigation was not exposed by the launched native app.")
            return
        }
        libraryButton.click()
        XCTAssertTrue(app.staticTexts["Library"].waitForExistence(timeout: 20))

        let sourceName = URL(fileURLWithPath: sourcePath).lastPathComponent
        selectExactLibraryModel(sourcePath, query: modelQuery)
        XCTAssertTrue(app.buttons["Convert to MLX…"].waitForExistence(timeout: 20))
        capture("01-library-real-gguf-selected", note: "Library displayed the configured real GGUF and its evidence.")

        app.buttons["Convert to MLX…"].click()
        XCTAssertTrue(app.staticTexts["Convert"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Destination"].waitForExistence(timeout: 20))
        capture("02-prepare-workflow", note: "Prepare rendered the workflow state reached from the selected real GGUF.")
        let hasPrepareAction = app.buttons["Run existing"].exists
            || app.buttons["Preview conversion"].waitForExistence(timeout: 20)
        XCTAssertTrue(
            hasPrepareAction,
            "Prepare rendered neither Run existing nor conversion controls."
        )
        XCTAssertTrue(waitForVisibleTextContaining(sourceName, timeout: 20), "Prepare did not visibly preserve the selected source name.")

        let destination = app.staticTexts["prepare-destination-path"]
        XCTAssertTrue(destination.waitForExistence(timeout: 20))
        let destinationPath = destination.value as? String ?? destination.label
        XCTAssertTrue(destinationPath.hasPrefix("/"))
        XCTAssertNotEqual(destinationPath, sourcePath, "Prepare must not reuse the GGUF as the MLX destination.")
        XCTAssertEqual(URL(fileURLWithPath: destinationPath).deletingLastPathComponent().standardizedFileURL.path, sourceDirectory)
        record("source=\(sourcePath)")
        record("destination=\(destinationPath)")
        capture("02-prepare-same-directory-destination", note: "Prepare displayed source and coordinator-approved same-directory destination.")

        if app.buttons["Run existing"].exists {
            capture("03-existing-mlx-reuse", note: "Prepare selected an existing equivalent MLX model without conversion.")
            app.buttons["Run existing"].click()
        } else {
            let preview = app.buttons["Preview conversion"]
            XCTAssertTrue(preview.waitForExistence(timeout: 20))
            XCTAssertTrue(preview.isEnabled, "Conversion preview was unavailable for the selected real GGUF.")
            guard conversionSourceIsSafeToPreview(sourcePath) else { return }
            preview.click()
            XCTAssertTrue(waitForButtonEnabled("Confirm conversion", timeout: 90), "Preview hash did not enable confirmation.")
            XCTAssertEqual(destination.value as? String ?? destination.label, destinationPath)
            capture("03-conversion-preview-ready", note: "Conversion preview completed and hash-gated confirmation became enabled.")

            app.buttons["Confirm conversion"].click()

            openConversionActivity()
            let initialRecord = try XCTUnwrap(
                waitForActivityRecord(
                    sourcePath: sourcePath,
                    destinationPath: destinationPath,
                    acceptedStates: ["queued", "running", "completed", "verifying", "verified"],
                    timeout: 120
                ),
                "Activity did not display one receipt-backed record containing the selected source and destination."
            )
            XCTAssertNotEqual(initialRecord.receipt, "Not reported", "The selected Activity record had no persisted job receipt.")
            capture("05-activity-receipt", note: "Activity displayed the confirmed real-data conversion record and receipt state.")

            restartAndReconcile(
                sourcePath: sourcePath,
                destinationPath: destinationPath,
                receipt: initialRecord.receipt
            )
            waitForConversionCompletion(
                sourcePath: sourcePath,
                destinationPath: destinationPath,
                receipt: initialRecord.receipt,
                timeout: 2_400
            )
            capture("06-authoritative-conversion-completed", note: "Activity exposed completion after authoritative status and fresh Library discovery.")
            rescanLibraryAndRouteExactOutput(destinationPath)
        }

        let server = try startSelectedModel(destinationPath)
        try await requireReadyReply(from: server)
        capture("09-real-completion", note: "The converted model answered a chat request.")
        try stopOwnedServer(server)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourcePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(destinationPath)/config.json"))
        capture("10-server-stopped", note: "Serving stopped the test-owned server.")
    }

    /// Uses the existing ready model directly, without conversion or download.
    @MainActor
    func testRealMLXTrainingAndEvaluation() throws {
        let repo = try XCTUnwrap(configuredValue("TASK6_TRAINING_REPO"))
        let source = try XCTUnwrap(runtimeValues["TASK6_SOURCE_PATH"])
        let root = URL(fileURLWithPath: try XCTUnwrap(configuredValue("TASK6_TRAINING_ROOT")))
        let dataset = root.appendingPathComponent("dataset"), output = root.appendingPathComponent("adapter")
        let training = app.buttons["Training"].firstMatch
        XCTAssertTrue(training.waitForExistence(timeout: 30)); clickVisibleButton(training)
        let scroll = app.scrollViews.containing(.textField, identifier: "Base model repo id").firstMatch
        func reveal(_ element: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 20))
            for _ in 0..<12 {
                if scroll.frame.contains(element.frame) && element.isHittable { return }
                scroll.scroll(byDeltaX: 0, deltaY: element.frame.minY < scroll.frame.minY ? 300 : -300)
            }
            XCTAssertTrue(scroll.frame.contains(element.frame)); XCTAssertTrue(element.isHittable)
        }
        func replace(_ name: String, _ value: String) {
            let field = app.textFields[name]
            reveal(field); field.click(); app.typeKey("a", modifierFlags: .command); app.typeText(value)
        }
        replace("Base model repo id", repo)
        replace("Dataset path", dataset.path)
        replace("Iterations", "1")
        replace("Batch size", "1")
        replace("Output directory", output.path)
        let preview = app.buttons["training-preview"]
        reveal(preview); clickVisibleButton(preview)
        let confirm = app.buttons["training-confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 120))
        let capturedBase = app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", source, source)).firstMatch
        reveal(capturedBase)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "Preview must not create an adapter.")
        capture("training-01-reviewed-plan", note: "The preview captured the exact allowlisted cached base and one iteration.")
        reveal(confirm); clickVisibleButton(confirm)
        var job: [String: Any]?
        let deadline = Date().addingTimeInterval(600)
        repeat {
            let jobs = try authoritativeRuntimeStatus()["jobs"] as? [[String: Any]] ?? []
            job = jobs.first { $0["out"] as? String == output.path && $0["repo"] as? String == repo }
            if let state = job?["state"] as? String, state != "running" && state != "starting" { break }
            Thread.sleep(forTimeInterval: 5)
        } while Date() < deadline
        let completed = try XCTUnwrap(job)
        XCTAssertEqual(completed["state"] as? String, "done", String(describing: completed))
        let identity = try XCTUnwrap(completed["adapter_identity"] as? [String: Any])
        let weights = try XCTUnwrap(identity["adapters.safetensors"] as? [String: Any])
        XCTAssertGreaterThan(try XCTUnwrap(weights["bytes"] as? Int), 0)
        XCTAssertEqual((weights["sha256"] as? String)?.count, 64)
        let receipt = try XCTUnwrap(completed["receipt"] as? String)
        let refresh = app.buttons["training-refresh-jobs"]
        reveal(refresh); clickVisibleButton(refresh)
        let compare = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", "training-job-" + receipt, "Compare with base")).firstMatch
        reveal(compare); clickVisibleButton(compare)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 20))
        let prompt = sheet.textFields["Evaluation prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        prompt.click(); app.typeKey("a", modifierFlags: .command); app.typeText("Name one color.")
        let tokens = sheet.textFields["Token limit"]
        tokens.click(); app.typeKey("a", modifierFlags: .command); app.typeText("8")
        sheet.buttons["Preview"].click()
        let run = sheet.buttons["Run comparison"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: run)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 120), .completed)
        run.click()
        XCTAssertTrue(sheet.staticTexts["training-evaluation-retained"].waitForExistence(timeout: 600))
        let evidence = sheet.staticTexts["training-evaluation-evidence"]
        XCTAssertTrue(evidence.exists)
        let digest = (evidence.value as? String ?? evidence.label).components(separatedBy: ": ").last ?? ""
        XCTAssertEqual(digest.count, 64)
        capture("training-02-retained-evaluation", note: "The completed real adapter and base produced a retained matched evaluation.")
        sheet.buttons["Close"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        let history = app.buttons["training-refresh-history"]
        reveal(history); clickVisibleButton(history)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "training-inspect-")).firstMatch.waitForExistence(timeout: 30))
    }

    func testRealMLXToRunningGoldenPath() async throws {
        let sourcePath = try XCTUnwrap(runtimeValues["TASK6_SOURCE_PATH"])
        let query = try XCTUnwrap(runtimeValues["TASK6_MODEL_QUERY"])
        if app.buttons["Verify now"].waitForExistence(timeout: 5) {
            app.buttons["Inspector"].click()
            XCTAssertTrue(app.buttons["Verify now"].waitForNonExistence(timeout: 10))
        }
        let window = app.windows.firstMatch
        if window.frame.minX < 0 {
            // The title is draggable; the toolbar's center contains controls.
            let title = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 300, dy: 20))
            title.press(forDuration: 0.1, thenDragTo: title.withOffset(CGVector(dx: -window.frame.minX, dy: 0)))
        }
        capture("00-ready-model-launch", note: "The native model journey started in Library.")
        XCTAssertTrue(app.buttons["Library"].waitForExistence(timeout: 30))
        app.buttons["Library"].click()
        searchLibrary(for: query)
        let row = app.outlines.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", query, query)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 180), "The allowlisted ready MLX model was not scanned into Library.")
        row.doubleClick()
        row.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 10))
        app.menuItems["Copy Path"].click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), sourcePath, "Library did not select the exact allowlisted model path.")
        capture("01-library-ready-mlx", note: "Library selected the allowlisted ready MLX model.")

        let verify = app.buttons["Verify now"]
        XCTAssertTrue(verify.waitForExistence(timeout: 30))
        XCTAssertTrue(verify.isEnabled)
        verify.click()
        let verification = app.disclosureTriangles["Verification"].firstMatch
        XCTAssertTrue(verification.waitForExistence(timeout: 30))
        verification.click()
        XCTAssertTrue(waitForVisibleTextContaining("Verified (canary suite v", timeout: 600), "The actual canary suite did not pass for the selected model.")
        capture("02-model-verified", note: "The real canary suite passed in the native app.")
        app.buttons["Serve"].click()
        let server = try startSelectedModel(sourcePath)
        try await requireReadyReply(from: server)
        capture("03-real-completion", note: "The native-confirmed server answered an HTTP completion request.")

        try stopOwnedServer(server)
        capture("04-server-stopped", note: "Native Stop removed the test-owned server receipt.")
    }

    private func requireReadyReply(from server: ServerReceiptEvidence) async throws {
        guard try authoritativeServerReceipts().contains(server), receiptIsBoundToObservedServer(server) else {
            throw HarnessError.serverStatusFailed("The test-owned process changed before inference.")
        }
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/v1/chat/completions")))
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": server.repo, "messages": [["role": "user", "content": "Reply with exactly this token and nothing else: READY"]],
            "max_tokens": 32, "temperature": 0, "stream": false,
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        attachCompletion(data)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let choices = try XCTUnwrap(payload["choices"] as? [[String: Any]])
        let choice = try XCTUnwrap(choices.first)
        let message = try XCTUnwrap(choice["message"] as? [String: Any])
        // A partial response can mention READY inside unfinished reasoning.
        XCTAssertEqual(choice["finish_reason"] as? String, "stop")
        let content = try XCTUnwrap(message["content"] as? String)
        let answer = InlineReasoning.split(content)?.answer ?? content
        let word = answer.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        XCTAssertTrue(word.uppercased() == "READY", "Expected the one-word answer READY.")
    }

    private func attachCompletion(_ data: Data) {
        // Finish the evidence activity before a failed assertion can interrupt the test.
        XCTContext.runActivity(named: "Server response") { activity in
            let completion = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            completion.name = "real-completion.json"
            completion.lifetime = .keepAlways
            activity.add(completion)
        }
    }

    private func startSelectedModel(_ destinationPath: String) throws -> ServerReceiptEvidence {
        let startMode = app.descendants(matching: .any)["Start now"].firstMatch
        XCTAssertTrue(startMode.waitForExistence(timeout: 30), "Completed model did not route into Serving.")
        startMode.click()
        XCTAssertTrue(app.buttons["Preview serve"].waitForExistence(timeout: 30))
        // Keep the short probe within its output limit on reasoning-capable models.
        let off = app.radioGroups["serve-thinking"].radioButtons["Off"]
        if off.exists {
            let scroll = app.scrollViews["serving-model-workspace"]
            for _ in 0..<4 where !scroll.frame.contains(off.frame) {
                scroll.scroll(byDeltaX: 0, deltaY: -120)
            }
            clickVisibleButton(off)
        }
        capture("07-run-model-selected", note: "Serving displayed Start now for the selected MLX model.")

        let servePreview = app.buttons["Preview serve"]
        XCTAssertTrue(servePreview.isEnabled, "Serve preview was unavailable for the selected completed MLX model.")
        clickVisibleButton(servePreview)
        XCTAssertTrue(waitForButtonEnabled("Confirm and run", timeout: 300), "Serve preview did not produce a hash-gated confirmation.")
        capture("08-serve-preview-ready", note: "Serve preview enabled confirmation for the selected MLX model.")

        let preexistingServerReceipts = Set(try authoritativeServerReceipts().map(\.receipt))
        clickVisibleButton(app.buttons["Confirm and run"])
        XCTAssertTrue(app.staticTexts["Activity"].waitForExistence(timeout: 180), "Confirmed serve did not route to Activity.")
        let newServers = try authoritativeServerReceipts().filter {
            $0.repo == destinationPath && $0.isLive && !preexistingServerReceipts.contains($0.receipt)
        }
        XCTAssertEqual(newServers.count, 1, "Confirmation must produce one new live receipt for the selected model.")
        let observedServer = try XCTUnwrap(newServers.first)
        XCTAssertEqual(observedServer.runtime, "mlx_lm", "The new server receipt did not identify the previewed runtime.")
        XCTAssertTrue(receiptIsBoundToObservedServer(observedServer), "The new server receipt file did not match authoritative server status.")
        ownedServer = observedServer
        selectServer(observedServer)
        capture("09-server-running", note: "Serving displayed the address for the test-owned server.")

        return observedServer
    }

    private func selectServer(_ server: ServerReceiptEvidence) {
        let serving = app.buttons["Serving"].firstMatch
        XCTAssertTrue(serving.waitForExistence(timeout: 20))
        serving.click()
        let port = ":\(server.port)"
        let addresses = app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", port, port))
        guard addresses.firstMatch.waitForExistence(timeout: 30), addresses.count == 1 else {
            capture("serving-endpoint-selection-failed", note: "Serving did not show one row for the receipt's port.")
            XCTFail("Expected one visible Serving row for \(port).")
            return
        }
        let back = app.buttons["Back to endpoints"]
        if back.exists { back.click() }
        addresses.firstMatch.click()
        let baseURL = "http://127.0.0.1:\(server.port)/v1"
        let address = app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", baseURL, baseURL)).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 20))
    }

    private func stopOwnedServer(_ server: ServerReceiptEvidence) throws {
        guard try authoritativeServerReceipts().contains(server), receiptIsBoundToObservedServer(server) else {
            throw HarnessError.serverStatusFailed("The test-owned process changed before stop.")
        }
        selectServer(server)
        let stop = app.buttons["Stop server…"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 20))
        XCTAssertTrue(waitForButtonEnabled("Stop server…", timeout: 20))
        stop.click()
        let sheet = app.sheets.firstMatch
        let confirm = sheet.buttons["serving-action-confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 20))
        for identity in ["PID \(server.pid)", server.repo] {
            let field = sheet.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", identity, identity)).firstMatch
            XCTAssertTrue(field.exists, "Stop review did not display \(identity).")
        }
        capture("09-reviewed-stop", note: "The Stop review identified the receipt-owned model and PID.")
        confirm.click()
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { [weak self] _, _ in
            guard let servers = try? self?.authoritativeServerReceipts() else { return false }
            return !servers.contains(where: { $0.receipt == server.receipt })
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 30), .completed)
        ownedServer = nil
    }

    private func launchConfiguredApp() {
        app = XCUIApplication()
        app.launchEnvironment["MLX_AGENT_HOME"] = runtimeValues["TASK6_AGENT_HOME"]
        app.launchEnvironment["MLX_WORKBENCH_CONFIG"] = runtimeValues["TASK6_CONFIG_PATH"]
        for key in ["MLX_WORKBENCH_PYTHON", "HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY", "HF_HUB_CACHE"] {
            app.launchEnvironment[key] = ProcessInfo.processInfo.environment[key]
        }
        // The setup assistant overlays the window on first launch; the golden
        // path test is not about onboarding, so bypass it via the argument
        // domain (UserDefaults launch arguments never persist).
        app.launchArguments = ["-mlx-workbench.setupCompleted.v1", "YES", "-library.groupMode", "list"]
        app.launch()
        if app.state == .runningBackground { app.activate() }
        if !app.windows.firstMatch.waitForExistence(timeout: 5) {
            app.typeKey("n", modifierFlags: .command)
            _ = app.windows.firstMatch.waitForExistence(timeout: 10)
        }
    }

    /// Send the event only within the visible window. Native SwiftUI scroll
    /// views can misroute XCTest's automatic scroll-to-visible calculation.
    private func clickVisibleButton(_ button: XCUIElement) {
        let window = app.windows.firstMatch
        let frame = button.frame
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(window.frame.contains(frame), "The action must be inside the visible window: \(frame)")
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - window.frame.minX, dy: frame.midY - window.frame.minY)).click()
    }

    private func restartAndReconcile(sourcePath: String, destinationPath: String, receipt: String) {
        app.buttons["Library"].click()
        XCTAssertTrue(app.staticTexts["Library"].waitForExistence(timeout: 20))
        app.terminate()
        launchConfiguredApp()

        openConversionActivity()
        XCTAssertNotNil(
            waitForActivityRecord(
                sourcePath: sourcePath,
                destinationPath: destinationPath,
                receipt: receipt,
                acceptedStates: ["queued", "running", "completed", "verifying", "verified"],
                timeout: 120
            ),
            "The receipt-backed selected conversion record did not survive app relaunch."
        )
        capture("05-relaunch-reconciled-receipt", note: "Relaunch restored the exact source, destination, and receipt-backed conversion record.")

        app.buttons["Library"].click()
        XCTAssertTrue(app.staticTexts["Library"].waitForExistence(timeout: 20))
        requestFreshLibraryScan()
        selectExactLibraryModel(sourcePath)
        capture("05-relaunch-fresh-library-scan", note: "Relaunch reconciliation included an explicit fresh Library scan with the selected source.")

        openConversionActivity()
    }

    private func rescanLibraryAndRouteExactOutput(_ destinationPath: String) {
        app.buttons["Library"].click()
        XCTAssertTrue(app.staticTexts["Library"].waitForExistence(timeout: 20))
        requestFreshLibraryScan()
        selectExactLibraryModel(destinationPath)
        capture("06-fresh-library-exact-output", note: "Fresh Library scan exposed the exact completed output before Serving.")

        let selectForTry = app.buttons["Serve"].firstMatch
        XCTAssertTrue(selectForTry.waitForExistence(timeout: 20), "Exact completed output did not expose the Serve action.")
        selectForTry.click()
    }

    private func selectExactLibraryModel(_ path: String, query: String? = nil) {
        let name = URL(fileURLWithPath: path).lastPathComponent
        searchLibrary(for: query ?? name)
        let table = app.descendants(matching: .any)["library-table"].firstMatch
        let row = (table.exists ? table : app).staticTexts[name].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "Library did not show \(name).")
        row.click()
        NSPasteboard.general.clearContents()
        app.typeKey("c", modifierFlags: .command)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), path)
    }

    private func requestFreshLibraryScan() {
        let search = app.textFields["library-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 180), "Library did not expose a completed scan.")
        XCTAssertTrue(waitForButtonEnabled("Refresh", timeout: 180), "Library refresh did not become available.")
        app.buttons["Refresh"].click()
        XCTAssertTrue(waitForButtonEnabled("Refresh", timeout: 180), "Explicit Library rescan did not complete.")
    }

    private func searchLibrary(for query: String) {
        let search = app.textFields["library-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 30))
        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeKey(.delete, modifierFlags: [])
        search.typeText(query)
    }

    private func openConversionActivity() {
        let activity = app.buttons.matching(NSPredicate(
            format: "label == %@ AND identifier != %@", "Activity", "activity-toolbar-button"
        )).firstMatch
        XCTAssertTrue(activity.waitForExistence(timeout: 30))
        activity.click()
    }

    private func waitForActivityRecord(
        sourcePath: String,
        destinationPath: String,
        receipt: String? = nil,
        acceptedStates: Set<String>,
        timeout: TimeInterval
    ) -> ActivityRecordEvidence? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let record = activityRecord(sourcePath: sourcePath, destinationPath: destinationPath, receipt: receipt),
               acceptedStates.contains(record.state) {
                return record
            }
            Thread.sleep(forTimeInterval: 1)
        }
        capture("activity-record-timeout", note: "Activity did not expose the expected conversion record.")
        return nil
    }

    private func activityRecord(
        sourcePath: String,
        destinationPath: String,
        receipt expectedReceipt: String? = nil
    ) -> ActivityRecordEvidence? {
        let rows = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "activity-conversion-\(sourcePath)#"
        ))
        for row in rows.allElementsBoundByAccessibilityElement where row.exists {
            let details = row.buttons["activity-conversion-details"].firstMatch
            guard details.exists else { continue }
            if details.value as? String == "Collapsed" { details.click() }
            let source = row.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", sourcePath, sourcePath))
            let destination = row.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", destinationPath, destinationPath))
            let status = row.staticTexts["activity-conversion-state"].firstMatch
            let receipt = row.descendants(matching: .any)["activity-conversion-receipt"].firstMatch.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", "/", "/")).firstMatch
            guard source.firstMatch.exists, destination.firstMatch.exists, status.exists, receipt.exists else { continue }
            let value = receipt.value as? String ?? receipt.label
            guard expectedReceipt == nil || value == expectedReceipt else { continue }
            return ActivityRecordEvidence(state: ((status.value as? String) ?? status.label).lowercased(), receipt: value)
        }
        return nil
    }

    private func waitForConversionCompletion(
        sourcePath: String,
        destinationPath: String,
        receipt: String,
        timeout: TimeInterval
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let record = activityRecord(sourcePath: sourcePath, destinationPath: destinationPath, receipt: receipt) {
                if record.state == "completed" || record.state == "verified" { return }
                if record.state == "failed" || record.state == "verification failed" {
                    capture("conversion-failed", note: "The selected receipt-backed Activity record reported a failed conversion.")
                    XCTFail("The selected receipt-backed real-data conversion failed.")
                    return
                }
            }
            if app.buttons["Refresh"].exists && app.buttons["Refresh"].isEnabled {
                app.buttons["Refresh"].click()
            }
            Thread.sleep(forTimeInterval: 5)
        }
        capture("conversion-timeout", note: "The selected receipt-backed conversion did not reach authoritative completion before timeout.")
        XCTFail("The selected conversion did not reach receipt-backed completion within \(Int(timeout)) seconds.")
    }

    private func configuredValue(_ key: String) -> String? {
        let value = ProcessInfo.processInfo.environment[key]
            ?? Bundle(for: Self.self).object(forInfoDictionaryKey: key) as? String
            ?? runtimeManifest[key]
        guard let value, !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }

    private func loadRuntimeManifest() -> [String: String] {
        let environment = ProcessInfo.processInfo.environment
        let defaultURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".run/task-6-native-e2e/runtime.json")
        let url = environment["TASK6_RUNTIME_MANIFEST"].map(URL.init(fileURLWithPath:)) ?? defaultURL
        guard let data = try? Data(contentsOf: url),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return values
    }

    private func waitForButtonEnabled(_ label: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let button = app.buttons[label]
            if button.exists && button.isEnabled { return true }
            Thread.sleep(forTimeInterval: 1)
        }
        return false
    }

    private func waitForVisibleTextContaining(_ text: String, timeout: TimeInterval) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text))
            .firstMatch.waitForExistence(timeout: timeout)
    }

    private func conversionSourceIsSafeToPreview(_ sourcePath: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: sourcePath),
              let type = attributes[.type] as? FileAttributeType,
              type == .typeRegular,
              let sourceBytes = (attributes[.size] as? NSNumber)?.int64Value else {
            capture("03-conversion-safety-gate", note: "Source attributes were unavailable; preview was not attempted.")
            XCTFail("Conversion preview withheld because the source file type or size could not be established.")
            return false
        }
        guard sourceBytes < 29_000_000_000 else {
            capture("03-conversion-safety-gate", note: "The selected source exceeded the unattended conversion size gate; preview was not attempted.")
            XCTFail("Conversion preview withheld because the selected source is \(sourceBytes) bytes and exceeds the 29 GB unattended safety gate.")
            return false
        }
        return true
    }

    private func authoritativeServerReceipts() throws -> [ServerReceiptEvidence] {
        let data = try authoritativeRuntimeStatus()
        guard let rawServers = data["servers"] as? [[String: Any]] else { throw HarnessError.serverStatusUnreadable }
        return decodeServerReceipts(rawServers)
    }

    private func authoritativeRuntimeStatus() throws -> [String: Any] {
        guard let agentHome = runtimeValues["TASK6_AGENT_HOME"] else {
            throw HarnessError.missingAgentHome
        }
        let executable = URL(fileURLWithPath: agentHome)
            .appendingPathComponent("scripts/mlx-agent", isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw HarnessError.agentCLIUnavailable(executable.path)
        }

        let process = Process()
        let output = Pipe()
        let error = Pipe()
        process.executableURL = executable
        // The parent runner queries the real agent outside XCTest's sandbox,
        // where process liveness and argv inspection are available.
        guard let statusURL = configuredValue("TASK6_STATUS_URL"),
              let url = URL(string: statusURL), url.host == "127.0.0.1", url.scheme == "http" else {
            throw HarnessError.statusBridgeUnavailable
        }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["--fail", "--silent", "--show-error", "--max-time", "30", "--noproxy", "*", statusURL]
        process.standardOutput = output
        process.standardError = error
        try process.run()
        process.waitUntilExit()

        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let statusAttachment = XCTAttachment(data: stdout, uniformTypeIdentifier: "public.json")
        statusAttachment.name = "serving-status.json"
        statusAttachment.lifetime = .keepAlways
        add(statusAttachment)
        guard process.terminationStatus == 0 else {
            let stderr = String(data: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw HarnessError.serverStatusFailed(stderr)
        }
        guard let payload = try JSONSerialization.jsonObject(with: stdout) as? [String: Any],
              let data = payload["data"] as? [String: Any] else {
            throw HarnessError.serverStatusUnreadable
        }
        return data
    }

    private func decodeServerReceipts(_ rawServers: [[String: Any]]) -> [ServerReceiptEvidence] {
        return rawServers.compactMap { raw in
            guard let receipt = raw["receipt"] as? String,
                  let repo = (raw["path"] as? String) ?? (raw["repo"] as? String),
                  let runtime = raw["runtime"] as? String,
                  let port = raw["port"] as? Int,
                  let pid = raw["pid"] as? Int,
                  let alive = raw["alive"] as? Bool,
                  let argvMatch = raw["argv_match"] as? Bool else {
                return nil
            }
            return ServerReceiptEvidence(
                receipt: receipt,
                repo: repo,
                runtime: runtime,
                port: port,
                pid: pid,
                processStart: raw["process_started_at"] as? String ?? "",
                alive: alive,
                argvMatch: argvMatch
            )
        }
    }

    private func receiptIsBoundToObservedServer(_ server: ServerReceiptEvidence) -> Bool {
        let receiptURL = URL(fileURLWithPath: server.receipt).standardizedFileURL
        guard FileManager.default.fileExists(atPath: receiptURL.path),
              let data = try? Data(contentsOf: receiptURL),
              let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return ((receipt["path"] as? String) ?? (receipt["repo"] as? String)) == server.repo
            && receipt["runtime"] as? String == server.runtime
            && receipt["port"] as? Int == server.port
            && receipt["pid"] as? Int == server.pid
            && receipt["process_started_at"] as? String == server.processStart
    }

    private func capture(_ name: String, note: String) {
        let screenshot = app.windows.firstMatch.exists ? app.windows.firstMatch.screenshot() : XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(name)-accessibility"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)

        do {
            try screenshot.pngRepresentation.write(to: evidenceDirectory.appendingPathComponent("\(name).png"), options: .atomic)
            record("\(name): \(note)")
        } catch {
            observations.append("\(ISO8601DateFormatter().string(from: Date())) \(name): \(note) [xcresult attachment; direct write unavailable: \(error.localizedDescription)]")
        }
    }

    private func record(_ line: String) {
        observations.append("\(ISO8601DateFormatter().string(from: Date())) \(line)")
        let text = observations.joined(separator: "\n") + "\n"
        try? text.write(to: evidenceDirectory.appendingPathComponent("ui-observations.log"), atomically: true, encoding: .utf8)
    }

    private func stopServerIfNeeded() {
        guard app != nil, app.state == .runningForeground || app.state == .runningBackground else { return }
        guard let ownedServer else {
            record("teardown: no server receipt owned by this test; no stop attempted")
            return
        }
        guard let currentServer = try? authoritativeServerReceipts().first(where: { $0.receipt == ownedServer.receipt }),
              currentServer == ownedServer,
              currentServer.isLive,
              receiptIsBoundToObservedServer(currentServer) else {
            record("teardown: authoritative server receipt did not match the test-owned live receipt; no stop attempted")
            return
        }
        do {
            try stopOwnedServer(ownedServer)
            record("teardown: stopped the test-owned server receipt")
        } catch {
            record("teardown: \(error.localizedDescription)")
        }
    }

    private enum HarnessError: LocalizedError {
        case missingAgentHome
        case agentCLIUnavailable(String)
        case serverStatusFailed(String)
        case serverStatusUnreadable
        case statusBridgeUnavailable

        var errorDescription: String? {
            switch self {
            case .missingAgentHome:
                return "TASK6_AGENT_HOME is unavailable."
            case .agentCLIUnavailable(let path):
                return "mlx-agent CLI is unavailable at \(path)."
            case .serverStatusFailed(let stderr):
                return "mlx-agent serve status failed: \(stderr)"
            case .serverStatusUnreadable:
                return "mlx-agent serve status did not return a server list."
            case .statusBridgeUnavailable:
                return "Run native acceptance through its configured runner to query serving status."
            }
        }
    }
}
