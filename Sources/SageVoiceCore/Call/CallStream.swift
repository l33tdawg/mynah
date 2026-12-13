import Foundation

/// Reassemble a provider reply for the normal validation/tool path. Only
/// assistant text goes to speech; reasoning and tool arguments stay silent.
struct CallStream {
    enum Format { case llama, ollama }
    let format: Format
    private var content = ""
    private var reasoning = ""
    private var calls: [Int: [String: JSONValue]] = [:]
    private var terminal: [String: JSONValue]?
    private var usage: JSONValue?
    private var sawEnd = false

    init(_ format: Format) { self.format = format }

    mutating func consume(_ line: String) throws -> String? {
        if line.isEmpty || line.hasPrefix(":") { return nil }
        let payload: Substring
        switch format {
        case .llama:
            guard line.hasPrefix("data:") else { return nil }
            payload = line.dropFirst(5).drop(while: { $0 == " " })
            if payload == "[DONE]" { sawEnd = true; return nil }
        case .ollama: payload = line[...]
        }
        guard let root = JSONValue.parse(Data(payload.utf8)) else {
            throw BrainBackendError.malformedResponse("Invalid call stream chunk")
        }
        if let error = root["error"] {
            throw BrainBackendError.requestRejected(error["message"]?.stringValue ?? error.stringValue ?? "Call stream failed")
        }
        let message: JSONValue?
        switch format {
        case .llama:
            if let stats = root["usage"] { usage = stats }
            guard let choice = root["choices"]?.arrayValue?.first else { return nil }
            if let reason = choice["finish_reason"]?.stringValue {
                terminal = ["finish_reason": .string(reason)]
            }
            message = choice["delta"]
        case .ollama:
            if root["done"]?.boolValue == true {
                terminal = root.objectValue
                sawEnd = true
            }
            message = root["message"]
        }
        for entry in message?["tool_calls"]?.arrayValue ?? [] {
            if format == .ollama {
                calls[calls.count] = entry.objectValue ?? [:]
                continue
            }
            let index = entry["index"]?.intValue ?? 0
            var call = calls[index] ?? [:]
            if let id = entry["id"] { call["id"] = id }
            var function = call["function"]?.objectValue ?? [:]
            for key in ["name", "arguments"] {
                if let piece = entry["function"]?[key]?.stringValue {
                    function[key] = .string((function[key]?.stringValue ?? "") + piece)
                }
            }
            call["function"] = .object(function)
            calls[index] = call
        }
        reasoning += message?["thinking"]?.stringValue ?? message?["reasoning_content"]?.stringValue ?? ""
        guard let delta = message?["content"]?.stringValue, !delta.isEmpty else { return nil }
        content += delta
        return calls.isEmpty && content.count <= 512 ? content : nil
    }

    func result() throws -> JSONValue {
        guard sawEnd, var end = terminal else {
            throw BrainBackendError.malformedResponse("Call stream ended before the reply was complete")
        }
        let tools = calls.keys.sorted().compactMap { calls[$0].map(JSONValue.object) }
        end["message"] = .object(["role": .string("assistant"), "content": .string(content),
                                  "thinking": .string(reasoning), "reasoning_content": .string(reasoning),
                                  "tool_calls": .array(tools)])
        if format == .ollama { return .object(end) }
        return .object(["choices": .array([.object(end)]), "usage": usage ?? .null])
    }

    static func read(_ request: URLRequest, session: URLSession, format: Format, speech: CallSpeech) async throws -> JSONValue {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BrainBackendError.requestRejected("Local call model rejected the request")
        }
        var stream = CallStream(format)
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if let content = try stream.consume(line) { await speech.preview(content) }
            if stream.sawEnd { break }
        }
        return try stream.result()
    }
}
