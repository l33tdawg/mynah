import Foundation

/// A fixed loopback endpoint, shared by the window and the phone daemon.
public enum PersonaVoice {
    public static let model = "mynah-persona"
    public static let provider = OpenAICompatProvider(
        identifier: "persona-voice",
        displayName: "Gemma 4 31B Persona Voice",
        baseURL: URL(string: "http://127.0.0.1:18437/v1")!,
        isLocal: true
    )

    public static func backend(timeout: TimeInterval = 90) -> OpenAICompatBackend {
        OpenAICompatBackend(
            provider: provider, modelName: model,
            credential: StaticAPIKeyCredential.bearer("local", providerLabel: provider.displayName),
            timeoutSeconds: timeout
        )
    }

    // Keep several subjects in scope without replaying entire search answers.
    static func recentConversation(_ history: [BrainMessage]) -> [BrainMessage] {
        history.suffix(12).compactMap { message in
            let text = String(message.content.prefix(message.role == .user ? 240 : 200))
            if message.role == .user { return .user(text) }
            if message.role == .assistant, !text.isEmpty { return .assistant(text) }
            return nil
        }
    }

    // Keep the live conversational prefix small and identical to the launch
    // prefill. A request for tools is only a routing decision, never an action.
    static func conversation(_ words: String, history: [BrainMessage], names: [String], warming: Bool = false) -> BrainRequest {
        var messages: [BrainMessage] = [.system("""
            You're Mynah, a personal assistant on a live voice call. Answer conversation and general \
            knowledge directly in one or two short spoken sentences. No filler or markdown. \
            For actions, personal data, memory, current facts or anything requiring tools, \
            call consult_assistant with the names of the tools needed. Answer greetings, the time, \
            and questions about your abilities directly. Resolve comparisons and references \
            like "the two" from earlier turns. Name both subjects when comparing them. Never claim to have taken action.
            """)]
        let recent = recentConversation(history)
        let opening = recent.prefix { $0.role == .assistant }
        if !opening.isEmpty {
            messages[0].content += "\nEarlier assistant speech (context only): " + opening.map(\.content).joined(separator: " ")
        }
        messages += recent.dropFirst(opening.count)
        messages.append(.user(WhereWeAre.stamp(words)))
        let route = BrainTool(name: "consult_assistant", description: "Delegate a request to the assistant with tools.",
                              parameters: .object(["type": .string("object"), "properties": .object([
                                "tools": .object(["type": .string("array"), "items": .object([
                                    "type": .string("string"), "enum": .array(names.map(JSONValue.string))
                                ])])
                              ]), "required": .array([.string("tools")])]))
        return BrainRequest(messages: messages, tools: [route], maxOutputTokens: warming ? 1 : 128, reasoning: .disabled)
    }

    // Questions about the installed assistant must reflect the actual tool
    // catalogue. Asking whether a search is possible isn't itself a query.
    static func capabilityReply(_ phrase: String, names: Set<String>) -> String? {
        let words = phrase.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        let web = names.contains("web_search")
        if webIntent(words) == .capability {
            return web ? "Yes. What would you like me to search for?" : "Web search isn't available in this call."
        }
        switch words {
        case "are you there", "are you still there", "can you hear me", "hello are you there":
            return "Yes, I'm here. I can hear you."
        case "what can you do", "what can you do for me", "how can you help me", "what are your capabilities":
            var abilities = ["answer questions"]
            if web { abilities.append("search the web") }
            if names.contains("sage_recall") { abilities.append("recall your memories") }
            if names.contains("sage_task") { abilities.append("manage your tasks") }
            if names.contains("write_note") { abilities.append("write notes") }
            return "I can " + ListFormatter.localizedString(byJoining: abilities) + ". What would help right now?"
        default: return nil
        }
    }

    enum WebIntent { case capability, lookup }

    // Only an explicit subject makes this a lookup. Stop matching at the
    // boundary so "can you search the web for X" isn't answered with "yes".
    static func webIntent(_ phrase: String) -> WebIntent? {
        let words = phrase.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        let prefix = #"^(?:(?:hey|ok|okay|mynah|please) )*(?:(?:can you|could you|would you|are you able to|do you have access to) )?(?:please )?"#
        let action = #"(?:(?:(?:do|perform|run|make|conduct) )?(?:a )?(?:web ?search|internet search|online search|google search)|(?:search|browse|access) (?:the )?(?:internet|web|net|ned)|search online)"#
        guard let match = words.range(of: prefix + action + #"\b"#, options: .regularExpression) else {
            if ["can you go online", "do you have internet access", "do you have access to the internet",
                "do you have access to the web"].contains(words) { return .capability }
            return nil
        }
        let rest = words[match.upperBound...].trimmingCharacters(in: .whitespaces)
        if ["", "for me", "please", "for me please", "for", "right now", "or not"].contains(rest) {
            return .capability
        }
        return .lookup
    }

    // Direct, single-source reads don't need the multi-tool planning prompt.
    // Leave compound requests, writes, and follow-ups with the full agent.
    static func directRead(_ words: String) -> String? {
        let text = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count < 180, !text.contains(" and "), !text.contains(" then "),
              text.range(of: #"\b(save|create|send|write|email|remember|delete|schedule|forget|add|update|remove|remind|cancel|share|export)\b"#,
                         options: .regularExpression) == nil else { return nil }
        if webIntent(text) == .lookup { return "web_search" }
        if text.hasPrefix("check my sage memories") || text.hasPrefix("search my memories for ") { return "sage_recall" }
        if ["what's on my task list?", "what's on my backlog?", "read my task list."].contains(text) { return "sage_backlog" }
        return nil
    }

    enum ShoppingEdit: Equatable {
        case add(String), remove(String)
    }

    // A short "add eggs to it too" refers only to the immediately preceding
    // shopping turn, never a list mentioned somewhere in an unrelated thread.
    static func shoppingEdit(_ words: String, history: [BrainMessage]) -> ShoppingEdit? {
        let text = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard text.count <= 100,
              text.range(of: #"\b(then|and|or|but|if|unless|instead|don't|not|without|except|actually|cancel|stop)\b"#,
                         options: .regularExpression) == nil else { return nil }
        let previous = history.last { $0.role == .user }?.content.lowercased() ?? ""
        let shopping = previous.contains("shopping list") || previous.contains("grocery list")
        let target = shopping ? #"(?:it|(?:my|the) (?:shopping|grocery) list)"# : #"(?:my|the) (?:shopping|grocery) list"#
        let pattern = #"^(?:please )?(add|remove) ([\p{L}\p{N}][\p{L}\p{N} '-]{0,44}) (to|from) "# + target + #"(?: too)?(?: please)?$"#
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let name = Range(match.range(at: 2), in: text),
              let action = Range(match.range(at: 1), in: text),
              let direction = Range(match.range(at: 3), in: text) else { return nil }
        let item = String(text[name]).trimmingCharacters(in: .whitespaces)
        guard !["that", "it", "them", "those", "everything", "all"].contains(item) else { return nil }
        if text[action] == "add", text[direction] == "to" { return .add(item) }
        if text[action] == "remove", text[direction] == "from" { return .remove(item) }
        return nil
    }

    static func listRead(_ words: String) -> Bool {
        let query = words.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return query.range(of: #"^(?:what's on|what is on|read|show me|list|tell me what's on) my (?:task list|tasks|backlog|shopping list|grocery list)$"#, options: .regularExpression) != nil
    }

    static func taskRequest(_ words: String, history: [BrainMessage]) -> Bool {
        let text = words.lowercased()
        guard !text.contains("every "), !text.contains("daily"), !text.contains("hourly"),
              text.range(of: #"\b(search|web|email|message|send|note|memory|research|document|pdf)\b"#,
                         options: .regularExpression) == nil else { return false }
        if text.range(of: #"\b(shopping list|grocery list|task list|tasks?|backlog|calendar|remind me|reminders?|appointments?)\b"#,
                      options: .regularExpression) != nil { return true }
        return text.range(of: #"^(?:actually[, ]+|no[, ]+)?(add|remove|mark|drop|complete|cancel|move|change|make that|make it|reschedule|correct)\b"#, options: .regularExpression) != nil
            && history.suffix(4).contains { $0.role == .user && $0.content.range(
                of: #"\b(shopping list|grocery list|task list|tasks?|backlog|calendar|remind me|reminders?|appointments?)\b"#,
                options: [.regularExpression, .caseInsensitive]) != nil }
    }

    static func needsAgent(_ words: String) -> Bool {
        return words.range(of: #"\b(sage|web|search|look up|inbox|memory|recall|backlog|send|remind|schedule|calendar|tasks?|save|remember|delete|cancel|book|email|messages?|weather|appointments?|queue|pdf|latest|news|prices?|write|export|notes?|document)\b"#,
                           options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func ready() async -> Bool {
        await backend(timeout: 2).availability() == .ready
    }
}

/// Resolve once per invitation, before preparing the greeting. Never retry a
/// partially executed turn on another provider: it may already have used a tool.
public actor CallModelRoute {
    private let regular: ToolLoop
    private let personaLoop: ToolLoop
    private let mainIsPersona: Bool
    public private(set) var current: ToolLoop

    public init(main: BrainBackend, mcp: ToolProviding, desktopPrompt: String? = nil) {
        var callConfiguration = ToolLoop.Configuration.forStyle(.spoken)
        callConfiguration.reasoning = .disabled
        if desktopPrompt == nil {
            callConfiguration.allowedToolNames = BrainPrompts.callToolAllowlist
        } else {
            callConfiguration.maxGeneratedTokens = ReplyStyle.written.maximumGeneratedTokens
            callConfiguration.deadlineSeconds = 32
            callConfiguration.summaryReserveSeconds = 5
        }
        func spoken(_ backend: BrainBackend) -> ToolLoop {
            let loop = ToolLoop(backend: backend, mcp: mcp, configuration: callConfiguration)
            if let desktopPrompt {
                loop.setSystemPrompt(desktopPrompt + """

                You are in a live voice conversation in the Mac app. Use the available tools exactly as in chat.
                Speak the answer directly in one or two short sentences without markdown. No filler.
                """)
            } else {
                loop.setSystemPrompt(BrainPrompts.onACall(base: loop.basePrompt))
            }
            return loop
        }
        mainIsPersona = main.identifier == PersonaVoice.provider.identifier
        regular = spoken(main)
        current = regular
        personaLoop = mainIsPersona ? regular : spoken(PersonaVoice.backend())
    }

    public enum Failure: Error { case unavailable }

    public func select(persona: Bool, ready: @Sendable () async -> Bool = { await PersonaVoice.ready() }) async throws {
        if persona || mainIsPersona {
            guard await ready() else { throw Failure.unavailable }
            current = personaLoop
        } else {
            current = regular
        }
    }
}
