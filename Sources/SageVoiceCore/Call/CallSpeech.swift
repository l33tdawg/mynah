import Foundation

/// Scoped to one live answer, never a briefing, chat, or cache warmup.
actor CallSpeech {
    @TaskLocal static var recognizing = false
    @TaskLocal static var current: CallSpeech?
    typealias Speak = @Sendable (String) async -> Bool
    private let speak: Speak
    private var tool: String?
    private var closed = false
    private var attempted = false
    private(set) var first: (line: String, sent: Date)?

    nonisolated let interruptedQuestion: String?

    nonisolated let search: CallSearchContext
    nonisolated let tasks: CallTaskContext
    init(tasks: CallTaskContext = CallTaskContext(), interruptedQuestion: String? = nil, search: CallSearchContext = CallSearchContext(), speak: @escaping Speak) {
        self.tasks = tasks
        self.search = search
        self.interruptedQuestion = interruptedQuestion
        self.speak = speak
    }

    func choosing(_ name: String) { tool = name }

    func acknowledgement(fallback: String?) -> String? {
        guard !closed, !attempted else { return nil }
        switch tool {
        case "sage_backlog": return "Let me check your list."
        case "sage_inbox": return "I'm checking your inbox."
        case "sage_recall", "sage_timeline", "sage_message_history": return "Let me look back through that."
        case "web_search": return "Let me look that up."
        case "sage_directory": return "Let me see who's around."
        default: return fallback
        }
    }

    func finish() -> (line: String, sent: Date)? {
        closed = true
        return first
    }

    // Only the first plain sentence can take the fast path. Leave promises,
    // mutations, markup, URLs and uncertain boundaries for the full tool loop.
    static func lead(in text: String) -> String? {
        guard let boundary = text.range(of: #"[.!?]\s+(?=[A-Z0-9])"#, options: .regularExpression) else { return nil }
        let line = String(text[..<boundary.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (12...220).contains(line.count), line == ToolLoop.speakable(line),
              line.range(of: #"[<>{}\[\]_\x60*/@#\n]|https?:|www\.|\b(?:Mr|Ms|Mrs|Dr|Prof|St|vs|etc|[A-Za-z])\.$"#,
                         options: [.regularExpression, .caseInsensitive]) == nil,
              !ToolLoop.readsAsCompletedAction(line),
              !ToolLoop.readsAsRefusalToMakeAFile(line),
              !AfterTheCall.commitsToDoingItLater(line),
              line.range(of: #"\b(?:I['’]ll|I will|we will|sent|scheduled|done|booked|queued|saved|deleted|created|updated|added|removed|cancelled|canceled)\b"#,
                         options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
        return line
    }

    func preview(_ text: String) async {
        guard !attempted, !closed, !Task.isCancelled, tool != "after_the_call",
              let line = Self.lead(in: text) else { return }
        attempted = true
        if await speak(line) { first = (line, Date()) }
    }

    static func remainder(_ reply: String, after lead: String?) -> String {
        guard let lead, reply.hasPrefix(lead) else { return reply }
        return String(reply.dropFirst(lead.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Retain the caller's topic, not the generated answer: the caller can cut
/// in before the previous turn has committed anything to chat history.
actor CallSearchContext {
    private var awaitingTopic = false
    private var topic: String?

    func clearPendingRequest() { awaitingTopic = false }

    func query(for phrase: String) -> String? {
        let text = phrase.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let pending = awaitingTopic
        awaitingTopic = false
        if PersonaVoice.webIntent(text) == .capability {
            awaitingTopic = true
            topic = nil
            return nil
        }
        // Only short, single-purpose requests can bypass tool planning.
        guard text.count <= 140, !text.contains("@"),
              text.range(of: #"\b(my|mine|our|sage|email|inbox|forget|remember|cancel|stop|tasks?|save|send|delete|schedule|then|and|never mind|no thanks)\b"#,
                         options: .regularExpression) == nil else { topic = nil; return nil }
        let weather = text.range(of: #"^(?:(?:what(?:'s|’s| is) |how(?:'s|’s| is) |tell me (?:about )?|what about )?(?:the )?weather(?: like)?)(?: there)?(?: (?:in|for|at) ([\p{L} .-]+))?(?: (?:today|now|right now))?$"#, options: .regularExpression)
        if weather != nil {
            if let preposition = text.range(of: #" (?:in|for|at) "#, options: .regularExpression) {
                topic = String(text[preposition.upperBound...])
            }
            if let topic { return "current weather in " + topic }
            return nil
        }
        let explicit = PersonaVoice.directRead(text) == "web_search"
        let follow = topic != nil && text.hasPrefix("what about ")
        let requestedTopic = pending && (text.hasPrefix("tell me about ") || text.hasPrefix("tell me more about "))
        guard explicit || requestedTopic || follow,
              text.range(of: #"\b(add|remove|mark|drop|complete|create|write|book|shopping|grocer(?:y|ies)|lists?|calendar|appointments?|remind|notes?|contacts?|messages?|private|personal|password|address|backlog|your|mine)\b"#,
                         options: .regularExpression) == nil else { topic = nil; return nil }
        let subject = text.replacingOccurrences(
            of: #"^(?:(?:can|could|would) you )?(?:please )?(?:(?:do |run |perform )?(?:a )?(?:web ?search|internet search|search (?:the )?(?:web|net|internet)|search online)(?: for| about| on)? |tell me (?:more )?about |what about |look up )"#,
            with: "", options: .regularExpression)
        guard !subject.isEmpty, subject.range(of: #"^[\p{L}\p{N} .'-]+$"#, options: .regularExpression) != nil,
              !["yes", "no", "okay", "ok", "thanks", "are you there", "what can you do"].contains(subject) else {
            topic = nil
            return nil
        }
        topic = subject
        return subject
    }
}

// Only the next turn of this call may refer to a single confirmed creation.
actor CallTaskContext {
    private var lastID: String?

    func take() -> String? {
        defer { lastID = nil }
        return lastID
    }

    func remember(_ writes: [ToolCallRecord]) {
        guard writes.count == 1, let write = writes.first, !write.failed,
              let receipt = SageReply.value(in: write.result),
              receipt["action"]?.stringValue == "created",
              ["planned", "in_progress"].contains(receipt["task_status"]?.stringValue ?? ""),
              let id = receipt["memory_id"]?.stringValue, !id.isEmpty else { return }
        lastID = id
    }
}
