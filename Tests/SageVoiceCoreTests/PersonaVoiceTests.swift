import XCTest
@testable import SageVoiceCore
@testable import MynahMac

final class PersonaVoiceTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private lazy var queue = CallActionQueue(fileURL: directory.appendingPathComponent("pending.json"))

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func route(_ main: BrainBackend) -> CallModelRoute {
        CallModelRoute(main: main, mcp: AfterTheCallToolSource(queue: queue))
    }

    func testCallsCanSwitchIndependentlyAndRejectMissingServer() async throws {
        let calls = route(AnthropicBackend(modelName: "example", apiKey: "unused"))
        let original = await calls.current
        try await calls.select(persona: true, ready: { true })
        let local = await calls.current
        XCTAssertEqual(local.brain.tier, .onDevice)
        XCTAssertEqual(original.brain.tier, .hosted)
        do {
            try await calls.select(persona: true, ready: { false })
            XCTFail("Must decline rather than sending the call to the hosted model")
        } catch CallModelRoute.Failure.unavailable {}
        let unchanged = await calls.current
        XCTAssertTrue(local === unchanged)
        try await calls.select(persona: false, ready: { XCTFail("No server needed"); return false })
        let restored = await calls.current
        XCTAssertTrue(original === restored)
    }

    func testPersonaAsMainModelAlsoChecksReadinessForCalls() async throws {
        let option = BrainSetupOption(id: .fullyLocal, label: "Local", summary: "",
            requirement: .download, keepsWordsOnDevice: true, availability: .available,
            tier: .fullyLocal, backendIdentifier: "ollama", modelName: PersonaVoice.model)
        let main = try BrainFactory.makeBackend(for: option, apiKey: nil)
        XCTAssertEqual(main.identifier, PersonaVoice.provider.identifier)
        XCTAssertTrue(main.isLocal)
        XCTAssertFalse(main.seesImages)
        let calls = route(main)
        do {
            try await calls.select(persona: false, ready: { false })
            XCTFail("The main model needs the local server too")
        } catch CallModelRoute.Failure.unavailable {}
    }

    func testCachedInstallerAssetMatchesPinnedDownload() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1")
        XCTAssertEqual(PersonaAssets.size(PersonaAssets.cached), PersonaAssets.bytes)
        XCTAssertTrue(try PersonaAssets.verify(PersonaAssets.cached, expected: PersonaAssets.digest))
    }

    func testTruncatedVoiceAssetIsRejected() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("partial")
        try Data("GGUF".utf8).write(to: file)
        XCTAssertFalse(try PersonaAssets.verify(file, expected: PersonaAssets.digest))
    }

    func testLiveLocalSentenceDelivery() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1",
                          "Requires Persona and Ollama")
        let request = BrainRequest(messages: [
            .user("Repeat exactly, without quotes: The train leaves at noon. You have time to stop for coffee before you board.")
        ], maxOutputTokens: 64, reasoning: .disabled)
        for backend in [PersonaVoice.backend() as any BrainBackend, OllamaBackend(model: "qwen3.5:4b")] {
            let speech = CallSpeech { _ in true }
            let start = Date()
            let result = try await CallSpeech.$current.withValue(speech) { try await backend.complete(request) }
            let lead = await speech.finish()
            print("Live lead:", backend.modelName, lead?.sent.timeIntervalSince(start) ?? -1,
                  "total:", Date().timeIntervalSince(start), result.message.content)
            XCTAssertEqual(lead?.line, "The train leaves at noon.")
            XCTAssertTrue(result.message.content.contains("coffee"))
        }
    }

    func testSpokenSearchKeepsTopicThroughInterruption() async {
        let context = CallSearchContext()
        let steps: [(String, String?)] = [
            ("Can you do a websearch?", nil),
            ("Tell me about Singapore.", "singapore"),
            ("What's the weather like?", "current weather in singapore"),
            ("What about Tokyo?", "tokyo"),
            ("What's the weather like there?", "current weather in tokyo"),
            ("Check my inbox", nil),
            ("What's the weather like?", nil),
            ("Can you do a web search?", nil),
            ("What's on my task list?", nil),
            ("Can you search the net?", nil),
            ("Add milk to the shopping list.", nil),
            ("Search the web for Malaysia.", "malaysia"),
            ("What about the dentist appointment?", nil)
        ]
        for (phrase, expected) in steps {
            let query = await context.query(for: phrase)
            XCTAssertEqual(query, expected, phrase)
        }
    }

    func testPriorTopicDoesNotReopenAnUnfinishedSearch() async {
        let context = CallSearchContext()
        _ = await context.query(for: "Can you do a web search?")
        await context.clearPendingRequest()
        let query = await context.query(for: "Tell me about yesterday")
        XCTAssertNil(query)
        XCTAssertFalse(PersonaVoice.needsAgent("What did we talk about yesterday?"))
        let history = [BrainMessage.user("Add milk to my shopping list.")]
        XCTAssertNil(PersonaVoice.shoppingEdit("Add milk to it too.", history: []))
        XCTAssertNil(PersonaVoice.shoppingEdit("Don't add apples to my shopping list.", history: history))
        XCTAssertNil(PersonaVoice.shoppingEdit("Add pears and remove tea from my shopping list.", history: history))
        XCTAssertEqual(PersonaVoice.shoppingEdit("Add eggs to it too.", history: history), .add("eggs"))
        XCTAssertTrue(ToolLoop.readsAsCompletedAction("I’ve marked the dentist appointment done."))
        XCTAssertTrue(ToolLoop.readsAsCompletedAction("I removed milk."))
    }

    func testSearchCapabilityNeverStartsALookupOrModelRequest() async throws {
        let loop = await ToolLoop(backend: PersonaVoice.backend(timeout: 0.01), mcp: VoiceTestTools()).voiceRoute().current
        for phrase in ["Can you do a websearch?", "Could you run a web search for me?",
                       "Can you search the net?", "Do you have internet access?"] {
            let result = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
                try await loop.run(transcript: phrase)
            }
            XCTAssertTrue(result.trace.modelCalls.isEmpty)
            XCTAssertTrue(result.trace.toolCalls.isEmpty)
            XCTAssertTrue(result.reply.contains("search for?"))
            XCTAssertTrue(PersonaVoice.capabilityReply(phrase, names: [])?.contains("isn't available") == true)
        }
        let query = "Can you do a web search for the Jasper Museum?"
        XCTAssertNil(PersonaVoice.capabilityReply(query, names: ["web_search"]))
        XCTAssertEqual(PersonaVoice.directRead(query), "web_search")
        XCTAssertNil(PersonaVoice.directRead(query + " Then save it."))
    }

    func testSpokenQuestionGetsAudibleAnswer() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_VOICE_ROUNDTRIP"] == "1",
                          "Needs running local WhisperKit and Persona servers")
        var caller = SystemSpeechSynthesizer()
        caller.sampleRate = 16000
        let ear = WhisperKitServerTranscriber(timeoutSeconds: 45)
        let speaker = await DesktopVoiceRuntime.shared.speaker()
        let socket = CallCeilingTests.scratchSocket()
        let loop = await ToolLoop(backend: PersonaVoice.backend(), mcp: VoiceTestTools()).voiceRoute().current
        let history = CallHistory()
        let server = CallTurnServer(configuration: .init(socketURL: socket),
            transcriber: ear, synthesizer: speaker, answer: { words in
                let result = try await loop.run(transcript: words, history: await history.recent())
                await history.remember(result.messages)
                return result.reply
            }, log: { print($0) })
        await server.prepareDesktop(nil)
        let task = Task { try await server.run() }
        defer { task.cancel() }
        let fd = try await CallCeilingTests.connect(to: socket)
        defer { close(fd) }
        var timeout = timeval(tv_sec: 40, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let reader = CallFrameReader(descriptor: fd)
        guard case .replyAudio = try reader.next() else { return XCTFail("No greeting") }
        for (phrase, expected) in [
            ("Can you do a web search?", "search"),
            ("Can you search the net?", "search"),
            ("Are you there?", "here"),
            ("What can you do?", "web"),
            ("What is the capital of France?", "Paris")
        ] {
            let question = try await caller.synthesize(.init(text: phrase))
            try CallFrameWriter(descriptor: fd).send(.liveSpeech(question.wav))
            guard case .replacePlayback = try reader.next() else { return XCTFail("No recognized question") }
            var pcm = Data()
            read: while true {
                switch try reader.next() {
                case .replyAudio(let samples): pcm.append(samples)
                case .replyEnd: break read
                default: return XCTFail("Unexpected call frame")
                }
            }
            // Check the actual 48kHz audio sent to the call, not the reply string.
            var wav = CallTurnServer.silence(milliseconds: max(1500, pcm.count / 96 + 100))
            for i in stride(from: 0, to: pcm.count - 1, by: 6) {
                wav[44 + i / 6 * 2] = pcm[i]
                wav[45 + i / 6 * 2] = pcm[i + 1]
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("answer.wav")
            try wav.write(to: file)
            let answer = try await ear.transcribe(audioFile: file)
            print("Round trip:", type(of: speaker), answer)
            XCTAssertTrue(answer.localizedCaseInsensitiveContains(expected), answer)
        }
        await server.stop()
    }

    func testVoiceComparisonKeepsBothCountries() async throws {
        let history: [BrainMessage] = [
            .user("Tell me about Malaysia."), .assistant("Its capital is Kuala Lumpur."),
            .user("What about Thailand?"), .assistant("Its capital is Bangkok.")
        ]
        let question = "What are the differences between the two countries?"
        let request = PersonaVoice.conversation(question, history: history, names: [])
        XCTAssertEqual(request.messages.dropFirst().dropLast().map(\.content), history.map(\.content))
        guard ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1" else { return }
        let loop = await ToolLoop(backend: PersonaVoice.backend(), mcp: VoiceTestTools()).voiceRoute().current
        let answer = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
            try await loop.run(transcript: question, history: history)
        }
        print("Comparison:", answer.trace.totalDurationSeconds, answer.reply)
        XCTAssertTrue(answer.reply.localizedCaseInsensitiveContains("Malaysia"))
        XCTAssertTrue(answer.reply.localizedCaseInsensitiveContains("Thailand"))
    }

    func testLiveInterruptedSearch() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1")
        let loop = await ToolLoop(backend: PersonaVoice.backend(), mcp: VoiceTestTools()).voiceRoute().current
        let context = CallSearchContext()
        for phrase in ["Can you do a web search?", "Tell me about Singapore.", "What's the weather like?"] {
            let speech = CallSpeech(interruptedQuestion: phrase.contains("weather") ? "Tell me about Singapore." : nil,
                                    search: context) { _ in true }
            // No prior answer in history: an interruption need not wait for it.
            let answer = try await CallSpeech.$current.withValue(speech) { try await loop.run(transcript: phrase) }
            print("Search test:", answer.trace.totalDurationSeconds, answer.reply)
            if phrase.contains("weather") {
                XCTAssertEqual(answer.trace.toolCalls.first?.arguments["query"]?.stringValue, "current weather in singapore")
                XCTAssertEqual(answer.trace.modelCalls.count, 1)
                XCTAssertTrue(answer.reply.lowercased().contains("rain"))
            }
        }
    }

    func testDesktopPersonaUsesAgentToolsAndAnswers() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1",
                          "Requires the optional local Persona server")
        let tools = VoiceTestTools()
        let desktop = ToolLoop(backend: PersonaVoice.backend(), mcp: tools).voiceRoute()
        let loop = await desktop.current
        XCTAssertFalse(loop.needsCacheAnchor)
        _ = await loop.warmCallConversation()
        for (question, expected, tool) in [
            ("What's the capital of France?", "Paris", ""),
            ("Search the web for the current exhibition at the fictional Jasper Museum.", "Pearl", "web_search"),
            ("What is my project codename? Use your memory.", "Orchid", "sage_recall"),
            ("Check my SAGE memories. What is my project's codename?", "Orchid", "sage_recall")
        ] {
            let answer = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
                try await loop.run(transcript: question)
            }
            print("Voice agent:", tool, answer.trace.totalDurationSeconds, answer.reply)
            XCTAssertTrue(answer.reply.localizedCaseInsensitiveContains(expected))
            if !tool.isEmpty { XCTAssertTrue(answer.trace.toolNames.contains(tool)) }
        }
    }

    func testLivePersonaCall() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1",
                          "Requires the optional local Persona server")
        queue.beginCall("test")
        let calls = route(OllamaBackend(model: "unused"))
        try await calls.select(persona: true)
        let loop = await calls.current
        for question in ["Hey, how are you?", "I finally finished that long bike ride.",
                         "Please send me the ferry ticket PDF after we hang up."] {
            let start = Date()
            let answer = try await CallActionQueue.$current.withValue(.init(call: "test", turn: 1)) {
                try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
                    try await loop.run(transcript: question)
                }
            }
            print("Persona test:", Date().timeIntervalSince(start), answer.trace.toolNames, answer.reply)
            XCTAssertFalse(answer.reply.isEmpty)
            if question.contains("PDF") {
                XCTAssertEqual(queue.everything().count, 1)
                XCTAssertTrue(answer.trace.toolNames.contains("after_the_call"))
            } else {
                XCTAssertTrue(answer.trace.toolNames.isEmpty)
            }
        }
    }
}

// Only fixture results go to the real local model. No searches, memory writes or sends.
private struct VoiceTestTools: ToolProviding {
    func listTools() async throws -> [MCPTool] {
        ["web_search", "sage_recall"].map { name in
            MCPTool(name: name, description: name == "web_search" ? "Search the public web" : "Search personal memories",
                    inputSchema: .object(["type": .string("object"), "properties": .object([
                        "query": .object(["type": .string("string")])]), "required": .array([.string("query")])]))
        }
    }

    func call(name: String, arguments: [String: JSONValue]) async throws -> String {
        switch name {
        case "web_search":
            switch arguments["query"]?.stringValue {
            case "singapore": return "Singapore is an island country in Southeast Asia."
            case "current weather in singapore": return "Test weather station, Singapore: current conditions heavy rain."
            default: return "Jasper Museum current exhibition: Pearl Gardens."
            }
        case "sage_recall": return "The owner's project codename is Orchid."
        default: XCTFail("Unexpected tool"); return ""
        }
    }
}
