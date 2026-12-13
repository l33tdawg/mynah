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
                try await loop.run(transcript: question)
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
