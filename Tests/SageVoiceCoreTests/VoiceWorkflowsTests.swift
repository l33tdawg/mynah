import XCTest
@testable import SageVoiceCore

// Real local model and task date handling. Nothing reaches the owner's SAGE node.
private actor ScratchTasks: ToolProviding {
    var items: [String: String] = [:]
    var closed: [String: String] = [:]
    var seen = Set<String>()

    func listTools() async throws -> [MCPTool] {
        let string = JSONValue.object(["type": .string("string")])
        return [
            MCPTool(name: "sage_task", description: "Create a task with content and domain. Update a task with memory_id and status.",
                    inputSchema: .object(["type": .string("object"), "properties": .object([
                        "content": string, "domain": string, "memory_id": string,
                        "status": .object(["type": .string("string"), "enum": .array(
                            ["planned","in_progress","done","dropped"].map(JSONValue.string))])])])),
            MCPTool(name: "sage_backlog", description: "List open tasks with memory IDs.",
                    inputSchema: .object(["type": .string("object"), "properties": .object([:])]))
        ]
    }

    func call(name: String, arguments: [String: JSONValue]) throws -> String {
        print("Scratch:", name, arguments)
        if name == "sage_backlog" {
            let tasks = items.map { ["memory_id": $0.key, "content": $0.value, "status": "planned"] }
            return String(decoding: try JSONSerialization.data(withJSONObject: ["tasks_by_domain": ["personal": tasks], "has_more": false] as [String: Any]), as: UTF8.self)
        }
        guard name == "sage_task" else { throw CocoaError(.featureUnsupported) }
        if let id = arguments["memory_id"]?.stringValue {
            guard let state = arguments["status"]?.stringValue, ["done", "dropped"].contains(state),
                  let content = items.removeValue(forKey: id) else { throw CocoaError(.fileNoSuchFile) }
            closed[content] = state
            return #"{"action":"updated","status":"\#(state)","memory_id":"\#(id)"}"#
        }
        guard let text = arguments["content"]?.stringValue else { throw CocoaError(.fileWriteUnknown) }
        let key = arguments["idempotency_key"]?.stringValue ?? text
        if !seen.insert(key).inserted { return #"{"action":"existing","task_status":"dropped"}"# }
        let id = UUID().uuidString.lowercased()
        items[id] = text
        return #"{"action":"created","memory_id":"\#(id)","task_status":"planned","committed":true}"#
    }
}

final class VoiceWorkflowsTests: XCTestCase {
    func testCompactQwenCall() async throws {
        let live = ProcessInfo.processInfo.environment["MYNAH_TEST_QWEN_CALL"] == "1"
        let scratch = ScratchTasks()
        let port = ProcessInfo.processInfo.environment["MYNAH_TEST_QWEN_PORT"].flatMap(UInt16.init) ?? 11434
        let client = OllamaClient(baseURL: URL(string: "http://127.0.0.1:\(port)")!)
        let loop = await ToolLoop(backend: OllamaBackend(client: client, model: LocalBrainModelCatalog.preferredModel),
                                  mcp: DatedTaskWrites(wrapping: scratch)).voiceRoute().current
        let history = CallHistory()
        let context = CallTaskContext()
        // The task turns must work without inference, including on CI.
        var questions = ["Add a dentist appointment to my calendar tomorrow at 3 pm.", "Actually, make it 4 pm."]
        if live { questions.insert("What is the capital of Japan?", at: 0) }
        for question in questions {
            let result = try await CallSpeech.$current.withValue(CallSpeech(tasks: context) { _ in true }) {
                try await loop.run(transcript: question, history: await history.recent())
            }
            print("Compact call:", question, result.trace.toolNames, result.reply, result.trace.totalDurationSeconds)
            await history.remember(result.messages)
            let saved = await scratch.items
            if question.contains("Japan") {
                XCTAssertTrue(result.reply.lowercased().contains("tokyo"))
                XCTAssertTrue(saved.isEmpty)
            } else {
                XCTAssertEqual(saved.count, 1)
                XCTAssertTrue(result.trace.modelCalls.isEmpty)
                let title = try XCTUnwrap(saved.values.first)
                XCTAssertEqual(SpokenDate.withoutWrittenDate(in: title).lowercased(), "dentist appointment")
                let date = try XCTUnwrap(SpokenDate.writtenDate(in: title))
                XCTAssertTrue(Calendar.current.isDateInTomorrow(date))
                XCTAssertEqual(Calendar.current.component(.hour, from: date), question.contains("3 pm") ? 15 : 16)
            }
        }
    }

    func testResearchWithPublicSearch() async throws {
        let context = CallSearchContext()
        let query = await context.query(for: "Search the web for the capital of Malaysia")
        XCTAssertEqual(query, "the capital of malaysia")
        let compare = await context.query(for: "What are the differences between the two countries?")
        XCTAssertNil(compare)
        guard ProcessInfo.processInfo.environment["MYNAH_TEST_PUBLIC_SEARCH"] == "1" else { return }
        let tools = WebSearchToolSource(backends: [DuckDuckGoSearchBackend()])
        let loop = await ToolLoop(backend: PersonaVoice.backend(), mcp: tools).voiceRoute().current
        let answer = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
            try await loop.run(transcript: "Search the web for the capital of Malaysia")
        }
        print("Research:", answer.trace.toolNames, answer.reply)
        XCTAssertEqual(answer.trace.toolNames, ["web_search"])
        XCTAssertTrue(answer.reply.localizedCaseInsensitiveContains("Kuala Lumpur"))
    }

    func testSingleCalendarCreationKeepsSpokenDate() throws {
        let call = BrainToolCall(name: "sage_task", arguments: ["content": .string("Dentist")])
        let fixed = DatedTaskWrites.preservingDate(call, spoken: "Add a dentist appointment tomorrow at 3 pm.")
        let date = try XCTUnwrap(SpokenDate.writtenDate(in: fixed.arguments["content"]?.stringValue ?? ""))
        XCTAssertTrue(Calendar.current.isDateInTomorrow(date))
        XCTAssertEqual(Calendar.current.component(.hour, from: date), 15)
        XCTAssertEqual(DatedTaskWrites.preservingDate(call, spoken: "Move it from Tuesday to Thursday"), call)
    }

    func testVoiceTasksCalendarAndShopping() async throws {
        let scratch = ScratchTasks()
        let loop = await ToolLoop(backend: PersonaVoice.backend(), mcp: DatedTaskWrites(wrapping: scratch)).voiceRoute().current
        // Ordinary release runs exercise real list routing without needing a model.
        let empty = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
            try await loop.run(transcript: "What's on my task list?")
        }
        XCTAssertEqual(empty.trace.toolNames, ["sage_backlog"])
        XCTAssertTrue(empty.trace.modelCalls.isEmpty)
        XCTAssertTrue(empty.reply.contains("no open"))
        let history = CallHistory()
        @discardableResult func ask(_ question: String) async throws -> String {
            let result = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
                try await loop.run(transcript: question, history: await history.recent())
            }
            print("Workflow:", question, result.trace.toolNames, result.reply, result.trace.totalDurationSeconds)
            await history.remember(result.messages)
            return result.reply.lowercased()
        }
        if ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1" {
            try await ask("Add a dentist appointment to my calendar tomorrow at 3 pm.")
            let first = await scratch.items
            let dentist = try XCTUnwrap(first.values.first { $0.localizedCaseInsensitiveContains("dentist") })
            let event = try XCTUnwrap(CalendarEntry.from(WatchedTask(id: "test", title: dentist, status: "open"), calendar: .current))
            XCTAssertTrue(Calendar.current.isDateInTomorrow(event.starts))
            XCTAssertEqual(Calendar.current.component(.hour, from: event.starts), 15)
            let reply = try await ask("What's on my task list?")
            XCTAssertTrue(reply.contains("dentist"))
            try await ask("Mark the dentist appointment done.")
            let done = await scratch.closed
            XCTAssertEqual(done[dentist], "done")
        }
        try await ask("Add milk to my shopping list.")
        let added = try await ask("Add eggs to it too.")
        XCTAssertTrue(added.contains("added eggs"))
        let duplicate = try await ask("Add milk to my shopping list.")
        XCTAssertTrue(duplicate.contains("already"))
        let groceries = await scratch.items
        XCTAssertEqual(groceries.count, 2)
        let list = try await ask("What's on my shopping list?")
        XCTAssertTrue(list.contains("milk") && list.contains("egg"))
        let missing = try await ask("Remove oat milk from the shopping list.")
        XCTAssertTrue(missing.contains("couldn't find"))
        try await ask("Remove milk from the shopping list.")
        let remaining = await scratch.items
        let removed = await scratch.closed
        XCTAssertEqual(removed.first { $0.key.lowercased().contains("milk") }?.value, "dropped")
        XCTAssertEqual(remaining.count, 1)
        XCTAssertTrue(remaining.values.first?.lowercased().contains("egg") == true)
        let again = try await ask("Add milk to my shopping list.")
        XCTAssertTrue(again.contains("added milk"))
        let restored = await scratch.items
        XCTAssertEqual(restored.count, 2)
    }
}
