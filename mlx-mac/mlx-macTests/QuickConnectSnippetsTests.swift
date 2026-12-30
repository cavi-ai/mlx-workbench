import XCTest
@testable import mlx_workbench

final class QuickConnectSnippetsTests: XCTestCase {

    // MARK: - Client setup

    func testProtectedClientSetupsUseTheSharedKeyVariable() throws {
        let server = ServerInfo(repo: "/Models/a", runtime: "mlx_lm", port: 8766, pid: 1, state: "running",
                                logPath: nil, startedAt: nil, receipt: nil, jit: true, apiKeySHA256: String(repeating: "a", count: 64))
        for client in ServingClient.allCases where client != .hermes {
            let setup = try XCTUnwrap(client.setup(server: server), client.title)
            XCTAssertTrue(setup.contains(QuickConnectSnippets.apiKeyEnvVar), client.title)
            XCTAssertFalse(setup.contains("WORKBENCH_API_KEY"), client.title)
        }
    }

    // MARK: - Shell & Python Escaping

    func testShellQuoteEscapesSingleQuotesAndMetacharactersSafely() {
        let hostile = "org/model'; rm -rf /; $(whoami) `id` \"quote\""
        let quoted = QuickConnectSnippets.shellQuote(hostile)
        XCTAssertTrue(quoted.hasPrefix("'"))
        XCTAssertTrue(quoted.hasSuffix("'"))
        XCTAssertEqual(quoted, "'org/model'\\''; rm -rf /; $(whoami) `id` \"quote\"'")
    }

    func testCurlPayloadWithHostileModelIDProducesValidJSONAndSingleQuotedShellArg() throws {
        let hostileModel = "org/bad'$(touch /tmp/pwned)\"\nmodel"
        let target = QuickConnectTarget(
            baseURL: "http://127.0.0.1:8766/v1",
            modelID: hostileModel,
            requiresAPIKey: false,
            supportsChat: true,
            supportsResponses: true,
            supportsAnthropic: true
        )

        let chat = QuickConnectSnippets.curlChat(for: target)
        XCTAssertTrue(chat.contains("curl -sS 'http://127.0.0.1:8766/v1/chat/completions'"))
        XCTAssertFalse(chat.contains("Authorization"))

        let marker = "  -d '"
        let range = try XCTUnwrap(chat.range(of: marker))
        let tail = String(chat[range.upperBound...])
        XCTAssertTrue(tail.hasSuffix("'"))
        let shellInner = String(tail.dropLast())
        let jsonText = shellInner.replacingOccurrences(of: "'\\''", with: "'")
        let data = try XCTUnwrap(jsonText.data(using: .utf8))
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(decoded["model"] as? String, hostileModel)
    }

    func testPythonStringLiteralEscapesQuotesBackslashesAndNewlines() {
        let hostileModel = "org/model\", evil=os.system('id')\n#\"\\"
        let target = QuickConnectTarget(
            baseURL: "http://127.0.0.1:8766/v1",
            modelID: hostileModel,
            requiresAPIKey: true,
            supportsChat: true,
            supportsResponses: true,
            supportsAnthropic: true
        )

        let openai = QuickConnectSnippets.pythonOpenAI(for: target)
        let anthropic = QuickConnectSnippets.pythonAnthropic(for: target)

        let expectedLiteral = QuickConnectSnippets.pythonStringLiteral(hostileModel)
        XCTAssertFalse(expectedLiteral.contains("\n"))
        XCTAssertTrue(openai.contains("model=\(expectedLiteral),"))
        XCTAssertTrue(anthropic.contains("model=\(expectedLiteral),"))
    }

    // MARK: - Auth vs Unauth Placeholders & Secret-Free Guarantee

    func testUnauthenticatedEndpointOmitsAuthHeadersAndUsesLocalFallbackInPython() {
        let target = QuickConnectTarget(
            baseURL: "http://127.0.0.1:8766/v1",
            modelID: "mlx-community/Qwen3-0.6B-4bit",
            requiresAPIKey: false,
            supportsChat: true,
            supportsResponses: true,
            supportsAnthropic: true
        )

        let chat = QuickConnectSnippets.curlChat(for: target)
        let responses = QuickConnectSnippets.curlResponses(for: target)
        let anthropicCurl = QuickConnectSnippets.curlAnthropic(for: target)
        let openaiPy = QuickConnectSnippets.pythonOpenAI(for: target)
        let anthropicPy = QuickConnectSnippets.pythonAnthropic(for: target)

        XCTAssertFalse(chat.contains("Authorization:"))
        XCTAssertFalse(responses.contains("Authorization:"))
        XCTAssertFalse(anthropicCurl.contains("x-api-key:"))
        XCTAssertTrue(anthropicCurl.contains("anthropic-version: 2023-06-01"))

        XCTAssertTrue(openaiPy.contains("api_key=os.environ.get(\"MLX_AGENT_API_KEY\", \"local\")"))
        XCTAssertTrue(anthropicPy.contains("api_key=os.environ.get(\"MLX_AGENT_API_KEY\", \"local\")"))
        XCTAssertTrue(anthropicPy.contains("base_url=\"http://127.0.0.1:8766\","))
        XCTAssertFalse(anthropicPy.contains("base_url=\"http://127.0.0.1:8766/v1\""))
    }

    func testAuthenticatedEndpointUsesEnvVarPlaceholderAndNeverEmbedsRawSecrets() throws {
        let fakeDigest = String(repeating: "a", count: 64)
        let listener = FrontDoorListener(port: 8790, apiKeySHA256: fakeDigest, models: ["org/Llama-3.2-3B"])
        let target = try XCTUnwrap(QuickConnectTarget.frontDoor(listener))

        XCTAssertTrue(target.requiresAPIKey)
        XCTAssertTrue(target.isFrontDoor)

        let all = QuickConnectSnippets.snippets(for: target)
        XCTAssertEqual(
            all.map(\.format),
            [.curlChat, .curlResponses, .curlAnthropic, .pythonOpenAI, .pythonAnthropic, .javascriptFetch]
        )

        for item in all {
            XCTAssertFalse(item.code.contains(fakeDigest), "Digest must never appear in \(item.format)")
            XCTAssertTrue(item.code.contains("MLX_AGENT_API_KEY"), "Placeholder required in \(item.format)")
        }

        let chat = QuickConnectSnippets.curlChat(for: target)
        XCTAssertTrue(chat.contains("-H \"Authorization: Bearer ${MLX_AGENT_API_KEY}\""))

        let anthropicCurl = QuickConnectSnippets.curlAnthropic(for: target)
        XCTAssertTrue(anthropicCurl.contains("-H \"x-api-key: ${MLX_AGENT_API_KEY}\""))

        let openaiPy = QuickConnectSnippets.pythonOpenAI(for: target)
        XCTAssertTrue(openaiPy.contains("api_key=os.environ[\"MLX_AGENT_API_KEY\"]"))

        let anthropicPy = QuickConnectSnippets.pythonAnthropic(for: target)
        XCTAssertTrue(anthropicPy.contains("api_key=os.environ[\"MLX_AGENT_API_KEY\"]"))
    }

    // MARK: - JavaScript

    func testProtectedJavaScriptSnippetReadsTheKeyFromTheEnvironment() throws {
        let digest = String(repeating: "a", count: 64)
        let listener = FrontDoorListener(port: 8790, apiKeySHA256: digest, models: ["org/Llama-3.2-3B"])
        let target = try XCTUnwrap(QuickConnectTarget.frontDoor(listener))

        let snippet = QuickConnectSnippets.snippet(for: target, format: .javascriptFetch)
        XCTAssertEqual(snippet.language, "javascript")
        XCTAssertTrue(snippet.code.contains("Authorization: `Bearer ${process.env.MLX_AGENT_API_KEY}`,"))
        XCTAssertFalse(snippet.code.contains(digest))
    }

    func testUnprotectedJavaScriptSnippetOmitsTheKey() {
        let target = QuickConnectTarget(baseURL: "http://127.0.0.1:8766/v1", modelID: "org/model")
        let code = QuickConnectSnippets.snippet(for: target, format: .javascriptFetch).code
        XCTAssertTrue(code.hasPrefix("fetch(\"http://127.0.0.1:8766/v1/chat/completions\", {"))
        XCTAssertFalse(code.contains("Authorization"))
        XCTAssertFalse(code.contains("process.env"))
        XCTAssertFalse(
            code.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(".") },
            "The Node REPL runs a statement as soon as it is complete, so no line may continue it with a leading dot"
        )
        XCTAssertTrue(code.hasSuffix("});"))
    }

    func testJavaScriptSnippetPreservesSpecialCharactersInModelAndURL() throws {
        let special = "a\"b\\c\nd`e${x}"
        let target = QuickConnectTarget(
            baseURL: "http://127.0.0.1:8766/\(special)/v1",
            modelID: "org/\(special)",
            requiresAPIKey: true
        )
        let code = QuickConnectSnippets.snippet(for: target, format: .javascriptFetch).code
        XCTAssertEqual(try decodeLiteral(in: code, after: "model: ", before: ","), "org/\(special)")
        XCTAssertEqual(
            try decodeLiteral(in: code, after: "fetch(", before: ", {"),
            "http://127.0.0.1:8766/\(special)/v1/chat/completions"
        )
    }

    func testJavaScriptIsTheLastFormatForChatRoutesOnly() {
        let chat = QuickConnectTarget(
            baseURL: "http://127.0.0.1:8766/v1",
            modelID: "org/model",
            supportsAnthropic: true,
            supportsEmbeddings: true
        )
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: chat).last, .javascriptFetch)

        let embeddings = QuickConnectTarget(
            baseURL: "http://127.0.0.1:8766/v1",
            modelID: "org/embed",
            supportsChat: false,
            supportsEmbeddings: true
        )
        XCTAssertFalse(QuickConnectSnippets.availableFormats(for: embeddings).contains(.javascriptFetch))
    }

    /// Decodes the string literal between a marker and the text that ends its line.
    private func decodeLiteral(in code: String, after marker: String, before ending: String) throws -> String {
        let start = try XCTUnwrap(code.range(of: marker)).upperBound
        let line = try XCTUnwrap(code[start...].split(separator: "\n").first)
        XCTAssertTrue(line.hasSuffix(ending))
        let literal = Data(line.dropLast(ending.count).utf8)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: literal, options: .fragmentsAllowed) as? String)
    }

    // MARK: - Typed Embeddings Routes & Format Discovery

    func testFrontDoorSnippetRequiresTheSelectedLiveServersKeyAndAdvertisedRoute() throws {
        let digest = String(repeating: "a", count: 64)
        let listener = FrontDoorListener(port: 8790, apiKeySHA256: digest,
                                         routes: [FrontDoorRoute(id: "model", taskKinds: ["embedding"])])
        let selected = ServerInfo(path: "/a/model", runtime: "tasks", port: 8766, state: "running",
                                  taskKinds: ["embedding"], apiKeySHA256: digest)
        let sameNameDifferentKey = ServerInfo(path: "/b/model", runtime: "tasks", port: 8767, state: "running",
                                              taskKinds: ["embedding"], apiKeySHA256: String(repeating: "b", count: 64))
        let target = try XCTUnwrap(QuickConnectTarget.frontDoor(listener, server: selected))
        XCTAssertEqual(target.modelID, "model")
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: target), [.curlEmbeddings, .pythonOpenAI])
        XCTAssertNil(QuickConnectTarget.frontDoor(listener, server: sameNameDifferentKey))
        XCTAssertNil(QuickConnectTarget.frontDoor(listener, modelID: "unadvertised"))
    }

    func testTypedEmbeddingsRouteGeneratesEmbeddingsCurlAndOpenAIEmbeddingsPython() {
        let listener = FrontDoorListener(
            port: 8791,
            apiKeySHA256: String(repeating: "b", count: 64),
            routes: [FrontDoorRoute(id: "mlx-community/bge-small-en", taskKinds: ["embeddings"])]
        )
        let target = QuickConnectTarget.frontDoor(listener)
        XCTAssertNotNil(target)
        guard let target else { return }

        XCTAssertFalse(target.supportsChat)
        XCTAssertTrue(target.supportsEmbeddings)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: target), [.curlEmbeddings, .pythonOpenAI])

        let curl = QuickConnectSnippets.curlEmbeddings(for: target)
        XCTAssertTrue(curl.contains("'http://127.0.0.1:8791/v1/embeddings'"))
        XCTAssertTrue(curl.contains("-H \"Authorization: Bearer ${MLX_AGENT_API_KEY}\""))

        let py = QuickConnectSnippets.pythonOpenAI(for: target)
        XCTAssertTrue(py.contains("client.embeddings.create("))
        XCTAssertFalse(py.contains("chat.completions.create("))
    }

    func testClientsEndpointRowExposesQuickConnectSnippetsForRunningServersOnly() {
        let running = ClientsEndpointRow(
            id: "srv-1",
            kind: .running,
            name: "Qwen",
            port: 8766,
            identity: "org/Qwen",
            isSelected: true,
            apiKeyRequired: true,
            supportsResponses: true,
            supportsAnthropic: true
        )
        XCTAssertNotNil(running.quickConnectTarget)
        XCTAssertEqual(
            running.quickConnectSnippets.map(\.format),
            [.curlChat, .curlResponses, .curlAnthropic, .pythonOpenAI, .pythonAnthropic, .javascriptFetch]
        )

        let ghost = ClientsEndpointRow(
            id: "ghost-8800",
            kind: .ghost,
            name: "",
            port: 8800,
            identity: nil,
            isSelected: false
        )
        XCTAssertNil(ghost.quickConnectTarget)
        XCTAssertTrue(ghost.quickConnectSnippets.isEmpty)
    }

    // MARK: - Typed Classification / System One Routes & Unstarted Direct Slots

    private func decodeCurlJSON(_ curl: String) throws -> [String: Any] {
        let marker = "  -d '"
        let range = try XCTUnwrap(curl.range(of: marker))
        let tail = String(curl[range.upperBound...])
        XCTAssertTrue(tail.hasSuffix("'"))
        let shellInner = String(tail.dropLast())
        let jsonText = shellInner.replacingOccurrences(of: "'\\''", with: "'")
        let data = try XCTUnwrap(jsonText.data(using: .utf8))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testHasClassificationTaskKindMatchesClassificationAndSystemOneCaseInsensitively() {
        XCTAssertTrue(QuickConnectTarget.hasClassificationTaskKind(["classification"]))
        XCTAssertTrue(QuickConnectTarget.hasClassificationTaskKind(["Classification"]))
        XCTAssertTrue(QuickConnectTarget.hasClassificationTaskKind(["systemone"]))
        XCTAssertTrue(QuickConnectTarget.hasClassificationTaskKind(["SystemOne"]))
        XCTAssertFalse(QuickConnectTarget.hasClassificationTaskKind(["embedding"]))
        XCTAssertFalse(QuickConnectTarget.hasClassificationTaskKind([]))
        XCTAssertFalse(QuickConnectTarget.hasClassificationTaskKind(nil))
    }

    func testDirectAndFrontDoorClassificationRoutesProduceCurlSystemOneWithValidJSON() throws {
        let directServer = ServerInfo(
            path: "/models/classifier",
            runtime: "tasks",
            port: 8096,
            state: "running",
            taskKinds: ["classification"]
        )
        let directTarget = try XCTUnwrap(QuickConnectTarget.direct(server: directServer))
        XCTAssertFalse(directTarget.supportsChat)
        XCTAssertFalse(directTarget.supportsEmbeddings)
        XCTAssertTrue(directTarget.supportsClassification)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: directTarget), [.curlSystemOne])

        let directSnippets = QuickConnectSnippets.snippets(for: directTarget)
        XCTAssertEqual(directSnippets.map(\.format), [.curlSystemOne])
        let directCurl = try XCTUnwrap(directSnippets.first?.code)
        XCTAssertTrue(directCurl.contains("curl -sS 'http://127.0.0.1:8096/v1/systemone'"))
        XCTAssertFalse(directCurl.contains("Authorization:"))

        let directDecoded = try decodeCurlJSON(directCurl)
        XCTAssertEqual(Set(directDecoded.keys), ["model", "state", "questions"])
        XCTAssertEqual(directDecoded["model"] as? String, directServer.modelIdentity)
        XCTAssertFalse((directDecoded["state"] as? String ?? "").isEmpty)
        XCTAssertFalse((directDecoded["questions"] as? [String: Any] ?? [:]).isEmpty)

        let digest = String(repeating: "c", count: 64)
        let listener = FrontDoorListener(
            port: 8792,
            apiKeySHA256: digest,
            routes: [FrontDoorRoute(id: "classifier", taskKinds: ["classification"])]
        )
        let liveFrontDoorServer = ServerInfo(
            path: "/models/classifier",
            runtime: "tasks",
            port: 8096,
            state: "running",
            taskKinds: ["classification"],
            apiKeySHA256: digest
        )

        for target in [
            try XCTUnwrap(QuickConnectTarget.frontDoor(listener)),
            try XCTUnwrap(QuickConnectTarget.frontDoor(listener, server: liveFrontDoorServer))
        ] {
            XCTAssertFalse(target.supportsChat)
            XCTAssertFalse(target.supportsEmbeddings)
            XCTAssertTrue(target.supportsClassification)
            XCTAssertEqual(QuickConnectSnippets.availableFormats(for: target), [.curlSystemOne])

            let curl = QuickConnectSnippets.curlSystemOne(for: target)
            XCTAssertTrue(curl.contains("curl -sS 'http://127.0.0.1:8792/v1/systemone'"))
            XCTAssertTrue(curl.contains("-H \"Authorization: Bearer ${MLX_AGENT_API_KEY}\""))
            XCTAssertFalse(curl.contains(digest))

            let decoded = try decodeCurlJSON(curl)
            XCTAssertEqual(Set(decoded.keys), ["model", "state", "questions"])
            XCTAssertEqual(decoded["model"] as? String, "classifier")
        }
    }

    func testCurlSystemOneWithHostileModelIDProducesValidJSONAndSingleQuotedShellArg() throws {
        let hostileModel = "org/sys1'$(touch /tmp/pwned)\"\n`id`"
        let target = QuickConnectTarget(
            baseURL: "http://127.0.0.1:8096/v1",
            modelID: hostileModel,
            requiresAPIKey: true,
            supportsChat: false,
            supportsClassification: true
        )

        let curl = QuickConnectSnippets.curlSystemOne(for: target)
        XCTAssertTrue(curl.contains("curl -sS 'http://127.0.0.1:8096/v1/systemone'"))
        XCTAssertTrue(curl.contains("-H \"Authorization: Bearer ${MLX_AGENT_API_KEY}\""))

        let decoded = try decodeCurlJSON(curl)
        XCTAssertEqual(Set(decoded.keys), ["model", "state", "questions"])
        XCTAssertEqual(decoded["model"] as? String, hostileModel)
    }

    func testUnstartedDirectSlotInfersCapabilitiesFromServingRole() {
        let embeddingSlot = EndpointSlot(enabled: true, port: 8091, modelPath: "/models/embed", role: .embedding)
        let embeddingTarget = QuickConnectTarget.direct(slot: embeddingSlot)
        XCTAssertFalse(embeddingTarget.supportsChat)
        XCTAssertTrue(embeddingTarget.supportsEmbeddings)
        XCTAssertFalse(embeddingTarget.supportsClassification)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: embeddingTarget), [.curlEmbeddings, .pythonOpenAI])

        let classificationSlot = EndpointSlot(enabled: false, port: 8096, modelPath: "/models/cls", role: .classification)
        let classificationTarget = QuickConnectTarget.direct(slot: classificationSlot)
        XCTAssertFalse(classificationTarget.supportsChat)
        XCTAssertFalse(classificationTarget.supportsEmbeddings)
        XCTAssertTrue(classificationTarget.supportsClassification)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: classificationTarget), [.curlSystemOne])

        let imageSlot = EndpointSlot(enabled: true, port: 8097, modelPath: "/models/flux", role: .image)
        let imageTarget = QuickConnectTarget.direct(slot: imageSlot)
        XCTAssertFalse(imageTarget.supportsChat)
        XCTAssertFalse(imageTarget.supportsEmbeddings)
        XCTAssertFalse(imageTarget.supportsClassification)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: imageTarget), [])
        XCTAssertTrue(QuickConnectSnippets.snippets(for: imageTarget).isEmpty)

        let codingSlot = EndpointSlot(enabled: true, port: 8095, modelPath: "/models/coder", role: .coding, loadOnRequest: true)
        let codingTarget = QuickConnectTarget.direct(slot: codingSlot)
        XCTAssertTrue(codingTarget.supportsChat)
        XCTAssertTrue(codingTarget.supportsResponses)
        XCTAssertTrue(codingTarget.supportsAnthropic)
        XCTAssertEqual(
            QuickConnectSnippets.availableFormats(for: codingTarget),
            [.curlChat, .curlResponses, .curlAnthropic, .pythonOpenAI, .pythonAnthropic, .javascriptFetch]
        )

        let unassignedSlot = EndpointSlot(enabled: true, port: 8766, modelPath: "/models/chat", role: nil)
        let unassignedTarget = QuickConnectTarget.direct(slot: unassignedSlot)
        XCTAssertTrue(unassignedTarget.supportsChat)
        XCTAssertEqual(QuickConnectSnippets.availableFormats(for: unassignedTarget), [.curlChat, .pythonOpenAI, .javascriptFetch])
    }

    func testURLNormalizationHandlesTrailingSlashesAndV1Suffix() {
        XCTAssertEqual(QuickConnectSnippets.normalizedV1BaseURL("http://127.0.0.1:8766"), "http://127.0.0.1:8766/v1")
        XCTAssertEqual(QuickConnectSnippets.normalizedV1BaseURL("http://127.0.0.1:8766/v1/"), "http://127.0.0.1:8766/v1")
        XCTAssertEqual(QuickConnectSnippets.normalizedRootBaseURL("http://127.0.0.1:8766/v1/"), "http://127.0.0.1:8766")
        XCTAssertEqual(QuickConnectSnippets.normalizedRootBaseURL("http://127.0.0.1:8766"), "http://127.0.0.1:8766")
    }
}
