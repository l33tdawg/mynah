import XCTest
@testable import SageVoiceCore

// MARK: - Stubs

/// A backend that replays a scripted list of replies, one per call.
private final class ScriptedBackend: BrainBackend, @unchecked Sendable {
    var identifier = "scripted"
    let modelName = "stub-model"
    let isLocal = true

    private let lock = NSLock()
    private var script: [BrainReply]
    /// Every request the loop made, in order — this is what the tests assert on.
    private(set) var requests: [BrainRequest] = []

    init(_ script: [BrainReply]) {
        self.script = script
    }

    func isAvailable() async -> Bool { true }

    func complete(_ request: BrainRequest) async throws -> BrainReply {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        guard !script.isEmpty else {
            throw BrainBackendError.requestRejected("the stub ran out of scripted replies")
        }
        return script.removeFirst()
    }

    static func answering(_ text: String) -> BrainReply {
        BrainReply(
            model: "stub-model",
            message: .assistant(text),
            stopReason: .endTurn,
            usage: BrainUsage(inputTokens: 10, outputTokens: 5)
        )
    }

    /// One reply asking for several tools at once, which is what the
    /// per-iteration cap exists to bound.
    static func callingMany(_ name: String, count: Int) -> BrainReply {
        BrainReply(
            model: "stub-model",
            message: BrainMessage(
                role: .assistant,
                content: "",
                toolCalls: (0..<count).map {
                    BrainToolCall(id: "call_\($0)", name: name, arguments: [:])
                }
            ),
            stopReason: .toolUse,
            usage: BrainUsage(inputTokens: 10, outputTokens: 5)
        )
    }

    /// Cut off at the token ceiling with nothing usable in it — what a document
    /// too long for the budget actually looks like coming back.
    static func cutOff(_ text: String = "") -> BrainReply {
        BrainReply(
            model: "stub-model",
            message: .assistant(text),
            stopReason: .maxTokens,
            usage: BrainUsage(inputTokens: 10, outputTokens: 1024)
        )
    }

    static func calling(_ name: String, id: String = "call_1", arguments: [String: JSONValue] = [:]) -> BrainReply {
        BrainReply(
            model: "stub-model",
            message: BrainMessage(
                role: .assistant,
                content: "",
                toolCalls: [BrainToolCall(id: id, name: name, arguments: arguments)]
            ),
            stopReason: .toolUse,
            usage: BrainUsage(inputTokens: 10, outputTokens: 5)
        )
    }
}

/// A tool source backed by a dictionary, with a recorded call log.
private final class StubToolSource: ToolProviding, @unchecked Sendable {
    private let lock = NSLock()
    private let tools: [MCPTool]
    private let results: [String: String]
    private(set) var calls: [(name: String, arguments: [String: JSONValue])] = []

    init(toolNames: [String], results: [String: String] = [:]) {
        self.tools = toolNames.map {
            MCPTool(name: $0, description: "stub \($0)", inputSchema: .object(["type": .string("object")]))
        }
        self.results = results
    }

    func listTools() async throws -> [MCPTool] { tools }

    func call(name: String, arguments: [String: JSONValue]) async throws -> String {
        lock.lock()
        defer { lock.unlock() }
        calls.append((name, arguments))
        return results[name] ?? "ok"
    }
}

// MARK: - Tests

/// Tests for the agent loop itself.
///
/// These exist because `ToolLoop` had none: it was welded to a concrete
/// `MCPClient` that spawns a process, so exercising it required a live SAGE
/// install. Several of the behaviours below are fixes from an adversarial
/// review that until now were only argued for in a commit message.
final class ToolLoopTests: XCTestCase {

    private func makeLoop(
        backend: ScriptedBackend,
        tools: StubToolSource,
        configuration: ToolLoop.Configuration = ToolLoop.Configuration(allowedToolNames: [])
    ) -> ToolLoop {
        ToolLoop(backend: backend, mcp: tools, configuration: configuration)
    }

    func testOneOffBookingCannotBecomeDailyWork() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.calling("schedule_work", arguments: ["when": .string("every day at 8am"), "what": .string("Send booking")]),
            ScriptedBackend.calling("sage_task", arguments: ["content": .string("Booking 28 December 2026 08:00")]),
            ScriptedBackend.answering("Saved the reminder.")
        ])
        let tools = StubToolSource(toolNames: ["schedule_work", "sage_task"])
        _ = try await makeLoop(backend: backend, tools: tools).run(
            transcript: "Remind me about the booking on the morning of 28 December 2026 at 8am.")
        XCTAssertEqual(tools.calls.map(\.name), ["sage_task"])
    }

    func testUnconfirmedReplacementLeavesTheOriginalOpen() async throws {
        let context = CallTaskContext()
        await context.remember([.init(iteration: 1, name: "sage_task", arguments: [:],
            result: #"{"action":"created","memory_id":"old","task_status":"planned"}"#, failed: false, durationSeconds: 0)])
        let tools = StubToolSource(toolNames: ["sage_task", "sage_backlog", "after_the_call"],
            results: ["sage_backlog": #"{"tasks_by_domain":{"home":[{"memory_id":"old","content":"Dentist (Monday 28 December 2026, 3:00pm)"}]}}"#,
                      "sage_task": #"{"action":"existing","task_status":"dropped","memory_id":"closed"}"#])
        let loop = makeLoop(backend: ScriptedBackend([]), tools: tools)
        let result = try await CallSpeech.$current.withValue(CallSpeech(tasks: context) { _ in true }) {
            try await loop.run(transcript: "Actually, make it 4pm.")
        }
        XCTAssertEqual(tools.calls.map(\.name), ["sage_backlog", "sage_task"])
        XCTAssertNil(tools.calls.last?.arguments["memory_id"])
        XCTAssertTrue(result.reply.contains("left the original alone"))
    }

    func testVoiceTaskIDIsVerifiedBeforeLongBacklogIsTrimmed() async throws {
        let large = String(repeating: "long title ", count: 1200)
        let backlog = #"{"tasks_by_domain":{"home":[{"memory_id":"abc","content":"Dentist"},{"memory_id":"xyz","content":"\#(large)"}]}}"#
        for id in ["abc", "invented"] {
            let backend = ScriptedBackend([
                ScriptedBackend.calling("sage_backlog"),
                ScriptedBackend.calling("sage_task", arguments: ["memory_id": .string(id), "status": .string("done")]),
                ScriptedBackend.answering("I checked the task.")
            ])
            backend.identifier = PersonaVoice.provider.identifier
            let tools = StubToolSource(toolNames: ["sage_task", "sage_backlog"], results: ["sage_backlog": backlog])
            let loop = makeLoop(backend: backend, tools: tools)
            let result = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
                try await loop.run(transcript: "Mark my dentist appointment done.")
            }
            XCTAssertLessThan(try XCTUnwrap(result.trace.toolCalls.first).result.count, backlog.count)
            XCTAssertEqual(tools.calls.contains { $0.name == "sage_task" }, id == "abc")
        }
    }

    // MARK: What a backend is handed

    /// **A conversation sent to a backend must begin with a user turn.**
    ///
    /// Anthropic rejects a request whose first non-system message is an
    /// assistant one — "the first message must use the user role" — with a 400,
    /// and nothing downstream repairs it: `encodeMessages` merges adjacent
    /// same-role turns and no more, and there is no retry.
    ///
    /// The shape could not occur until 2.0.0-beta.6, because every history
    /// reaching `run` had been through `conversationOnly`, which always left a
    /// user turn first. Then `CallHistory.open(with:)` began starting a call at
    /// the sentence the caller heard — one assistant turn, alone, deliberately —
    /// and every //call on an Anthropic brain would have failed on its first
    /// request. `//call` is refused on a local brain, so that is every call
    /// those owners can make. Found by an adversarial sweep hours after it
    /// shipped; nothing in the suite would have caught it.
    func testABackendIsNeverHandedAConversationThatOpensWithTheAssistant() async throws {
        let backend = ScriptedBackend([ScriptedBackend.answering("Right, noted.")])
        let tools = StubToolSource(toolNames: ["sage_recall"])
        let loop = makeLoop(backend: backend, tools: tools)

        _ = try await loop.run(
            transcript: "I haven't picked it up yet",
            history: [BrainMessage.assistant("Morning. Have you picked the Cayenne up yet?")]
        )

        let sent = try XCTUnwrap(backend.requests.first).messages
        let conversation = sent.filter { $0.role != .system }
        XCTAssertEqual(
            conversation.first?.role, .user,
            "the first non-system turn is \(conversation.first?.role.rawValue ?? "none"); Anthropic 400s on that"
        )
    }

    /// **Hoisted, not dropped.** The opening is the thing the caller's first
    /// sentence answers — "I haven't picked it up yet" means nothing without it
    /// — so removing it to satisfy the role rule would trade a 400 for an
    /// appliance that does not know what it just asked.
    func testTheOpeningItSpokeFirstSurvivesIntoTheSystemPrompt() async throws {
        let backend = ScriptedBackend([ScriptedBackend.answering("Right, noted.")])
        let tools = StubToolSource(toolNames: ["sage_recall"])
        let loop = makeLoop(backend: backend, tools: tools)

        _ = try await loop.run(
            transcript: "I haven't picked it up yet",
            history: [BrainMessage.assistant("Morning. Have you picked the Cayenne up yet?")]
        )

        let sent = try XCTUnwrap(backend.requests.first).messages
        let system = sent.filter { $0.role == .system }.map(\.content).joined(separator: "\n")
        XCTAssertTrue(
            system.contains("Have you picked the Cayenne up yet?"),
            "the sentence the caller was answering was thrown away"
        )
    }

    /// An ordinary conversation is untouched — the hoist must not rewrite a
    /// history that was already legal, which is every history but a call's.
    func testAnOrdinaryConversationIsHandedOverUnchanged() async throws {
        let backend = ScriptedBackend([ScriptedBackend.answering("Right, noted.")])
        let tools = StubToolSource(toolNames: ["sage_recall"])
        let loop = makeLoop(backend: backend, tools: tools)

        _ = try await loop.run(
            transcript: "and the ferry?",
            history: [BrainMessage.user("what time is dinner"), BrainMessage.assistant("half seven")]
        )

        let sent = try XCTUnwrap(backend.requests.first).messages
        XCTAssertEqual(
            sent.filter { $0.role != .system }.map(\.content),
            ["what time is dinner", "half seven", WhereWeAre.stamp("and the ferry?")]
        )
    }

    // MARK: A refusal that is not true

    /// **The 4B's strongest wrong prior, caught and corrected.**
    ///
    /// Asked for a PDF report it answers "I cannot generate a PDF file directly
    /// as I am an AI text model" with `write_note` sitting unused in the
    /// catalogue. One correction and it does the thing.
    func testARefusalToMakeAFileIsCorrectedAndRetried() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.answering(
                "I cannot generate a PDF file directly as I am an AI text model without the "
                    + "capability to create or deliver downloadable documents like that. "
                    + "However, I can provide the information here so you can copy it into "
                    + "your own document editor."
            ),
            ScriptedBackend.calling("write_note"),
            ScriptedBackend.answering("Made it — the PDF is on its way.")
        ])
        let tools = StubToolSource(toolNames: ["write_note", "list_notes"])
        let loop = makeLoop(backend: backend, tools: tools)

        let result = try await loop.run(transcript: "compare X and Y and make me a pdf report")

        XCTAssertEqual(tools.calls.map(\.name), ["write_note"], "the correction did not land")
        XCTAssertEqual(result.trace.refusedToMakeAFile, 1)
        XCTAssertEqual(result.reply, "Made it — the PDF is on its way.")
    }

    /// Nowhere to put a file, so the refusal is the honest answer and ships.
    func testARefusalStandsWhereThereIsNoToolToMakeAFile() async throws {
        let refusal = "I cannot generate a PDF file directly as I am an AI text model."
        let backend = ScriptedBackend([ScriptedBackend.answering(refusal)])
        let tools = StubToolSource(toolNames: ["sage_recall"])
        let loop = makeLoop(backend: backend, tools: tools)

        let result = try await loop.run(transcript: "make me a pdf")

        XCTAssertEqual(result.reply, refusal)
        XCTAssertEqual(result.trace.refusedToMakeAFile, 0)
    }

    // MARK: The per-iteration tool cap

    /// Every tool call the model makes gets an answer, including the ones the
    /// cap refuses to run.
    ///
    /// The assistant message carries all of them. Running three of five and
    /// appending three results leaves a conversation the API rejects outright —
    /// "an assistant message with tool_calls must be followed by tool messages
    /// responding to each tool_call_id" — and because the failure is in the
    /// history rather than the request, every later turn in that thread fails
    /// the same way. Observed live as "Something went wrong talking to the
    /// model" in reply to an ordinary voice note.
    func testCappedToolCallsStillGetAResult() async throws {
        let asked = ToolLoop.maximumToolCallsPerIteration + 2
        let backend = ScriptedBackend([
            ScriptedBackend.callingMany("remember", count: asked),
            ScriptedBackend.answering("Done.")
        ])
        let tools = StubToolSource(toolNames: ["remember"], results: ["remember": "ok"])

        let result = try await makeLoop(backend: backend, tools: tools).run(transcript: "do it all")

        let answered = result.messages.filter { $0.role == .tool }.count
        XCTAssertEqual(
            answered, asked,
            "the model asked for \(asked) tools and \(answered) got results; an assistant "
                + "message with unanswered tool_calls poisons every later turn in the thread"
        )
        XCTAssertEqual(result.trace.droppedToolCalls, asked - ToolLoop.maximumToolCallsPerIteration)
    }

    /// The dropped ones must say why, rather than looking like an empty result.
    ///
    /// A stub saying nothing tells the model the tool is empty; this tells it
    /// the call was refused for volume, which is the difference between asking
    /// again and concluding there is nothing there.
    func testARefusedToolCallSaysItWasNotRun() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.callingMany("remember", count: ToolLoop.maximumToolCallsPerIteration + 1),
            ScriptedBackend.answering("Done.")
        ])
        let tools = StubToolSource(toolNames: ["remember"], results: ["remember": "ok"])

        let result = try await makeLoop(backend: backend, tools: tools).run(transcript: "do it all")

        let refused = result.messages.filter { $0.role == .tool && $0.content.contains("Not run") }
        XCTAssertEqual(refused.count, 1, "the dropped call was answered with something else")
    }

    // MARK: Prompt-cache stability

    /// The catalogue must come back in the same order every time, whatever
    /// order the server sent it in.
    ///
    /// This is a latency test wearing a correctness test's clothes. SAGE builds
    /// `tools/list` by iterating a Go map, which Go randomises on purpose — so
    /// the same 14 tools arrive shuffled on every fetch. Those schemas are
    /// rendered into the front of the prompt, so a reshuffle changes the prompt
    /// from roughly its first token, llama.cpp's prefix cache matches nothing,
    /// and the appliance re-prefills ~3,500 tokens at about 16 seconds a go.
    /// Measured in `ollama.log`: `matched=3012` cost 0.4 s, `matched=1` cost
    /// 16.4 s, on prompts of the same size.
    func testCatalogueOrderIsStableRegardlessOfServerOrder() async throws {
        let names = ["sage_recall", "sage_remember", "sage_task", "web_search"]
        let forward = StubToolSource(toolNames: names)
        let reversed = StubToolSource(toolNames: names.reversed())

        let fromForward = try await makeLoop(backend: ScriptedBackend([]), tools: forward)
            .availableTools().map(\.name)
        let fromReversed = try await makeLoop(backend: ScriptedBackend([]), tools: reversed)
            .availableTools().map(\.name)

        XCTAssertEqual(fromForward, fromReversed, "a reshuffled server reply must not reshuffle the prompt")
        XCTAssertEqual(fromForward, names.sorted())
    }

    // MARK: Knowing what day it is

    /// Today's date, worked out in the test rather than by the code under test.
    private var todayInWords: String {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_GB")
        day.dateFormat = "EEEE d MMMM yyyy"
        return day.string(from: Date())
    }

    /// **The guard for the bug, and it reads the wire on purpose.**
    ///
    /// `WhereWeAre` was written to put the date in front of the model and was
    /// never called by anything — so a test of its formatting would have passed
    /// every day the appliance was getting the date wrong. The only assertion
    /// worth making is about the bytes the backend received.
    func testTheTurnTheModelSeesIsStampedWithTodaysDate() async throws {
        let backend = ScriptedBackend([ScriptedBackend.answering("Nothing due today.")])
        let tools = StubToolSource(toolNames: ["sage_task"])
        let loop = makeLoop(backend: backend, tools: tools)

        _ = try await loop.run(transcript: "whats on our todo list today ?")

        let sent = try XCTUnwrap(backend.requests.first)
        let asked = try XCTUnwrap(sent.messages.last(where: { $0.role == .user })?.content)
        XCTAssertTrue(asked.contains(todayInWords), "the model was not told what day it is: \(asked)")
        XCTAssertTrue(asked.hasSuffix("whats on our todo list today ?"), asked)
    }

    /// The stamp goes on every turn, not just the first — a daemon that builds
    /// its prompt once and runs for a week is the case this exists for.
    func testEveryTurnIsStampedAfresh() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.answering("one"),
            ScriptedBackend.answering("two")
        ])
        let tools = StubToolSource(toolNames: ["sage_task"])
        let loop = makeLoop(backend: backend, tools: tools)

        _ = try await loop.run(transcript: "first")
        _ = try await loop.run(transcript: "second")

        XCTAssertEqual(backend.requests.count, 2)
        for request in backend.requests {
            let asked = try XCTUnwrap(request.messages.last(where: { $0.role == .user })?.content)
            XCTAssertTrue(asked.contains(todayInWords), asked)
        }
    }

    /// **The clock must stay out of the system prompt**, which is what
    /// `warmUp()` and `anchorPromptCache()` replay to plant a cache checkpoint.
    /// A per-minute string anywhere in that prefix invalidates the checkpoint on
    /// every turn — measured at 11.4s of recomputation for ten new tokens. The
    /// place belongs there; the moment does not.
    func testTheSystemPromptSaysWhereWeAreAndNotWhenItIs() async throws {
        let backend = ScriptedBackend([ScriptedBackend.answering("ok")])
        let tools = StubToolSource(toolNames: ["sage_task"])
        let loop = makeLoop(backend: backend, tools: tools)

        _ = try await loop.run(transcript: "hello")

        let sent = try XCTUnwrap(backend.requests.first)
        let system = try XCTUnwrap(sent.messages.first(where: { $0.role == .system })?.content)
        XCTAssertTrue(system.contains("WHERE YOU ARE"), "the prompt does not say where the appliance is")
        XCTAssertFalse(system.contains("Right now it is"), "the clock leaked into the cached prefix")
        XCTAssertEqual(system, loop.systemPrompt, "warm-up and turns must send the same prefix")
    }

    /// The allowlist path must sort too — it is the one the appliance runs.
    func testAllowlistedCatalogueIsAlsoStablyOrdered() async throws {
        let tools = StubToolSource(toolNames: ["web_search", "sage_task", "sage_recall", "sage_forget"])
        let loop = makeLoop(
            backend: ScriptedBackend([]),
            tools: tools,
            configuration: ToolLoop.Configuration(allowedToolNames: ["sage_recall", "sage_task", "web_search"])
        )

        let names = try await loop.availableTools().map(\.name)
        XCTAssertEqual(names, ["sage_recall", "sage_task", "web_search"])
    }

    // MARK: Allowlist

    /// Falling back to the full catalogue when the allowlist matches nothing is
    /// the worst available response: routing accuracy roughly halves at 27
    /// tools (measured 5-6/12 vs 12/12 curated), so the model would be least
    /// reliable exactly when its blast radius is widest — and the wider set
    /// contains irreversible verbs driven by an ASR transcript that may
    /// contain mishearings.
    func testAllowlistMatchingNothingFailsClosed() async {
        let tools = StubToolSource(toolNames: ["renamed_tool_a", "renamed_tool_b"])
        let loop = makeLoop(
            backend: ScriptedBackend([]),
            tools: tools,
            configuration: ToolLoop.Configuration(allowedToolNames: ["sage_inbox", "sage_pipe"])
        )

        do {
            _ = try await loop.availableTools()
            XCTFail("expected the loop to refuse rather than widen the catalogue")
        } catch let error as ToolLoopError {
            guard case .toolAllowlistMatchedNothing(let expected, let published) = error else {
                return XCTFail("wrong case: \(error)")
            }
            XCTAssertEqual(expected, ["sage_inbox", "sage_pipe"])
            XCTAssertEqual(published, ["renamed_tool_a", "renamed_tool_b"])
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testAllowlistFiltersToTheCuratedSubset() async throws {
        let tools = StubToolSource(toolNames: ["sage_inbox", "sage_forget", "sage_pipe"])
        let loop = makeLoop(
            backend: ScriptedBackend([]),
            tools: tools,
            configuration: ToolLoop.Configuration(allowedToolNames: ["sage_inbox", "sage_pipe"])
        )
        let offered = try await loop.availableTools().map(\.name).sorted()
        XCTAssertEqual(offered, ["sage_inbox", "sage_pipe"])
        XCTAssertFalse(offered.contains("sage_forget"), "an irreversible verb must stay out")
    }

    // MARK: Forced summary

    /// Internal retries are instructions from the loop to the model, not words
    /// the owner typed. The WhatsApp thread that exposed this persisted both
    /// the correction and the model's rejected draft, then treated that
    /// poisoned history as evidence that two real message ids were invented.
    func testRetryControlMessagesAndRejectedDraftsAreNotReturnedAsConversationHistory() async throws {
        let rejected = "Sent — message msg-real-123 was delivered."
        let delivered = "I can’t verify that send from this thread yet."
        let backend = ScriptedBackend([
            ScriptedBackend.answering(rejected),
            ScriptedBackend.answering(delivered)
        ])
        let loop = makeLoop(backend: backend, tools: StubToolSource(toolNames: ["sage_recall"]))

        let result = try await loop.run(transcript: "check your sent items")
        let remembered = VoiceBridgeDaemon.conversationOnly(result.messages)

        XCTAssertEqual(result.reply, delivered)
        XCTAssertEqual(
            remembered,
            [.user("check your sent items"), .assistant(delivered)],
            "only the owner’s request and the reply actually delivered to them belong in history"
        )
        XCTAssertFalse(result.messages.contains { $0.content == ToolLoop.unbackedClaimCorrection })
        XCTAssertFalse(result.messages.contains { $0.content == rejected })
    }

    /// Sent-message history is the authoritative answer to "did they reply?".
    /// Reading it must never be confused with sending the request again.
    func testSentItemCheckReadsOutboxWithoutSendingASecondMessage() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.calling(
                "sage_message_history",
                arguments: ["folder": .string("outbox")]
            ),
            ScriptedBackend.answering("Both replies are attached to msg-real-123 and msg-real-456.")
        ])
        let tools = StubToolSource(
            toolNames: ["sage_message_history", "sage_message_send"],
            results: ["sage_message_history": #"{"messages":[{"message_id":"msg-real-123","status":"answered"},{"message_id":"msg-real-456","status":"answered"}]}"#]
        )
        let loop = makeLoop(backend: backend, tools: tools)

        let result = try await loop.run(transcript: "check your sent items — did they reply?")

        XCTAssertEqual(result.reply, "Both replies are attached to msg-real-123 and msg-real-456.")
        XCTAssertEqual(tools.calls.map(\.name), ["sage_message_history"])
        XCTAssertEqual(tools.calls.first?.arguments["folder"], .string("outbox"))
    }

    /// The forced-summary turn is an instruction to stop calling tools. It must
    /// not be persisted: leaving a standing "answer without tools" user turn in
    /// the history means the next thing the owner asks gets answered from
    /// nothing instead of hitting SAGE.
    func testForcedSummaryTurnIsNotPersistedIntoTheReturnedHistory() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.calling("sage_inbox"),
            ScriptedBackend.answering("You have three items.")
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"], results: ["sage_inbox": "3 items"])
        let loop = makeLoop(
            backend: backend,
            tools: tools,
            configuration: ToolLoop.Configuration(maxIterations: 1, allowedToolNames: [])
        )

        let result = try await loop.run(transcript: "check my inbox")

        XCTAssertEqual(result.reply, "You have three items.")
        XCTAssertFalse(
            result.messages.contains { $0.content == BrainPrompts.forcedSummary },
            "the control message leaked into the history the caller replays"
        )
        // It must still have been *sent*, just not kept.
        XCTAssertTrue(
            backend.requests.last?.messages.contains { $0.content == BrainPrompts.forcedSummary } == true,
            "the wrap-up turn was never actually sent"
        )
    }

    /// The wrap-up turn must withhold tools, or the model can just call more.
    func testForcedSummaryWithholdsTools() async throws {
        let backend = ScriptedBackend([ScriptedBackend.calling("sage_inbox"), ScriptedBackend.answering("Three items.")])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(
            backend: backend,
            tools: tools,
            configuration: ToolLoop.Configuration(maxIterations: 1, allowedToolNames: [])
        )

        _ = try await loop.run(transcript: "check my inbox")

        XCTAssertFalse(backend.requests[0].tools.isEmpty, "the first turn should offer tools")
        XCTAssertTrue(backend.requests[1].tools.isEmpty, "the wrap-up turn must withhold them")
    }

    // MARK: Iteration cap

    func testHittingTheIterationCapIsRecordedInTheTrace() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.calling("sage_inbox", id: "c1"),
            ScriptedBackend.calling("sage_inbox", id: "c2"),
            ScriptedBackend.answering("Three items.")
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(
            backend: backend,
            tools: tools,
            configuration: ToolLoop.Configuration(maxIterations: 2, allowedToolNames: [])
        )

        let result = try await loop.run(transcript: "check my inbox")

        XCTAssertTrue(result.trace.hitIterationCap)
        XCTAssertEqual(result.trace.iterations, 2)
        XCTAssertEqual(tools.calls.count, 2, "the loop must stop calling tools at the cap")
    }

    // MARK: Hallucinated tools

    /// A model that invents a tool name recovers if you tell it what it has.
    /// Throwing would end the turn in silence instead.
    func testHallucinatedToolNameIsFedBackAsAnErrorRatherThanThrown() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.calling("sage_send_email"),
            ScriptedBackend.answering("I can't send email, but your inbox has three items.")
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(backend: backend, tools: tools)

        let result = try await loop.run(transcript: "email the mini")

        XCTAssertTrue(tools.calls.isEmpty, "an unknown tool must never reach the tool source")
        XCTAssertEqual(result.trace.toolCalls.count, 1)
        XCTAssertTrue(result.trace.toolCalls[0].failed)
        XCTAssertTrue(result.trace.toolCalls[0].result.contains("no tool named"), result.trace.toolCalls[0].result)
        XCTAssertFalse(result.reply.isEmpty, "the turn must still produce something speakable")
    }

    // MARK: Tool results

    /// A 4B model's context is not the place for a 40 KB memory dump.
    func testOversizedToolResultsAreTruncatedBeforeGoingBackToTheModel() async throws {
        let dump = String(repeating: "m", count: 40_000)
        let backend = ScriptedBackend([ScriptedBackend.calling("sage_recall"), ScriptedBackend.answering("Summarised.")])
        let tools = StubToolSource(toolNames: ["sage_recall"], results: ["sage_recall": dump])
        let loop = makeLoop(
            backend: backend,
            tools: tools,
            configuration: ToolLoop.Configuration(maxToolResultCharacters: 500, allowedToolNames: [])
        )

        _ = try await loop.run(transcript: "what do you remember")

        let sent = try XCTUnwrap(backend.requests.last?.messages.first { $0.role == .tool })
        XCTAssertLessThan(sent.content.count, 700, "the dump reached the model nearly whole")
        XCTAssertTrue(sent.content.contains("truncated"), "truncation must be visible to the model")
    }

    /// Anthropic and OpenAI match a result to its request by id. Dropping the
    /// id here would surface as a 400 from those providers and nowhere else.
    func testToolCallIDIsCarriedOntoTheResultMessage() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.calling("sage_inbox", id: "toolu_abc"),
            ScriptedBackend.answering("Three items.")
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(backend: backend, tools: tools)

        _ = try await loop.run(transcript: "check my inbox")

        let result = try XCTUnwrap(backend.requests.last?.messages.first { $0.role == .tool })
        XCTAssertEqual(result.toolCallID, "toolu_abc")
        XCTAssertEqual(result.toolName, "sage_inbox")
    }

    /// A tool that throws must be reported to the model, not up the stack: the
    /// owner is waiting on a spoken answer and "SAGE said no" is one.
    func testToolFailureIsReportedToTheModelRatherThanEndingTheTurn() async throws {
        struct RefusingSource: ToolProviding {
            func listTools() async throws -> [MCPTool] {
                [MCPTool(name: "sage_pipe", description: "", inputSchema: .object([:]))]
            }
            func call(name: String, arguments: [String: JSONValue]) async throws -> String {
                throw MCPClientError.toolFailed(name, "scope grant required")
            }
        }
        let backend = ScriptedBackend([
            ScriptedBackend.calling("sage_pipe"),
            ScriptedBackend.answering("I don't have permission to message that agent.")
        ])
        let loop = ToolLoop(
            backend: backend,
            mcp: RefusingSource(),
            configuration: ToolLoop.Configuration(allowedToolNames: [])
        )

        let result = try await loop.run(transcript: "tell the mini to stand up")

        XCTAssertTrue(result.trace.toolCalls[0].failed)
        XCTAssertTrue(result.trace.toolCalls[0].result.contains("scope grant"), result.trace.toolCalls[0].result)
        XCTAssertEqual(result.reply, "I don't have permission to message that agent.")
    }

    // MARK: Conversation continuity

    /// The history handed back must be replayable as `history` on the next turn.
    func testReturnedHistoryOmitsTheSystemPromptSoItCanBeReplayed() async throws {
        let backend = ScriptedBackend([ScriptedBackend.answering("Three items."), ScriptedBackend.answering("Two now.")])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(backend: backend, tools: tools)

        let first = try await loop.run(transcript: "check my inbox")
        _ = try await loop.run(transcript: "and now?", history: Array(first.messages.dropFirst()))

        let systemTurns = backend.requests[1].messages.filter { $0.role == .system }
        XCTAssertEqual(systemTurns.count, 1, "replaying history must not duplicate the system prompt")
        XCTAssertEqual(systemTurns.first?.content, loop.systemPrompt)
        XCTAssertTrue(
            systemTurns.first?.content.hasPrefix(BrainPrompts.voiceAgentManager) == true,
            "the base prompt must still be the prefix, or nothing that was warmed matches"
        )
    }

    /// **The stamp must not accumulate.** What `run` hands back is what the
    /// caller replays, and a turn from an hour ago still saying "right now it
    /// is" is a false sentence in the present tense. Several of them and the
    /// model chooses which moment it is in — which is the original bug coming
    /// back through the other door.
    func testAReplayedTurnCarriesNoStaleClock() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.answering("Three items."),
            ScriptedBackend.answering("Two now.")
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(backend: backend, tools: tools)

        let first = try await loop.run(transcript: "check my inbox")
        XCTAssertFalse(
            first.messages.contains { $0.content.contains("Right now it is") },
            "the stamp was handed back to the caller"
        )

        _ = try await loop.run(transcript: "and now?", history: Array(first.messages.dropFirst()))

        let second = backend.requests[1].messages
        let stamped = second.filter { $0.content.contains("Right now it is") }
        XCTAssertEqual(stamped.count, 1, "exactly one turn may claim to be now")
        XCTAssertEqual(stamped.first?.content, second.last?.content, "and it must be this one")
    }

    // MARK: Empty replies

    /// Reasoning-only output with nothing speakable is a failure, not a reply
    /// of "". Dead air with no error logged is the worst outcome.
    func testAReplyWithNothingSpeakableThrows() async {
        let backend = ScriptedBackend([
            ScriptedBackend.answering("<think>hmm, let me consider that</think>"),
            ScriptedBackend.answering("<think>still thinking</think>")
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(backend: backend, tools: tools)

        do {
            _ = try await loop.run(transcript: "check my inbox")
            XCTFail("expected .emptyReply")
        } catch let error as ToolLoopError {
            XCTAssertEqual(error, .emptyReply)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// **Empty because it ran out of room is not empty because it had nothing
    /// to say**, and only one of those is the owner's to fix.
    ///
    /// Both used to throw `emptyReply`, whose owner-facing sentence is "try
    /// asking it a different way — it does better with a whole sentence than a
    /// couple of words". Told that after asking, in a full sentence, for a
    /// researched PDF, the owner goes and rewrites the one thing that was never
    /// at fault.
    func testATurnCutOffAtTheTokenCeilingSaysSoRatherThanBlamingTheQuestion() async {
        let backend = ScriptedBackend([
            ScriptedBackend.cutOff("<think>right, the report needs six sections"),
            ScriptedBackend.cutOff()
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(backend: backend, tools: tools)

        do {
            _ = try await loop.run(transcript: "research EDR tools and make me a PDF")
            XCTFail("expected .replyRanLong")
        } catch let error as ToolLoopError {
            XCTAssertEqual(error, .replyRanLong)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// Reasoning must never be spoken, even when the model emits it inline.
    func testReasoningIsStrippedFromTheSpokenReply() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.answering("<think>the owner means the mini</think>You have three items.")
        ])
        let tools = StubToolSource(toolNames: ["sage_inbox"])
        let loop = makeLoop(backend: backend, tools: tools)

        let result = try await loop.run(transcript: "check my inbox")
        XCTAssertEqual(result.reply, "You have three items.")
    }

    /// An empty catalogue means the brain has nothing to drive; say so rather
    /// than letting the model improvise answers about the owner's agents.
    func testNoToolsIsAnError() async {
        let loop = makeLoop(backend: ScriptedBackend([]), tools: StubToolSource(toolNames: []))
        do {
            _ = try await loop.run(transcript: "check my inbox")
            XCTFail("expected .noTools")
        } catch let error as ToolLoopError {
            XCTAssertEqual(error, .noTools)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    // MARK: Promises that are not answers

    /// A reply that announces a tool call and makes none must not end the turn.
    ///
    /// Observed live on 1.1.0: `qwen3.5:4b` answered "are you connected to
    /// sage?" with "…Let me verify my direct memory and task storage:" and
    /// called nothing. The log recorded a clean `1 iters, tools: none` turn —
    /// no error, no timeout — because a reply with no tool calls was the loop's
    /// definition of finished. The owner saw the promise and waited for a
    /// second message that was never coming.
    func testAPromiseWithNoToolCallIsNotTheAnswer() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.answering("Let me check your agent identity:"),
            ScriptedBackend.answering("You are connected as sage-voice-bridge-agent.")
        ])
        let tools = StubToolSource(toolNames: ["sage_status"])

        let result = try await makeLoop(backend: backend, tools: tools).run(transcript: "are you connected?")

        XCTAssertEqual(
            result.reply, "You are connected as sage-voice-bridge-agent.",
            "the loop spoke the promise instead of asking the model again"
        )
        XCTAssertEqual(result.trace.unfulfilledPromises, 1)
    }

    /// Past the retry budget the wrap-up answers, and it answers with no tools.
    ///
    /// A model that promises every time would otherwise spend the whole turn —
    /// 40–60 s per call on the appliance — discovering that. The wrap-up has no
    /// tools attached, so it cannot promise a call it would then have to make.
    func testARepeatedPromiseFallsThroughToTheToollessWrapUp() async throws {
        let promises = Array(
            repeating: ScriptedBackend.answering("Let me look that up:"),
            count: ToolLoop.maximumPromiseRetries + 1
        )
        let backend = ScriptedBackend(promises + [ScriptedBackend.answering("You have two open tasks.")])
        let tools = StubToolSource(toolNames: ["sage_backlog"])

        let result = try await makeLoop(backend: backend, tools: tools).run(transcript: "what are my tasks?")

        XCTAssertEqual(result.reply, "You have two open tasks.")
        XCTAssertEqual(result.trace.unfulfilledPromises, ToolLoop.maximumPromiseRetries + 1)
        XCTAssertEqual(
            backend.requests.last?.tools.count, 0,
            "the wrap-up must run with no tools, or it can promise all over again"
        )
    }

    /// The trailing colon is the whole test, so an ordinary answer must survive.
    ///
    /// The rule is deliberately narrow. Rejecting replies that merely *open*
    /// with "Let me…" would swallow "Let me know if you want the full list.",
    /// which is a perfectly good last sentence.
    func testAnOrdinaryAnswerIsNotTreatedAsAPromise() async throws {
        let backend = ScriptedBackend([
            ScriptedBackend.answering("Let me know if you want the full list.")
        ])
        let tools = StubToolSource(toolNames: ["sage_backlog"])

        let result = try await makeLoop(backend: backend, tools: tools).run(transcript: "anything else?")

        XCTAssertEqual(result.reply, "Let me know if you want the full list.")
        XCTAssertEqual(result.trace.unfulfilledPromises, 0)
        XCTAssertEqual(result.trace.modelCalls.count, 1, "a finished answer must not cost a second call")
    }

    /// The predicate itself, at the boundary.
    func testPromiseDetectionIsAboutTheTrailingColon() {
        XCTAssertTrue(ToolLoop.readsAsUnfulfilledPromise("Let me check your tasks:"))
        XCTAssertTrue(ToolLoop.readsAsUnfulfilledPromise("Checking now:\n  "))
        XCTAssertFalse(ToolLoop.readsAsUnfulfilledPromise("You have two tasks."))
        XCTAssertFalse(ToolLoop.readsAsUnfulfilledPromise(""))
        XCTAssertFalse(ToolLoop.readsAsUnfulfilledPromise("   "))
    }
}

/// Regression tests for the conversation-history bug found on the live
/// appliance: after one tool call, later turns stopped calling tools at all and
/// recycled the previous answer.
final class DaemonHistoryTests: XCTestCase {

    /// Observed on the Mini: turn 2 called `sage_federation` and answered;
    /// turns 3-5 called NO tools and reused that answer — including for
    /// "Can you save a memory?", which should have written one. With last
    /// turn's tool output in context a 4B model answers from it instead of
    /// asking again, so the appliance goes stale exactly when the SAGE node
    /// changes — which is the entire job of an agent manager.
    func testToolCallsAndResultsAreNotCarriedIntoTheNextTurn() {
        let finished: [BrainMessage] = [
            .system("prompt"),
            .user("Are you connected to sage?"),
            BrainMessage(role: .assistant, content: "", toolCalls: [
                BrainToolCall(id: "c1", name: "sage_federation", arguments: [:])
            ]),
            .toolResult(name: "sage_federation", content: "{\"peers\":0}", id: "c1"),
            .assistant("You're connected; federation shows zero peers.")
        ]

        let carried = VoiceBridgeDaemon.conversationOnly(finished)

        XCTAssertEqual(carried.map(\.role), [.user, .assistant])
        XCTAssertFalse(
            carried.contains { !$0.toolCalls.isEmpty },
            "a stale tool call must not reach the next turn"
        )
        XCTAssertFalse(
            carried.contains { $0.role == .tool },
            "a stale tool RESULT must not reach the next turn"
        )
        XCTAssertFalse(
            carried.contains { $0.content.contains("{\"peers\"") },
            "the raw tool payload must not reach the next turn"
        )
        XCTAssertEqual(carried.last?.content, "You're connected; federation shows zero peers.")
    }

    /// The system prompt is prepended fresh by ToolLoop every turn; carrying it
    /// would duplicate it.
    func testSystemPromptIsNotCarried() {
        let carried = VoiceBridgeDaemon.conversationOnly([.system("prompt"), .user("hi")])
        XCTAssertEqual(carried.count, 1)
        XCTAssertEqual(carried.first?.role, .user)
    }

    /// The estimate quoted to the owner must ignore a single slow outlier.
    func testDurationEstimateUsesMedianNotMean() {
        var estimator = TurnDurationEstimator()
        [20.0, 22.0, 21.0, 300.0].forEach { estimator.record($0) }
        let typical = estimator.typicalSeconds ?? 0
        XCTAssertLessThan(typical, 60, "one 300s recall must not make every reply promise minutes")
    }

    /// Under ten seconds, an estimate is noise — the answer arrives before the
    /// owner finishes reading it.
    func testNoDurationHintForFastTurns() {
        XCTAssertNil(WaitingPhrases.durationHint(4))
        XCTAssertNotNil(WaitingPhrases.durationHint(25))
    }

    func testPhrasePoolIsLargeAndUnique() {
        XCTAssertGreaterThanOrEqual(WaitingPhrases.all.count, 100)
        XCTAssertEqual(Set(WaitingPhrases.all).count, WaitingPhrases.all.count, "duplicates")
    }
}

/// Two defaults that are product decisions rather than implementation details,
/// both made after watching the appliance be used from Note-to-Self.
final class DaemonPresentationTests: XCTestCase {

    /// Signal draws Note-to-Self as a single column of the owner's own bubbles,
    /// so an acknowledgement is not reassurance — it is a third identical blue
    /// bubble between the question and the answer.
    func testAcknowledgementsAreOffByDefault() {
        XCTAssertFalse(VoiceBridgeDaemon.Configuration().sendsThinkingAcknowledgement)
    }

    /// The only thing that can distinguish speaker from appliance in a
    /// one-sided thread is the text itself.
    func testRepliesAreMarkedAsComingFromTheAppliance() {
        let prefix = VoiceBridgeDaemon.Configuration().replyPrefix
        XCTAssertFalse(prefix.isEmpty)
        XCTAssertTrue(prefix.hasSuffix(" "), "the marker must not run into the first word")
    }

    /// Kept switchable rather than deleted: on a thread with a real second
    /// party the original argument for acknowledgements comes back.
    func testAcknowledgementsCanStillBeTurnedOn() {
        let configuration = VoiceBridgeDaemon.Configuration(sendsThinkingAcknowledgement: true)
        XCTAssertTrue(configuration.sendsThinkingAcknowledgement)
    }
}

// MARK: - Links the owner can actually tap

/// Signal renders plain text and linkifies bare URLs; it does not parse
/// markdown. These are the exact replies that failed on the appliance.
final class SpeakableLinkTests: XCTestCase {

    /// The real one. A maps link, on a phone, that could not be tapped.
    func testMarkdownMapsLinkBecomesATappableEncodedURL() {
        let raw = "Here's a direct Google Maps link: "
            + "[Google Maps](https://www.google.com/maps/search/?query=日枝あかさか+山王茶寮)"
        let spoken = ToolLoop.speakable(raw)

        XCTAssertFalse(spoken.contains("[Google Maps]"), "markdown wrapper must go — Signal cannot parse it")
        XCTAssertFalse(spoken.contains("]("), "no markdown link syntax may survive")
        XCTAssertTrue(spoken.contains("https://www.google.com/maps/search/?query="))
        XCTAssertFalse(
            spoken.contains("日"),
            "raw non-ASCII in a URL truncates Signal's linkifier mid-address"
        )
        XCTAssertTrue(spoken.contains("%E6%97%A5"), "Japanese must survive as percent-encoded UTF-8")
        // The `+` is a legal query separator and must NOT be encoded away.
        XCTAssertTrue(spoken.contains("+"))
    }

    /// A URL the model wrote without markdown still needs encoding.
    func testBareURLWithNonASCIIIsEncoded() {
        let spoken = ToolLoop.speakable("Try https://example.com/search?q=山王茶寮 for more.")
        XCTAssertTrue(spoken.contains("%E5%B1%B1"))
        XCTAssertTrue(spoken.hasSuffix("for more."))
    }

    /// An already-encoded URL must not be encoded twice into nonsense.
    func testAlreadyEncodedURLIsLeftAlone() {
        let url = "https://www.google.com/maps/search/?query=%E5%B1%B1%E7%8E%8B"
        XCTAssertTrue(ToolLoop.speakable("See \(url)").contains(url))
    }

    /// Ordinary ASCII links must pass through untouched.
    func testPlainURLIsUnchanged() {
        let url = "https://github.com/l33tdawg/sage"
        XCTAssertTrue(ToolLoop.speakable("Repo: \(url)").contains(url))
    }
}

// MARK: - What the log can answer afterwards

/// A turn's record has to say what its *acting* calls returned.
///
/// On 2 August the owner asked Mynah to message another agent. It said *"I've
/// sent a message to the Sage Voice Bridge agent — the pipeline is now
/// pending."* The message was in neither agent's inbox afterwards, and the log
/// line for that turn read `tools: sage_find_agent,sage_pipe` and nothing else
/// — so there was no way to tell whether the node had refused it, whether it
/// had gone somewhere unexpected, or whether the model had simply narrated an
/// intention. A log that cannot answer "did it send" about a send is not a log.
final class ToolTraceReceiptTests: XCTestCase {

    private func call(_ name: String, result: String, failed: Bool = false) -> ToolCallRecord {
        ToolCallRecord(
            iteration: 1,
            name: name,
            arguments: [:],
            result: result,
            failed: failed,
            durationSeconds: 0.1
        )
    }

    private func trace(_ calls: [ToolCallRecord]) -> ToolLoopTrace {
        ToolLoopTrace(
            model: "qwen3.5:4b",
            iterations: 2,
            modelCalls: [],
            toolCalls: calls,
            toolsOffered: 14,
            hitIterationCap: false,
            hitDeadline: false,
            totalDurationSeconds: 8.0
        )
    }

    func testASendRecordsWhatItWasTold() {
        let summary = trace([call("sage_pipe", result: "Error: recipient is not accepting work")])
            .summary

        XCTAssertTrue(summary.contains("sage_pipe -> Error: recipient is not accepting work"), summary)
    }

    func testASuccessfulSendIsRecordedToo() {
        // Not only failures. "It said it sent and here is the pipe id" is the
        // half that makes a later "no it did not" checkable.
        let summary = trace([call("sage_pipe", result: "{\"pipe_id\":\"p-99\"}")]).summary

        XCTAssertTrue(summary.contains("p-99"), summary)
    }

    func testReadsAreNotRecited() {
        // A read evidences itself: a recall that failed produces an answer with
        // no memories in it. Logging every retrieved memory would bury the line
        // that matters.
        let summary = trace([call("sage_recall", result: String(repeating: "memory. ", count: 50))])
            .summary

        XCTAssertFalse(summary.contains("memory."), summary)
        XCTAssertTrue(summary.contains("tools: sage_recall"), summary)
    }

    func testAFailedReadIsStillRecorded() {
        let summary = trace([call("sage_recall", result: "Error: vault is locked", failed: true)])
            .summary

        XCTAssertTrue(summary.contains("vault is locked"), summary)
    }

    func testATurnThatOnlyReadsKeepsItsOneLine() {
        let summary = trace([call("sage_backlog", result: "{\"total_open\": 3}")]).summary

        XCTAssertFalse(summary.contains("|"), summary)
    }

    func testAReceiptCannotRunAway() {
        let summary = trace([call("sage_pipe", result: String(repeating: "x", count: 5_000))]).summary

        XCTAssertLessThan(summary.count, 400, "one turn is one readable line")
    }
}

// MARK: - A blank turn is not a turn

/// **"Mynah couldn't finish that", twice in a row, and asking again could not
/// help.**
///
/// The owner asked *"can you add dates to the appointments please"* and got the
/// failure card both times. From the log:
///
///     turn failed: Model rejected the request:
///     Invalid assistant message: content or tool_calls must be set
///
/// That is the provider's 400, not a fault on this Mac — and not something the
/// "Ask again" button can fix, because the retry rebuilds the same history and
/// is refused identically. Which is exactly what he saw.
///
/// The model returned an assistant turn with no sentence and no tool call.
/// Empty responses happen. The bug was that the loop appended one and then sent
/// it back, and every path re-sends `messages` — so a single blank response
/// poisoned the rest of the turn.
final class BlankAssistantTurnTests: XCTestCase {

    private static func blank() -> BrainReply {
        BrainReply(
            model: "stub-model",
            message: BrainMessage(role: .assistant, content: "", toolCalls: []),
            stopReason: .endTurn,
            usage: BrainUsage(inputTokens: 10, outputTokens: 0)
        )
    }

    /// The heart of it: nothing empty may reach the next request.
    func testABlankResponseNeverGoesBackToTheModel() async throws {
        let backend = ScriptedBackend([Self.blank(), ScriptedBackend.answering("Wednesday the 6th.")])
        let tools = StubToolSource(toolNames: ["remember"], results: ["remember": "ok"])
        let loop = ToolLoop(backend: backend, mcp: tools, configuration: .init(allowedToolNames: ["remember"]))

        _ = try await loop.run(transcript: "add dates to the appointments")

        let sentBack = backend.requests.dropFirst().flatMap(\.messages).filter { $0.role == .assistant }
        XCTAssertFalse(
            sentBack.contains { $0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.toolCalls.isEmpty },
            "an assistant message with neither content nor tool calls is a request the provider refuses"
        )
    }

    /// And the turn still finishes. Dropping the blank has to leave a working
    /// loop, not merely a differently broken one.
    func testTheTurnStillAnswers() async throws {
        let backend = ScriptedBackend([Self.blank(), ScriptedBackend.answering("Wednesday the 6th.")])
        let tools = StubToolSource(toolNames: ["remember"], results: ["remember": "ok"])
        let loop = ToolLoop(backend: backend, mcp: tools, configuration: .init(allowedToolNames: ["remember"]))

        let result = try await loop.run(transcript: "add dates")

        XCTAssertEqual(result.reply, "Wednesday the 6th.")
    }

    /// Counted, not swallowed. A fault handled silently is one nobody notices
    /// getting worse — the same reasoning as `unfulfilledPromises`.
    func testTheBlankIsCounted() async throws {
        let backend = ScriptedBackend([Self.blank(), ScriptedBackend.answering("done")])
        let tools = StubToolSource(toolNames: ["remember"], results: ["remember": "ok"])
        let loop = ToolLoop(backend: backend, mcp: tools, configuration: .init(allowedToolNames: ["remember"]))

        let result = try await loop.run(transcript: "x")

        XCTAssertEqual(result.trace.blankResponses, 1)
    }

    /// A real answer is still kept, so the guard cannot be "drop everything".
    func testAnOrdinaryAnswerIsUntouched() async throws {
        let backend = ScriptedBackend([ScriptedBackend.answering("Chiro is Wednesday at 11.")])
        let tools = StubToolSource(toolNames: ["remember"], results: ["remember": "ok"])
        let loop = ToolLoop(backend: backend, mcp: tools, configuration: .init(allowedToolNames: ["remember"]))

        let result = try await loop.run(transcript: "when is chiro")

        XCTAssertEqual(result.reply, "Chiro is Wednesday at 11.")
        XCTAssertEqual(result.trace.blankResponses, 0)
    }
}
