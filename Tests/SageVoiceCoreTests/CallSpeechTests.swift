import XCTest
@testable import SageVoiceCore

final class CallSpeechTests: XCTestCase {
    func testPlainSpeechOnlyAndNoRepeatedLead() async {
        let line = "The train leaves at noon."
        let speech = CallSpeech { text in
            XCTAssertEqual(text, line)
            return true
        }
        for text in ["The train leaves at noon.", "I've added that task. Now",
                     "I'll do that after we hang up. And", "Visit https://example.org. Here",
                     "Ask your doctor Dr. Patel", "<think>Private reasoning. Second"] {
            XCTAssertNil(CallSpeech.lead(in: text))
        }
        let full = line + " You've got time for coffee."
        await speech.preview(full)
        await speech.preview(full + " More.")
        let lead = await speech.finish()
        XCTAssertEqual(lead?.line, line)
        XCTAssertEqual(CallSpeech.remainder(full, after: lead?.line), "You've got time for coffee.")
        XCTAssertEqual(CallSpeech.remainder("A revised answer.", after: line), "A revised answer.")
    }

    func testFragmentedPersonaToolCallIsSilentAndComplete() throws {
        var stream = CallStream(.llama)
        for chunk in [
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"abc","function":{"name":"sage_recall","arguments":"{\"query\":"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"flight\"}"}}]},"finish_reason":"tool_calls"}]}"#
        ] {
            XCTAssertNil(try stream.consume(chunk))
        }
        XCTAssertThrowsError(try stream.result())
        _ = try stream.consume("data: [DONE]")
        let reply = try OpenAICompatBackend.parseReply(stream.result(), fallbackModel: "local")
        XCTAssertEqual(reply.toolCalls.count, 1)
        XCTAssertEqual(reply.toolCalls.first?.arguments["query"], .string("flight"))
        XCTAssertEqual(reply.toolCalls.first?.id, "abc")
    }

    func testOllamaKeepsThinkingOutOfSpeechAndRetainsUsage() throws {
        var stream = CallStream(.ollama)
        XCTAssertNil(try stream.consume(#"{"message":{"thinking":"Private thought. More."}}"#))
        _ = try stream.consume(#"{"message":{"content":"Friday "}}"#)
        _ = try stream.consume(#"{"message":{"content":"is clear."},"done":true,"eval_count":7}"#)
        let reply = try OllamaClient.parseChatResponse(stream.result(), fallbackModel: "local")
        XCTAssertEqual(reply.message.content, "Friday is clear.")
        XCTAssertEqual(reply.evalCount, 7)
    }
}
