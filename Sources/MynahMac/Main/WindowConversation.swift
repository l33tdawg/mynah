import Foundation
import Observation
import OSLog
import SageVoiceCore
import SwiftUI

// MARK: - One message in this window's conversation

/// A single thing that was said here, ready to draw.
struct TranscriptMessage: Identifiable, Equatable, Sendable {

    enum Speaker: Equatable, Sendable {
        case owner
        case mynah
    }

    /// Where the message sits in the thread.
    ///
    /// Position rather than content, because the same words are said twice —
    /// "thanks", "ok" — and two rows with one identity is a `ForEach` that draws
    /// one of them. The record only appends, so a position holds still while
    /// anyone is looking at it.
    let id: Int
    let speaker: Speaker
    let text: String
    /// When it was said. Drawn beneath the message.
    var at: Date?

    /// Documents this message produced, drawn under it as something to open.
    ///
    /// The window has no attachment channel, so a PDF Mynah writes here is a
    /// file it can only *mention* — and a mentioned file in a folder nobody
    /// names is a file the owner does not have. One click is the difference.
    var files: [URL] = []
}

/// One turn as this window keeps it.
struct RecordedTurn: Codable, Equatable, Sendable {
    var role: String
    var content: String
    /// When this turn was said.
    ///
    /// Optional the whole way through, and it stays nil rather than becoming
    /// `Date()` at any point on the journey. Every message written before stamps
    /// shipped has no honest time, and a transcript that guesses is worse than
    /// one that says nothing — the owner asked for these so he could see how
    /// fast the appliance answers, which a guess would misreport convincingly.
    var at: Date?

    /// Paths of documents this turn wrote.
    ///
    /// Paths rather than bookmarks, and optional so every record written before
    /// this existed still decodes. A file the owner has since moved or deleted
    /// is simply not offered — see `TranscriptMessage.files`, which drops the
    /// ones that are no longer there rather than drawing a chip that does
    /// nothing.
    var files: [String]?

    init(role: String, content: String, at: Date? = nil, files: [String]? = nil) {
        self.role = role
        self.content = content
        self.at = at
        self.files = files
    }

    var speaker: TranscriptMessage.Speaker { role == "user" ? .owner : .mynah }
}

// MARK: - What this window has said

/// This window's own conversation, on disk.
///
/// ## Why this is not the phone's conversation any more
///
/// It used to be. The window read the daemon's `conversations.json`, appended
/// whatever was new into a record of its own, and drew the Signal thread — so
/// walking from the phone to the Mac showed one continuous conversation.
///
/// That only ever worked in one direction, and the owner named it: *"the
/// conversation sync seems to be one way — signal -> mynah but not mynah ->
/// signal"*. The asymmetry was not an oversight, it was the only safe option:
/// the other direction means this app writing into somebody's Signal history,
/// and clearing a window must never delete a person's messages. So the choice
/// was a half-merged conversation or two whole ones, and the owner chose two:
/// *"you talk to mynah in signal it has its own thread and you talk to it in
/// app it has its own thread"*.
///
/// What that gives up, stated plainly because it is the bug the merge was built
/// to fix: ask something on the phone, walk to the Mac, and this window will not
/// know about it. The reason that is now acceptable rather than a regression is
/// **SAGE**. Continuity across surfaces belongs in memory, which both surfaces
/// share, rather than in a transcript one of them happens to have read. Memory
/// survives six hours, sixteen turns and a cleared thread; the merge survived
/// none of those.
///
/// What it removes: the digest fingerprints, the longest-run overlap matcher,
/// the per-thread selection and the three-second poll. All of it existed to
/// reconcile two records. One record cannot disagree with itself.
///
/// ## Its own file
///
/// `window-conversation.json`, beside the daemon's rather than inside it: that
/// file is the appliance's working memory and the appliance prunes it, while
/// this is the owner's record and only the owner empties it.
///
/// A *new* name rather than reusing `window-transcript.json`, which holds the
/// mirrored Signal messages this window no longer shows. Repurposing it would
/// silently reinterpret the owner's existing record, and deleting it would throw
/// away their words to make an upgrade tidy. It is left exactly where it is.
///
/// The cost, stated because it is a real one: this holds the owner's plaintext
/// with no expiry, where the daemon's copy deliberately has one. It is written
/// 0600 like their keys. Clear removes just the selected conversation.
struct WindowRecord: Codable, Equatable, Sendable {
    struct Thread: Identifiable, Codable, Equatable, Sendable {
        let id: UUID
        let voice: Bool
        var turns: [RecordedTurn]

        var title: String {
            let first = turns.first { $0.role == "user" }?.content ?? ""
            let topic = first.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return topic.isEmpty ? (voice ? "Voice chat" : "Chat") : String(topic.prefix(46))
        }
    }

    // Keeping turns at the top level also reads pre-thread window records.
    var turns: [RecordedTurn] = []
    var id: UUID?
    var voice: Bool?
    var others: [Thread]?

    var current: Thread? {
        guard let id, !turns.isEmpty else { return nil }
        return Thread(id: id, voice: voice == true, turns: turns)
    }

    mutating func select(_ next: Thread) {
        var saved = others ?? []
        saved.removeAll { $0.id == next.id }
        if let current { saved.append(current) }
        others = saved
        id = next.id
        voice = next.voice
        turns = next.turns
    }

    mutating func append(
        question: String,
        answer: String,
        askedAt: Date?,
        answeredAt: Date?,
        files: [URL] = []
    ) {
        turns.append(RecordedTurn(role: "user", content: question, at: askedAt))
        turns.append(RecordedTurn(
            role: "assistant",
            content: answer,
            at: answeredAt,
            files: files.isEmpty ? nil : files.map(\.path)
        ))
    }

    /// Adds something that arrived on its own, with no question in front of it.
    ///
    /// **A reply from another agent has to live here or Mynah cannot see it.**
    /// It used to be drawn as a card and held in a separate list, which meant
    /// the window showed the owner a reply and then answered *"inbox just
    /// checked and it's empty. No reply from Claude yet"* when he asked about
    /// it thirty seconds later. Both statements came from the same app.
    ///
    /// The daemon never had this bug and the reason is instructive: on Signal
    /// an arrival *is* a message, so it lands in the thread and comes back as
    /// history on the next turn. Asked the same question, the phone answered
    /// correctly — "no new agent replies beyond the three I already relayed".
    /// The window's card was a picture of a message rather than a message, and
    /// `groundingHistory` is built from this record, so a picture is not
    /// something Mynah can read back.
    ///
    /// One assistant turn with no user turn before it. That is the honest
    /// shape: nobody asked, and inventing a question to pair it with would put
    /// words in the owner's mouth.
    mutating func appendArrival(_ text: String, at: Date?) {
        turns.append(RecordedTurn(role: "assistant", content: text, at: at))
    }

    /// The owner emptying the window.
    ///
    /// The words go, and nothing survives them. The old mirrored record had to
    /// keep fingerprints of what it had cleared, or the next poll would put the
    /// same conversation straight back three seconds later — a clear button that
    /// undid itself. Nothing polls any more, so a clear is simply a clear.
    mutating func clear() {
        turns = []
    }

    // MARK: Where it lives

    static func defaultFileURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library/Application Support/SAGE Voice Bridge", isDirectory: true)
            .appendingPathComponent("window-conversation.json", isDirectory: false)
    }

    /// Never throws. A record that will not parse should cost the owner their
    /// history, not their ability to open the window.
    static func load(from url: URL = WindowRecord.defaultFileURL()) -> WindowRecord {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(WindowRecord.self, from: data) else {
            return WindowRecord()
        }
        return stored
    }

    /// Owner-only from the first byte, like the daemon's copy and for the same
    /// reason: these are the owner's own words, not a preference.
    func save(to url: URL = WindowRecord.defaultFileURL()) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try OwnerOnlyFileSecurity.write(encoder.encode(self), to: url)
    }
}

// MARK: - The conversation this window is having

private let conversationRecordLog = MynahLog(category: "window-conversation")

/// What the owner and Mynah have said to each other *here*.
///
/// Read once at launch and written when a turn finishes. There is no poll: the
/// only writer is this app, so there is nothing to watch for.
@MainActor
@Observable
final class WindowConversation {

    /// Outlives the pane, like `ConversationModel.shared` and for the same
    /// reason: `MainShell` destroys the branch it is not showing, so a record
    /// owned by the view would re-read from disk and blink every time the owner
    /// glanced at Settings and came back.
    static let shared = WindowConversation()

    /// Everything said here before the turns now on screen, oldest first.
    private(set) var messages: [TranscriptMessage] = []

    private let recordURL: URL
    private var record = WindowRecord()
    private(set) var hasRestored = false
    /// A fixture never reads and never writes, by any route. A preview that
    /// persisted would save its carefully arranged screen over the owner's real
    /// record.
    private let isFixture: Bool

    init(recordURL: URL = WindowRecord.defaultFileURL()) {
        self.recordURL = recordURL
        self.isFixture = false
    }

    /// Preloaded, for previews.
    init(messages: [TranscriptMessage]) {
        self.recordURL = WindowRecord.defaultFileURL()
        self.isFixture = true
        self.messages = messages
    }

    /// Reads the record off disk, once per launch.
    func restore() async {
        guard !isFixture, !hasRestored else { return }
        let recordURL = self.recordURL
        let stored = await Task.detached(priority: .utility) {
            WindowRecord.load(from: recordURL)
        }.value
        guard !hasRestored else { return }
        hasRestored = true
        record = stored
        if record.id == nil { record.id = UUID() }
        publish()
    }

    var ready: Bool { hasRestored || isFixture }
    var selectedID: UUID? { record.id }
    var isVoice: Bool { record.voice == true }
    var title: String { record.current?.title ?? (isVoice ? "Voice chat" : "Chats") }
    var threads: [WindowRecord.Thread] {
        ([record.current].compactMap { $0 } + (record.others ?? [])).sorted {
            ($0.turns.last?.at ?? .distantPast) > ($1.turns.last?.at ?? .distantPast)
        }
    }

    func select(_ thread: WindowRecord.Thread? = nil, voice: Bool = false) {
        guard hasRestored else { return }
        callID = nil
        record.select(thread ?? .init(id: UUID(), voice: voice, turns: []))
        persist()
        publish()
    }

    // Ignore late callbacks from a call that has been closed or cleared.
    private var callID: UUID?
    private var opening: [RecordedTurn] = []
    private var hasSpeech = false

    func refreshTranscript() { publish() }

    func beginCall() -> UUID {
        let id = UUID()
        callID = id
        opening = []
        hasSpeech = false
        return id
    }

    func accept(_ line: CallTranscript.Line, call: UUID, files: [URL] = [], at: Date = Date()) {
        guard callID == call, hasRestored else { return }
        let turn = RecordedTurn(role: line.speaker == .owner ? "user" : "assistant",
                                content: line.text, at: at, files: files.isEmpty ? nil : files.map(\.path))
        if !hasSpeech {
            guard line.speaker == .owner else { opening.append(turn); return }
            hasSpeech = true
            record.turns += opening
            opening = []
        }
        record.turns.append(turn)
        persist()
    }

    func endCall(_ id: UUID) {
        guard id == callID else { return }
        callID = nil
        opening = []
        publish()
    }

    /// Writes down a finished turn.
    ///
    /// Only answered turns reach here. A question that failed or was stopped is
    /// half a turn, and half a turn in a record is a conversation that reads as
    /// though Mynah ignored somebody.
    /// **Deliberately does not `publish()`, and that is the whole fix for the
    /// echo.**
    ///
    /// `messages` is what the transcript draws as turns from *before* this
    /// window opened — its own doc comment says so. Publishing here appended
    /// the turn that had just finished, while `ConversationModel.exchanges`
    /// still held the same turn as a live one, so `TalkView.timeline` drew both
    /// and every question the owner asked appeared twice: once bare, once with
    /// its timing and tool line. Exactly what he screenshotted.
    ///
    /// The record on disk is still complete — `persist()` runs — so the turn is
    /// there at the next launch, and `priorMessages` reads the record rather
    /// than this list precisely so the engine is never told a shorter history
    /// than actually happened.
    func record(
        question: String,
        answer: String,
        askedAt: Date?,
        answeredAt: Date?,
        files: [URL] = []
    ) {
        guard !isFixture else { return }
        record.append(
            question: question,
            answer: answer,
            askedAt: askedAt,
            answeredAt: answeredAt,
            files: files
        )
        persist()
    }

    /// Writes down a reply that arrived from another agent.
    ///
    /// Persisted like a turn and, like a turn, deliberately not published: the
    /// live `ConversationModel.arrivals` list is already drawing this one on
    /// screen, and publishing here would draw it a second time underneath. See
    /// `record(question:answer:…)` for the echo this avoids.
    func recordArrival(_ text: String, at: Date?) {
        guard !isFixture else { return }
        record.appendArrival(text, at: at)
        persist()
    }

    /// The owner emptying the window.
    ///
    /// Local by construction: this touches nothing but the window's own record,
    /// so their phone keeps every message. Saying so is the caller's job — see
    /// the line beside the button in `TalkView`.
    func clear() {
        guard !isFixture else { return }
        callID = nil
        opening = []
        record.clear()
        record.id = UUID()
        record.voice = false
        persist()
        publish()
    }

    /// What the engine should be told about what came before.
    ///
    /// This window's own past and nothing else. It used to be the phone's
    /// conversation, which is what made the two surfaces one — and what made
    /// "why does the Mac know what I said on my phone but not the other way
    /// round" the owner's question.
    /// Read from the record rather than from `messages`, which stops at what was
    /// on disk when the window opened. The engine has to hear this session's
    /// turns too, or Mynah forgets the last thing it said the moment it says it.
    var priorMessages: [BrainMessage] {
        if !isFixture {
            return record.turns.suffix(32).map {
                BrainMessage(role: $0.role == "user" ? .user : .assistant, content: $0.content)
            }
        }
        return messages.map {
            BrainMessage(role: $0.speaker == .owner ? .user : .assistant, content: $0.text)
        }
    }

    // Read only this chat. Keep the last four exchanges and reserve two
    // slots for older matches when a question refers back to a date or topic.
    func context(for question: String, excludingCurrent: Bool = false, now: Date = Date()) -> [BrainMessage] {
        if isFixture { return priorMessages }
        var turns = record.turns[...]
        if excludingCurrent, turns.last?.role == "user", turns.last?.content == question {
            turns = turns.dropLast()
        }
        let calendar = Calendar.current
        let query = question.lowercased()
        let offset = query.contains("day before yesterday") || query.contains("two days ago") ? -2
            : query.contains("yesterday") ? -1 : 0
        let day = calendar.date(byAdding: .day, value: offset, to: now) ?? now
        let terms = Set(query.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .filter { $0.count >= 5 && !["about", "could", "would", "please", "yesterday", "before", "there", "which"].contains($0) })
        var recent: [Int] = []
        var matches: [(Int, Int)] = []
        for i in turns.indices.reversed() where turns[i].role == "user" {
            if recent.count < 4 { recent.append(i); continue }
            if offset != 0 || !terms.isEmpty {
                let sameDay = turns[i].at.map { calendar.isDate($0, inSameDayAs: day) } ?? false
                let score = (offset != 0 && sameDay ? 100 : 0) +
                    terms.filter { turns[i].content.localizedCaseInsensitiveContains(String($0)) }.count
                if score > 0 { matches.append((i, score)) }
            }
            if recent.count < 6 { recent.append(i) }
            if recent.count == 6 && offset == 0 && terms.isEmpty { break }
        }
        let picked = matches.sorted { $0.1 > $1.1 }.prefix(2).map(\.0)
        let indices = Set(recent.prefix(4) + picked + recent.dropFirst(4).filter { !picked.contains($0) }.prefix(2 - picked.count))
        var result: [BrainMessage] = []
        for i in indices.sorted() {
            var text = turns[i].content
            if let at = turns[i].at, !calendar.isDate(at, inSameDayAs: now) {
                text = "[\(at.formatted(date: .abbreviated, time: .omitted))] " + text
            }
            result.append(.user(text))
            for reply in turns[(i+1)...].prefix(while: { $0.role != "user" }) {
                result.append(.assistant(reply.content))
            }
        }
        return result.isEmpty ? turns.suffix(2).map { .assistant($0.content) } : result
    }

    /// The record as drawable messages, oldest first. One mapping, used by both
    /// what is shown and what the engine is told, so the two cannot drift.
    private var recordedMessages: [TranscriptMessage] {
        record.turns.enumerated().map { index, turn in
            TranscriptMessage(
                id: index,
                speaker: turn.speaker,
                text: turn.content,
                at: turn.at,
                // Only the ones still there. The owner may have moved the file
                // into a project folder or thrown it away, and a button that
                // opens nothing is worse than no button.
                files: (turn.files ?? [])
                    .map { URL(fileURLWithPath: $0) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
            )
        }
    }

    /// On the main actor, and on purpose: a write handed to a background task
    /// can land after an older one that was already in flight, and the version
    /// that loses is the owner's Clear — pressed, seen to work, and back the
    /// next time the app opens.
    private func persist() {
        do {
            try record.save(to: recordURL)
        } catch {
            conversationRecordLog.error(
                "could not write the window's conversation: \(String(describing: error))"
            )
        }
    }

    /// `@Observable` does not compare, it announces, so an identical assignment
    /// still invalidates every view reading this.
    private func publish() {
        let drawn = recordedMessages
        if drawn != messages { messages = drawn }
    }
}
