import XCTest
@testable import SageVoiceCore

// Real local model and task date handling. Nothing reaches the owner's SAGE node.
private actor ScratchTasks: ToolProviding {
    var items: [String: String] = [:]
    var closed: [String: String] = [:]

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
            return "Updated: \(state)"
        }
        guard let text = arguments["content"]?.stringValue else { throw CocoaError(.fileWriteUnknown) }
        let id = UUID().uuidString.lowercased()
        items[id] = text
        return "Created task, memory_id: \(id)"
    }
}

final class VoiceWorkflowsTests: XCTestCase {
    func testResearchWithPublicSearch() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_PUBLIC_SEARCH"] == "1")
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
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYNAH_TEST_PERSONA"] == "1")
        let scratch = ScratchTasks()
        let loop = await ToolLoop(backend: PersonaVoice.backend(), mcp: DatedTaskWrites(wrapping: scratch)).voiceRoute().current
        let history = CallHistory()
        @discardableResult func ask(_ question: String) async throws -> String {
            let result = try await CallSpeech.$current.withValue(CallSpeech { _ in true }) {
                try await loop.run(transcript: question, history: await history.recent())
            }
            print("Workflow:", question, result.trace.toolNames, result.reply, result.trace.totalDurationSeconds)
            await history.remember(result.messages)
            return result.reply.lowercased()
        }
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
        try await ask("Add milk to my shopping list.")
        try await ask("Add eggs to it too.")
        let groceries = await scratch.items
        XCTAssertEqual(groceries.count, 2)
        let list = try await ask("What's on my shopping list?")
        XCTAssertTrue(list.contains("milk") && list.contains("egg"))
        try await ask("Remove milk from the shopping list.")
        let remaining = await scratch.items
        let removed = await scratch.closed
        XCTAssertEqual(removed.first { $0.key.lowercased().contains("milk") }?.value, "dropped")
        XCTAssertEqual(remaining.count, 1)
        XCTAssertTrue(remaining.values.first?.lowercased().contains("egg") == true)
    }
}
