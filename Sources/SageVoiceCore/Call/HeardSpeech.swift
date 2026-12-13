import Foundation

/// Decides whether recognition actually heard something.
///
/// Whisper does not return an empty string for silence. It confabulates, and it
/// confabulates the same handful of phrases every time, because they are what
/// its training data contained wherever there was nothing to hear: the closing
/// courtesies and channel sign-offs of millions of subtitled videos.
///
/// Observed live, on a call with no one talking:
///
///     [call] heard: ありがとうございました
///     [call] replying: どういたしまして。 Ready when you are…
///
/// Nobody had said anything. Recognition was already locked to English and the
/// language parameter is passed to the backend — it does not suppress this, and
/// the model then answered politely in Japanese, and an English voice spent ten
/// seconds trying to pronounce it.
///
/// This is not general-purpose language detection. It is a narrow filter for a
/// specific, well-known artefact, applied where the cost of a false negative is
/// an appliance answering a question nobody asked.
public enum HeardSpeech {

    /// The phrases Whisper reaches for when there is nothing to transcribe.
    ///
    /// Compared after normalisation, so punctuation and case do not matter. Kept
    /// short deliberately: every entry here is a phrase a caller might one day
    /// genuinely say, and the length guard below is what keeps that safe.
    /// Only phrases nobody says to an appliance.
    ///
    /// This list was longer and it cost the owner a turn: "thanks" was filtered
    /// as an artefact and the call simply did not answer. A short "thank you" is
    /// both what Whisper invents over silence AND one of the most ordinary
    /// things anyone says to an assistant, and no amount of length checking
    /// separates them.
    ///
    /// The costs are not symmetric. Filtering real speech means the appliance
    /// ignores its owner, who has no idea why. Not filtering a hallucination
    /// means it says "you're welcome" to a quiet room, which is a curiosity. So
    /// this keeps only what is unambiguously subtitle furniture — nobody
    /// telephones their own Mac to say "thanks for watching" — and lets the
    /// rest through.
    static let stockPhrases: Set<String> = [
        "ありがとうございました",
        "ご視聴ありがとうございました",
        "thanks for watching",
        "thank you for watching",
        "please subscribe",
        "subtitles by the amaraorg community",
        "amaraorg",
        "blankaudio"
    ]

    /// Whether a transcript should be treated as nothing having been said.
    ///
    /// - Parameters:
    ///   - transcript: what recognition returned.
    ///   - milliseconds: how much audio produced it. A stock phrase over four
    ///     seconds of audio is a caller who really did say it; the same phrase
    ///     over half a second is the artefact.
    /// Phrases that are both what Whisper invents over silence and ordinary
    /// things to say to an assistant.
    ///
    /// **Not in `stockPhrases`, and that is deliberate** — the comment above
    /// records what filtering these outright cost: a caller said "thanks", the
    /// call ignored them, and they had no way to know why.
    ///
    /// So they are filtered only when the audio says nobody spoke, which is a
    /// fact about the sound rather than an argument about the words. When the
    /// segment has speech in it, every one of these is taken at face value
    /// exactly as before.
    static let phrasesOnlyDiscardedInSilence: Set<String> = [
        "thank you",
        "thanks",
        "thank you very much",
        "thanks very much",
        "you",
        "bye",
        "goodbye",
        "okay",
        "ok",
        "mm",
        "mhm",
        "uh",
        "um"
    ]

    /// Whether this is a courtesy or a filler noise rather than a request.
    ///
    /// **Used to protect work already in flight, and that rule needs no
    /// threshold.** Whether the caller really said "thank you" or Whisper
    /// invented it, neither is a reason to throw away the answer being prepared:
    /// a real one is a pleasantry, and an invented one is nothing at all.
    ///
    /// A tester on 1.6.3, whose call transcript shows nine "Thank you." in a row
    /// he never said: *"When he doesn't get to the answer, it's because his
    /// thinking cycle is interrupted by him thinking I said 'Thank You'. So it
    /// stops thinking and says 'You're welcome.'"* — and later, flatly, *"I
    /// never even thanked it once"*.
    ///
    /// So the amplitude gate decides whether to *answer* one of these. This
    /// decides whether one may *interrupt*, and the answer is never.
    public static func isCourtesy(_ transcript: String) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let normalised = normalise(trimmed)
        return phrasesOnlyDiscardedInSilence.contains(normalised)
            || stockPhrases.contains(normalised)
    }

    /// - Parameter cameFromSilence: the captured audio contained no speech. See
    ///   `CallAudioEnergy`. Defaults to `false`, so a caller that cannot measure
    ///   gets exactly the previous behaviour.
    public static func isNothing(
        _ transcript: String,
        milliseconds: Int,
        cameFromSilence: Bool = false
    ) -> Bool {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }

        // Nothing but punctuation, dots or musical notes — the other shape this
        // takes.
        if trimmed.rangeOfCharacter(from: .alphanumerics) == nil { return true }

        let normalised = normalise(trimmed)

        // A stock phrase from a short utterance. The length guard is what makes
        // this safe: "thank you" is a thing people say, and at four seconds of
        // audio it is taken at face value.
        if milliseconds < 4000, stockPhrases.contains(normalised) { return true }

        // The ambiguous ones, and only when the microphone heard nothing.
        //
        // **This is the case that cancelled an answer.** On 1 August the owner
        // asked what was on the task list, Mynah said "Let me check your
        // backlog", and an invented "Thank you." arrived while it was working —
        // which `replaceTurn` treats as a new question, so it cancelled the
        // reply being prepared. A hallucination does not merely say something
        // silly; it takes away the answer somebody is waiting for.
        //
        // Guarded on the audio rather than the text, because the text of a real
        // "thank you" and an invented one are identical and always will be.
        if cameFromSilence, phrasesOnlyDiscardedInSilence.contains(normalised) { return true }

        // Short answers to "which one?" and "what time?" are often digits.
        if !cameFromSilence, trimmed.range(of: #"^\d{1,6}(?::\d{2})?[.!?]?$"#,
                                           options: .regularExpression) != nil { return false }

        // No Latin letters at all, while recognition is locked to English.
        //
        // A caller who genuinely switches to Japanese mid-call deserves better
        // than this, and will not get it while the backend is told to expect
        // English — but the alternative is the appliance conducting both halves
        // of a conversation in a language nobody spoke.
        if !trimmed.contains(where: { $0.isLetter && $0.isASCII }) { return true }

        return false
    }

    // Only during playback. At rest, “okay” can be an answer to a question.
    static func isBackchannel(_ text: String) -> Bool {
        ["mm", "mhm", "mmhmm", "mm hmm", "uh huh", "uhhuh", "go on", "keep going",
         "im listening", "right right"].contains(normalise(text))
    }

    static func wantsSilence(_ text: String) -> Bool {
        ["stop", "stop talking", "please stop", "hold on", "hang on", "wait", "pause",
         "one second", "give me a second", "shh"].contains(normalise(text))
    }

    private static func normalise(_ text: String) -> String {
        text.lowercased()
            .filter { $0.isLetter || $0.isNumber || $0 == " " }
            .trimmingCharacters(in: .whitespaces)
    }
}

/// Only hold clear fragments. Complete questions take no extra silence timer.
/// A restart replaces an unfinished command instead of joining two actions.
struct SpokenFragments {
    private(set) var pending: String?
    private var since = Date.distantPast

    mutating func accept(_ raw: String, now: Date = Date()) -> String? {
        var words = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = #"(?i)^(?:um+|uh+|erm+|er+|hmm+)\b[\s,.-]*"#
        words = words.replacingOccurrences(of: start, with: "", options: .regularExpression)
        if let prefix = pending, now.timeIntervalSince(since) < 10,
           words.range(of: #"(?i)^(?:never mind|nevermind|cancel|stop|forget it|actually|instead)\b"#, options: .regularExpression) == nil {
            if !words.lowercased().hasPrefix(prefix.lowercased() + " ") {
                words = prefix + " " + words
            }
        }
        pending = nil
        // Only collapse repeated lead-ins, not names, quantities or list items.
        words = words.replacingOccurrences(
            of: #"(?i)\b(can you|could you|tell me|i want|please|i|can|the|to|add|what|what's)(?:[\s,.-]+\1\b)+"#,
            with: "$1", options: .regularExpression)
        words = words.replacingOccurrences(
            of: #"(?i)\b([a-z])(?:[- ]+\1)+-+(\1[a-z]{2,})\b"#,
            with: "$2", options: .regularExpression)
        words = words.replacingOccurrences(
            of: #"(?i)\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)[,.\s]+(?:no|sorry|i mean)[,.\s]+(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b"#,
            with: "$1", options: .regularExpression)
        let plain = words.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !plain.isEmpty else { return nil }
        let open = #"(?i)(?:\b(?:and|or|to the|to my|about|at|on the|for the|for my|with the|um+|uh+|erm+|i mean|can you|could you|would you|tell me|i want to|remind me to|search for|add to|no sorry|what is the|what's the|what are the|can you please)|^(?:(?:can you|could you|please) )?(?:add|remove|mark|put|schedule|delete|remind me|i|can|what are the))$"#
        if plain.count < 500, plain.range(of: open, options: .regularExpression) != nil {
            pending = plain.replacingOccurrences(of: #"(?i)[, ]+(um+|uh+|erm+)$"#, with: "", options: .regularExpression)
            since = now
            return nil
        }
        return words
    }
}
