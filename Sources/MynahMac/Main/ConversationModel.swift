import AppKit
import Foundation
import Observation
import OSLog
import SageVoiceCore

// MARK: - Logging

/// Everything the owner must never read goes here: exception strings, tool
/// names, HTTP status codes, MCP stderr. `Exchange.Failure` carries the
/// authored sentence; this carries the truth.
private let conversationLog = MynahLog(category: "conversation")

// MARK: - One exchange

/// What the owner asked, and what came back.
///
/// A question and its answer are one value rather than two rows in a message
/// list, because the waiting state belongs exactly where the answer will land.
/// Splitting them means the thinking indicator has to be positioned by the view
/// and can drift away from the turn it belongs to.
struct Exchange: Identifiable, Equatable, Sendable {

    /// The authored sentence pair shown when a turn does not produce an answer.
    ///
    /// Never an exception string, never a status code. `explanation` always
    /// contains a verb the owner can perform — that is the whole contract.
    struct Failure: Equatable, Sendable {
        var headline: String
        var explanation: String
        /// Whether asking the identical thing again could plausibly work. A flag
        /// rather than a button title the view matches on: deriving behaviour by
        /// searching your own copy is how a wording change becomes a bug.
        var canRetry: Bool
        /// Set when the fix lives in Settings, and used as the shortcut's title.
        var settingsActionTitle: String?
        /// Stopping a turn on purpose is not a fault, and painting it red would
        /// teach the owner that their own button broke something.
        var isSevere: Bool

        init(
            headline: String,
            explanation: String,
            canRetry: Bool = false,
            settingsActionTitle: String? = nil,
            isSevere: Bool = false
        ) {
            self.headline = headline
            self.explanation = explanation
            self.canRetry = canRetry
            self.settingsActionTitle = settingsActionTitle
            self.isSevere = isSevere
        }

        static let stopped = Failure(
            headline: "Stopped.",
            explanation: "Mynah didn't finish that one. Ask it again whenever you like.",
            canRetry: true
        )
    }

    struct Answer: Equatable, Sendable {
        var text: String
        /// Wall clock for the whole turn. Shown so the owner learns what normal
        /// looks like, not so they can time it.
        var seconds: TimeInterval
        /// What Mynah did, already translated into the owner's words. Empty when
        /// it answered from what it already had.
        var activity: [String]
        /// Documents this turn wrote, drawn under the answer as something to
        /// open. The phone gets these as attachments; the window has no
        /// attachment channel, so it offers the file itself.
        var files: [URL] = []
    }

    enum Outcome: Equatable, Sendable {
        case thinking
        case answered(Answer)
        case failed(Failure)
    }

    let id: UUID
    var question: String
    /// Restamped on a retry, so the thinking line's timings stay honest.
    var askedAt: Date
    var outcome: Outcome

    init(id: UUID = UUID(), question: String, askedAt: Date = Date(), outcome: Outcome = .thinking) {
        self.id = id
        self.question = question
        self.askedAt = askedAt
        self.outcome = outcome
    }

    var isThinking: Bool { outcome == .thinking }
}

// MARK: - Tool activity, in the owner's words

/// Turns the tool names in a `ToolLoopTrace` into phrases a person would use.
///
/// A name with no phrase here is **dropped**, never shown. That is deliberate:
/// the catalogue is whatever the memory node happens to publish today, so a
/// fallback that printed the raw name would put `sage_pipe_result` in front of
/// the owner the first time the server grew a tool.
enum ToolActivity {

    private static let phrasebook: [String: String] = [
        "sage_recall": "Looked through what it remembers",
        "sage_list": "Looked through what it remembers",
        "sage_timeline": "Looked back over the last few days",
        "sage_remember": "Wrote that down",
        "sage_reflect": "Wrote that down",
        "sage_forget": "Forgot that",
        "sage_task": "Checked your list",
        "sage_backlog": "Checked your list",
        "sage_inbox": "Checked your messages",
        "sage_status": "Checked how it's doing",
        "sage_federation": "Checked your other machines",
        "sage_find_agent": "Asked one of your other helpers",
        "sage_pipe": "Asked one of your other helpers",
        "sage_message_send": "Sent a message to one of your other helpers",
        "sage_message_reply": "Replied to one of your other helpers",
        "sage_pipe_result": "Asked one of your other helpers",
        "web_search": "Searched the web"
    ]

    /// Unique phrases in the order the tools actually ran. Two recalls in one
    /// turn are one phrase — the owner does not care that it looked twice.
    static func phrases(for toolNames: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for name in toolNames {
            guard let phrase = phrasebook[name], seen.insert(phrase).inserted else { continue }
            result.append(phrase)
        }
        return result
    }
}

// MARK: - The turn engine seam

/// One finished turn, reduced to what the screen and the next turn need.
struct TurnResult: Sendable {
    var reply: String
    var toolNames: [String]
    var seconds: TimeInterval
    /// The full message list `ToolLoop` produced. Never stored as-is — see
    /// `ConversationModel.conversationOnly(_:)`.
    var messages: [BrainMessage]

    /// What another agent sent back, for the screen to show.
    ///
    /// The daemon says these into the Signal thread; the window had nowhere to
    /// put them, so on the Mac they did not exist. *"via signal you get the
    /// inbox, via the app it says i have nothing."*
    var agentReplies: [String] = []

    /// Files this turn is handing over, for the screen to offer: documents
    /// `write_note` just wrote, and anything `send_file` was asked to give back.
    ///
    /// The window has no attachment channel — that is the whole reason
    /// `NotesToolSource` takes a `Delivery` — so a PDF written here would
    /// otherwise be a file the owner is told about and cannot reach. *"if you
    /// send the same message in the app it would send back a clickable pdf that
    /// it has saved to its 'directory'."*
    ///
    /// The chip is what makes "send me that ferry ticket" mean something at a
    /// desk. On the phone it arrives as a Signal attachment; here it arrives as
    /// something to click, and both are a real answer to the same sentence.
    var files: [URL] = []
}

/// What start-up is doing right now.
///
/// **Forty-five seconds of "Waking up" is indistinguishable from a hang, and
/// the owner reported it as one:** *"stuck waking up"*, then, a minute later,
/// *"ah it came online but after a while"*. Nothing was wrong. The screen just
/// had no way to say which of the five things it was on.
///
/// Measured on his Mac from `mynah.log`, cold: launch at 13:31:55, signed in at
/// 13:32:26, prior context read at 13:32:40. Thirty-one seconds then fourteen,
/// and until this existed both of them looked identical from outside.
///
/// The wording is the owner's side of it, not ours — "signing in" rather than
/// "registering the agent key". Each case also names itself in the log with the
/// seconds it took, which is how the next round of this gets shortened rather
/// than guessed at.
enum WakingStep: String, Sendable {
    case installingRuntime = "Getting the local model ready"
    case startingMemory = "Starting your memory"
    case readingTools = "Working out what it can do"
    case signingIn = "Signing in"
    case readingBefore = "Reading what you did before"
}

/// Where a turn is actually run.
///
/// A protocol so the previews below drive the same code path the owner does
/// without a live memory node, a model, or a key. `ToolLoopTurnEngine` is the
/// only implementation that ships.
protocol TurnEngine: Sendable {
    /// Starts the memory node and fetches the catalogue. Separate from `run` so
    /// the health line can be honest before the owner has asked anything.
    func prepare() async throws
    func run(transcript: String, history: [BrainMessage]) async throws -> TurnResult
    /// Pays the prompt prefill while nobody is waiting. Optional: against a
    /// hosted model there is no local cache to warm and it would spend quota.
    func warmUp() async
    func shutDown() async
}

extension TurnEngine {
    func warmUp() async {}
    func shutDown() async {}

    /// Start-up, saying what it is on. Defaulted so a preview or a test engine —
    /// neither of which takes long enough to need narrating — conforms with the
    /// one method it already has.
    func prepare(reporting: @Sendable (WakingStep) -> Void) async throws {
        try await prepare()
    }
}

// MARK: - Voice input seam

/// Press-and-hold speech capture.
///
/// Deliberately a seam with no implementation in this file. Capturing the
/// microphone needs a bundled `NSMicrophoneUsageDescription` (without one macOS
/// terminates the process rather than prompting) and an on-device recogniser to
/// turn the recording into words — both of which belong to the install and
/// permissions surface, not to the conversation.
///
/// Until one is wired, `ConversationModel.canHoldToTalk` is false and the
/// hold-to-talk control is simply absent. A control that cannot lead anywhere
/// does not ship; the composer says where voice comes from today instead.
@MainActor
protocol VoiceCapture: AnyObject {
    /// 0…1, sampled by the model while recording to drive the level meter.
    var level: Double { get }
    func begin() async throws
    /// The words that were spoken. Returned rather than sent, so an
    /// ASR mishearing is something the owner sees before Mynah acts on it.
    func finish() async throws -> String
    func cancel()
}

// MARK: - Where the owner's words go

/// The brain the owner picked, persisted so the app can rebuild it at launch.
///
/// Stored as the whole `BrainSetupOption` because it is `Codable` and because
/// `BrainFactory` is keyed on it — re-deriving a backend from a bare identifier
/// string would be a second, drifting copy of that switch.
///
/// This never *chooses* anything. The only value that reaches `save(_:)` is one
/// the owner clicked, which is what keeps `BrainSetupSelection`'s internal
/// initialiser meaningful.
enum BrainSelectionStore {
    private static let storageKey = "mynah.brain.selectedOption"

    private static func curated(_ original: BrainSetupOption) -> BrainSetupOption {
        guard original.id == .fullyLocal,
              !LocalBrainModelCatalog.supported(original.modelName) else { return original }
        var option = original
        option.modelName = LocalBrainModelCatalog.preferredModel
        option.summary = "Runs Qwen 3.5 4B on this Mac."
        return option
    }

    static func save(_ original: BrainSetupOption, defaults: UserDefaults = .standard) {
        let option = curated(original)
        guard let data = try? JSONEncoder().encode(option) else { return }
        defaults.set(data, forKey: storageKey)
        // Every save is also a fact worth keeping past the next switch — see
        // `LastBrainModelStore`. Recorded here because this is the one choke
        // point every brain change goes through, so a caller cannot forget.
        LastBrainModelStore.remember(option, defaults: defaults)
    }

    static func current(_ defaults: UserDefaults = .standard) -> BrainSetupOption? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        guard let stored = try? JSONDecoder().decode(BrainSetupOption.self, from: data) else { return nil }
        let option = curated(stored)
        if stored.modelName != option.modelName { save(option, defaults: defaults) }
        return option
    }

    static func clear(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }
}

// MARK: - The live engine

/// Drives `ToolLoop` over the owner's memory node, plus web search.
///
/// An actor rather than a lock-protected class: the catalogue, the handshake and
/// the ritual are all mutable state that a second turn must not race, and the
/// whole type is `await`-ed from one place anyway.
actor ToolLoopTurnEngine: TurnEngine {

    private let mcp: MCPClient
    private let loop: ToolLoop
    func voiceRoute() -> CallModelRoute { loop.voiceRoute() }

    private var personaPrefilled = false
    func prefillPersona() async {
        guard isPrepared, !personaPrefilled else { return }
        personaPrefilled = true
        let route = voiceRoute()
        do {
            try await route.select(persona: true)
            personaPrefilled = await route.current.warmCallConversation(catalogue: catalogue)
        } catch {
            personaPrefilled = false
        }
    }
    private let ritual: SageRitual
    private let localProvisioner: LocalBrainInstaller?
    private let notes: NotesToolSource
    private var catalogue: [MCPTool]?
    private var isPrepared = false

    /// - Parameter style: how the owner asked to be answered. Read from the same
    ///   file the daemon reads, because the window and Signal are one appliance
    ///   and a setting that applies to half of it is a bug waiting to be
    ///   reported. Injectable for tests; nothing else passes it.
    /// - Parameter browserEngine: whether this process may start WebKit.
    ///   Defaults to `.unavailable` like every other caller, even though this
    ///   type only ever runs inside the window app — the one site that may say
    ///   otherwise is `performConnect()`, which is main-actor isolated and can
    ///   therefore read `NSApp`. A preview or a test that builds an engine gets
    ///   the safe chain without having to know to ask for it.
    ///
    ///   It sits next to `allowsWebSearch`, which defaults *open*, and the two
    ///   are not in tension: that one decides whether the owner gets a search
    ///   tool at all, this one decides which engine answers it. Turning search
    ///   off costs a capability; turning the browser on in the wrong process
    ///   costs the process.
    init(
        backend: BrainBackend,
        memoryExecutable: URL,
        allowsWebSearch: Bool = true,
        browserEngine: BrowserEngineAvailability = .unavailable,
        style: ReplyStyle = ReplyPreferences().style()
    ) {
        // The appliance's identity, not one of its own.
        //
        // This used childEnvironment(), which resolves a different key —
        // agent.key rather than appliance-agent.key — and a different key is a
        // different agent. The node was right to show two: "MYNAH (Mac App)"
        // beside "MYNAH (SAGE Voice Bridge Agent)", both with zero memories,
        // because nothing said through one was visible to the other.
        //
        // One appliance is one agent. The owner grants a domain to a thing they
        // installed once, and asking them to grant it twice — then wondering why
        // the window cannot recall what the phone was told — is a split brain
        // wearing two names.
        let identityEnvironment = MynahIdentity.applianceEnvironment()
        let memoryEnvironment = backend.identifier == "ollama"
            ? MynahIdentity.localSemanticEnvironment(identityEnvironment: identityEnvironment)
            : identityEnvironment
        let mcp = MCPClient(
            executableURL: memoryExecutable,
            arguments: ["mcp"],
            environment: memoryEnvironment
        )
        // **With a log sink, and that is not decoration — this is the third time
        // this exact omission has cost a diagnosis.**
        //
        // `NotesToolSource.log` and `DocumentExporter.log` both default to
        // `{ _ in }`, this call site passed neither, and the daemon passes one
        // — so a PDF that failed on Signal said why in `bridge.log` and the same
        // failure in the window said nothing anywhere.
        //
        // Which is exactly what happened. Asked for an infographic, the window
        // answered "The PDF conversion failed on a temporary-file error, so the
        // content is saved as a markdown note instead" — the model paraphrasing
        // a reason the code had in its hand and threw away. Converting that same
        // note afterwards, with the same binaries and the same staged packages,
        // succeeded on the first try, so the only copy of the evidence went into
        // a closure that discards it.
        //
        // See `SageRitual` below, where the identical mistake is written up at
        // length. A store that fails silently is worse than one that fails.
        let notes = NotesToolSource(
            exporter: DocumentExporter.locate(log: { conversationLog.error("\($0)") }),
            log: { conversationLog.error("\($0)") }
        )
        self.notes = notes
        var sources: [CompositeToolSource.Source] = [
            CompositeToolSource.Source(
                label: "memory",
                // Wrapped, so a recall the model wrote without a domain is
                // scoped to what this agent may actually search. 11.16.4
                // refuses the unscoped form outright. The ritual below keeps
                // the raw client — it calls tools the model never sees, and one
                // of them is what discovers the scope.
                provider: SpokenToolHints(wrapping: DatedTaskWrites(wrapping: ScopedRecall(wrapping: KeyedSends(wrapping: mcp)))),
                isRequired: true,
                // Fails closed if the node ever renames its tools. Web search
                // always matches the allowlist, so without this expectation a
                // renamed memory catalogue would sail through leaving the model
                // holding one tool and no memory, looking perfectly healthy.
                expectedToolNames: ["sage_recall", "sage_remember"]
            ),
            // `.savedOnDisk` — the default, and load-bearing. Mynah has no
            // attachment channel, so the appliance's "the file is attached to
            // your reply" would be a lie here, and one the owner would only
            // discover by looking for a file that never arrived.
            //
            // Held rather than built inline, because the window offers what it
            // wrote as something to click — which means somebody has to ask it
            // afterwards what it wrote.
            CompositeToolSource.Source(
                label: "notes",
                provider: notes,
                isRequired: true,
                expectedToolNames: NotesToolSource.toolNames
            ),
            // **The window is conversation too.** Asked here for something on a
            // clock — "check my inbox every morning" — the appliance has to be
            // able to do it, or the owner is told the feature is not there by
            // the surface he is looking at. Same source, same reader and the
            // same file as the daemon's, so the two cannot drift about what a
            // cadence means or where the list lives.
            //
            // Required, like the notes source: in-process, one small file, and
            // nothing that can be down. A catalogue that quietly loses it is a
            // model saying the tool does not exist.
            CompositeToolSource.Source(
                label: "scheduled work",
                provider: ScheduledWorkToolSource(log: { conversationLog.info("\($0)") }),
                isRequired: true,
                expectedToolNames: [ScheduledWorkToolSource.toolName]
            )
        ]
        if allowsWebSearch {
            sources.append(
                CompositeToolSource.Source(
                    label: "web",
                    provider: WebSearchToolSource(
                        backends: WebSearchToolSource.defaultBackends(browserEngine: browserEngine),
                        // The daemon has always passed a log sink here and the
                        // window never did, which mattered little while both ran
                        // the same providers. It matters now: after the crash
                        // fix this is the ONLY process that starts a browser
                        // engine, so a provider falling over — "DuckDuckGo
                        // (browser) failed: … — trying next provider" — is
                        // visible nowhere else in the appliance.
                        log: { conversationLog.info("\($0)") }
                    ),
                    // The owner's phone is a long way from this Mac. "The
                    // internet lookup is down" must not read as "Mynah is down".
                    isRequired: false,
                    expectedToolNames: [WebSearchToolSource.toolName]
                )
            )
        }
        self.mcp = mcp
        // **Configured, not bare.** This was `ToolLoop(backend:mcp:)`, which took
        // the written system prompt from `Configuration`'s default and the spoken
        // 1,024-token ceiling from the number sitting beside it. Fine for a
        // sentence; fatal for a document, which rides out as a `write_note`
        // argument and so is bounded by that ceiling rather than by anything the
        // owner can see. Asked to research EDR and SIEM tools and make a PDF, the
        // window cut the tool call off mid-argument, dropped it, and reported
        // "Mynah didn't have an answer for that."
        self.loop = ToolLoop(
            backend: backend,
            mcp: CompositeToolSource(sources: sources),
            configuration: .forStyle(style)
        )
        self.localProvisioner = backend.identifier == "ollama"
            ? LocalBrainInstaller(runtime: OllamaRuntimeInstaller.shared)
            : nil
        // The raw node, not the composed source: the boot ritual calls tools the
        // loop's allowlist deliberately withholds from the model.
        // Registered as the appliance, for the same reason it signs as it.
        // With a log sink, and that is not decoration. `SageRitual.log` defaults
        // to `{ _ in }`, this call site never passed one, and so every
        // "[sage] turn failed" the app produced went into a closure that threw
        // it away. The appliance recorded zero memories against its agent while
        // the Memories screen told the owner, in a confident sentence, that the
        // screen "fills up as you talk to it".
        //
        // A store that fails silently is worse than one that fails: the owner
        // cannot tell "nothing has happened yet" from "nothing has ever
        // worked", and neither can we — the reason it recorded nothing is not
        // recoverable from any log on the machine, because it was never
        // written down.
        self.ritual = SageRitual(
            tools: mcp,
            agentName: SageRitual.applianceAgentName,
            displayName: SageRitual.applianceDisplayName,
            // The window's own ledger of what it has already shown. The daemon
            // keeps a separate one — see `defaultAlreadySaidFile`. A single
            // shared file would mean whichever process called `sage_turn` first
            // claimed the reply and the other never showed it, which is exactly
            // what the owner saw: on Signal it arrived, in the app it did not.
            alreadySaidFile: SageRitual.defaultAlreadySaidFile(surface: "window"),
            log: { conversationLog.error("\($0)") }
        )
    }

    func prepare() async throws {
        try await prepare(reporting: { _ in })
    }

    /// Each step announced before it runs and timed after it, because both
    /// halves were missing and the second is how the first gets shorter.
    ///
    /// The owner sees the step; the log gets the seconds. Until this existed,
    /// the only evidence of where forty-five seconds went was the gap between
    /// two unrelated lines that happened to be timestamped.
    func prepare(reporting: @Sendable (WakingStep) -> Void) async throws {
        guard !isPrepared else { return }

        func timing<T>(_ step: WakingStep, _ work: () async throws -> T) async rethrows -> T {
            reporting(step)
            let started = Date()
            let result = try await work()
            let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
            conversationLog.info("waking: \(step.rawValue) took \(seconds)s")
            return result
        }

        if let localProvisioner {
            guard await timing(.installingRuntime, { await localProvisioner.install() }) else {
                throw BrainBackendError.unreachable(
                    "the managed local runtime or one of its required models is not ready"
                )
            }
        }
        _ = try await timing(.startingMemory) { try await mcp.start() }
        let tools = try await timing(.readingTools) { try await loop.availableTools() }
        catalogue = tools
        // The dictation vocabulary reads the owner's own memories through the
        // same MCP connection. Registered here rather than built here: the
        // store compiles it in the background and never on the path of a voice
        // note, and a refusal — which is what mask 30 returns today — is
        // indistinguishable from an empty corpus by design.
        await DictationProfileStore.shared.use(source: SageMemoryVocabularySource(tools: mcp).callAsFunction)
        // Before any warm-up, never after: the boot reply becomes part of the
        // system prompt, and warming a prompt no turn ever sends buys nothing.
        //
        // Two steps in one call, and the split is where the seconds are: on the
        // owner's Mac signing in took 31s and reading back what he did before
        // took a further 14. Timed separately here so the next person to ask
        // "why is start-up slow" reads an answer instead of subtracting two
        // timestamps from unrelated log lines.
        // No stopwatch on these two, unlike the steps above: the ritual already
        // logs `[sage] registered as …` and `[sage] inception ok` to the same
        // file, so their durations are the gap between two lines that are
        // already there. The steps above had nothing.
        reporting(.signingIn)
        let bootContext = await ritual.boot { reporting(.readingBefore) }
        if bootContext != nil {
            let prompt = await ritual.systemPrompt(base: loop.basePrompt)
            loop.setSystemPrompt(prompt)
        }
        isPrepared = true
    }

    /// Pays roughly 14 seconds of prefill now so the owner does not pay ~22 of
    /// it on their first question. Local models only — a hosted API keeps no
    /// cache to warm, so the same request would just spend the owner's quota.
    func warmUp() async {
        guard isPrepared, loop.needsCacheAnchor, let catalogue else { return }
        _ = await loop.warmUp(tools: catalogue)
    }

    func run(transcript: String, history: [BrainMessage]) async throws -> TurnResult {
        try await answer(transcript: transcript, history: history, voice: nil)
    }

    func answer(transcript: String, history: [BrainMessage], voice: ToolLoop?) async throws -> TurnResult {
        try await prepare()
        let started = Date()

        // **Drained before the answer is composed, not after, and the owner
        // caught why.** These arrived on the *previous* turn's `sage_turn`, so
        // they have been sitting here since before this question was asked —
        // but they used to be collected below, after the model had already
        // spoken. It produced this, on both surfaces, seconds apart:
        //
        //     "Nothing new has arrived in this conversation…"
        //     "one of your agents replied: Received your test note…"
        //
        // Two contradictory messages in a row, and worse in the record than on
        // the screen: the arrival is written as a turn, so the model's own
        // history then held a reply directly above its own sentence saying
        // nothing had come back. It was answering truthfully from a context
        // that had been assembled without the answer in it.
        //
        // Folded into `history` rather than merely returned, so the reply is a
        // thing Mynah has already said by the time it is asked "anything new?".
        let arrived = await ritual.drainReplies().map(\.spokenDescription)
        let grounded = history + arrived.map { BrainMessage(role: .assistant, content: $0) }

        let activeLoop: ToolLoop = voice ?? loop
        let result = try await activeLoop.run(transcript: transcript, tools: catalogue, history: grounded)
        if voice != nil {
            conversationLog.info("voice: \(result.trace.modelCalls.count) model calls, tools: \(result.trace.toolNames.joined(separator: ",")), failures: \(result.trace.toolCalls.filter(\.failed).count)")
        } else {
            conversationLog.info("turn: \(result.trace.summary)")
        }

        // He has just changed his own list, here, and watched it happen. The
        // daemon's watch must not tell him about it over Signal fifteen minutes
        // later as though a stranger had done it — which is exactly what it did
        // on 4 August, six seconds after he typed "remove the monday items". The
        // daemon cannot see this process, so the note goes through a file. See
        // `OwnTaskEdits`.
        if OwnTaskEdits.wroteToTheTaskList(result.trace) {
            OwnTaskEdits.recordFromAnotherProcess(log: { conversationLog.error("\($0)") })
        }

        // After the reply and never before. The node starts refusing outside
        // tool calls once enough turns pile up unrecorded, and web search is an
        // outside call — skipping this surfaces days later as "search broke".
        // Unstructured on purpose: `Task {}` does not inherit cancellation, so
        // the owner pressing Stop on the *next* turn cannot skip this one's
        // housekeeping, and nobody waits on it either way.
        let reply = result.reply
        let usedTools = result.trace.toolNames
        Task { [ritual] in
            await ritual.recordTurn(transcript: transcript, reply: reply, usedTools: usedTools)
        }

        return TurnResult(
            reply: result.reply,
            toolNames: result.trace.toolNames,
            seconds: Date().timeIntervalSince(started),
            messages: result.messages,
            // Drained, not read: a document that rode along with a second answer
            // because nobody cleared the list is a confusing thing to chase.
            agentReplies: arrived,
            files: notes.drainOutgoingFiles()
        )
    }

    func shutDown() async {
        mcp.stop()
        isPrepared = false
        catalogue = nil
    }
}

// MARK: - The conversation

/// Everything the talk screen shows, and the only thing that runs a turn.
@MainActor
@Observable
final class ConversationModel {

    /// The conversation outlives the pane.
    ///
    /// `MainShell` switches its detail pane with a `switch`, which destroys the
    /// previous branch — so a model owned by the view would erase what Mynah
    /// just said the moment the owner glanced at Settings.
    /// The one conversation.
    ///
    /// `voice:` is nil on a Mac with no local recogniser, which is what keeps
    /// `canHoldToTalk` false and the hold-to-talk control absent rather than
    /// present-and-failing. See `MicrophoneVoiceCapture.ifAvailable`.
    static let shared = ConversationModel(voice: MicrophoneVoiceCapture.ifAvailable())

    /// Matches the appliance. Each turn re-sends the whole history plus every
    /// tool schema, and prefill is the dominant cost, so history is the most
    /// expensive knob here rather than the cheapest.
    static let historyTurnLimit = 6

    /// Whether Mynah can answer at all, and what to say if it cannot.
    enum Readiness: Equatable, Sendable {
        case connecting
        /// `destination` is already phrased for the owner.
        /// `model` is the exact name the brain answers as, shown beside the
        /// company. Two facts, not one: "DeepSeek" says where the words go and
        /// says nothing about which of their models is answering.
        case ready(destination: String, model: String?, staysOnDevice: Bool)
        case blocked(Exchange.Failure)
    }

    /// The one line under the header. Not a dashboard.
    struct Health: Equatable, Sendable {
        var tone: MynahTone
        var title: String
        var detail: String?
        /// Where the words go, as a company or "This Mac".
        var provider: String?
        /// Which model answers.
        var model: String?
        /// Drives the pills' colour, and it is the app's existing rule rather
        /// than a new one: green means it stayed on this Mac, amber means it
        /// left. The Privacy screen has used exactly these two meanings from
        /// the start, so a cloud brain reads amber here for the same reason it
        /// does there.
        var staysOnDevice: Bool = false
    }

    private(set) var exchanges: [Exchange] = []

    /// What another agent sent back, waiting to be shown.
    ///
    /// Its own list rather than part of an `Exchange`, because it belongs to
    /// nobody's question: the owner asked one thing and this is a different
    /// thing arriving. On Signal the daemon sends it as its own message, and
    /// this is the window's equivalent.
    private(set) var arrivals: [AgentArrival] = []

    /// One reply from another agent, drawn on its own.
    struct AgentArrival: Identifiable, Equatable, Sendable {
        let id = UUID()
        let text: String
        let at: Date
    }

    /// The owner has read the card. Only the card goes.
    ///
    /// The reply itself stays in the window's record, so Mynah can still answer
    /// "did Claude get back to you?" afterwards. Dismissing means *I have seen
    /// this*, which is not the same as *this did not happen*, and treating the
    /// two as one is how the app came to contradict itself.
    func dismissArrival(_ id: UUID) {
        arrivals.removeAll { $0.id == id }
    }
    private(set) var readiness: Readiness = .connecting

    /// Which part of start-up is running, drawn beside "Waking up".
    ///
    /// Cleared the moment start-up ends, so a stale step cannot outlive the
    /// thing it describes. See `WakingStep` for why a bare "Waking up" was not
    /// enough on a Mac where this takes three quarters of a minute.
    private(set) var wakingStep: WakingStep?
    /// Set once the owner has seen one answer, so the "about twenty seconds"
    /// expectation is stated before the wait and never again.
    private(set) var hasEverAnswered = false
    private(set) var isRecording = false
    private(set) var finishingDictation = false
    private(set) var micLevel: Double = 0

    /// What the owner has typed but not sent. Survives a pane switch with the
    /// rest of the conversation.
    var draft: String = ""

    private var engine: TurnEngine?

    // Called at both edges of the startup race: the model can finish loading
    // before or after the assistant has its tools.
    func prefillVoiceIfReady() {
        guard let desktop = engine as? ToolLoopTurnEngine, !isPaused, !isBusy,
              CallSettingsStore().personaVoice || BrainSelectionStore.current()?.modelName == PersonaVoice.model
        else { return }
        Task(priority: .utility) { await desktop.prefillPersona() }
    }

    func voiceRoute() async -> (CallModelRoute, ToolLoopTurnEngine)? {
        guard !isPaused, !isBusy, !isRecording, let desktop = engine as? ToolLoopTurnEngine else { return nil }
        return (await desktop.voiceRoute(), desktop)
    }
    /// Which brain `engine` was built from. `nil` for an injected engine, which
    /// is what previews and tests use — they have no stored choice to drift from.
    private var connectedOptionID: BrainSetupOptionID?
    private let voice: VoiceCapture?

    /// What this window said before the turns currently on screen.
    ///
    /// **Injected, because this used to not exist and that was the bug.** The
    /// window kept a `history` array that started empty and only ever grew from
    /// turns typed here, while a second record was drawn on the same screen
    /// above them. So the owner read one conversation and Mynah answered from
    /// another: he asked for a recipe's steps directly beneath the recipe and
    /// was asked which recipe he meant.
    ///
    /// The source has changed and the seam has not. It used to be the phone's
    /// thread, read from the daemon's file; it is now this window's own record,
    /// read from disk at launch. One conversation per surface, and each answers
    /// from the one it is showing — see `WindowConversation` for why the two
    /// were separated and what carries continuity between them instead.
    ///
    /// A closure rather than a reference, because `ConversationModel` must not
    /// know what a `WindowConversation` is — and because previews and tests need
    /// a window with no record behind it, which is what the default gives them.
    var priorContext: @MainActor () -> [BrainMessage] = { [] }

    var threadContext: (@MainActor (String) -> [BrainMessage])?

    /// Where a finished turn goes to be remembered across a relaunch.
    ///
    /// Injected for the same reason as `priorContext`, and paired with it: the
    /// closure that reads the record and the closure that writes it belong to
    /// whoever owns the record. A window with neither — a preview, a test — is a
    /// conversation that lasts as long as it is on screen, which is the right
    /// behaviour for both.
    var recordTurn: @MainActor (
        _ question: String,
        _ answer: String,
        _ askedAt: Date,
        _ answeredAt: Date,
        _ files: [URL]
    ) -> Void = { _, _, _, _, _ in }

    /// Where a reply from another agent goes to be remembered.
    ///
    /// Paired with `recordTurn` and separate from it because an arrival has no
    /// question in front of it. Both write the same record, which is the point:
    /// `priorContext` reads that record back, so anything not written here is
    /// something Mynah shows the owner and then cannot see. See
    /// `WindowRecord.appendArrival`.
    var recordArrival: @MainActor (_ text: String, _ at: Date) -> Void = { _, _ in }
    private var activeTurn: (id: UUID, task: Task<Void, Never>)?
    private var levelSampler: Task<Void, Never>?
    /// The connect that is already running, held so a second caller can *wait*
    /// for it rather than give up. A bare `isConnecting` flag made the owner's
    /// very first question fail for no reason: `runTurn` called `connect()`,
    /// the guard returned immediately, readiness was still `.connecting` so
    /// `trouble` was nil, and the turn resolved to the generic "Mynah couldn't
    /// finish that". The window is seconds wide on every cold start, because a
    /// connect runs a full environment probe and an MCP handshake.
    private var connectTask: Task<Void, Never>?
    /// Whether the connected brain runs here. Kept so a failure can be explained
    /// in terms of the brain the owner actually picked — "check this Mac is
    /// online" is the wrong errand for a local model that was never installed.
    private var connectedStaysOnDevice = false

    init(
        engine: TurnEngine? = nil,
        voice: VoiceCapture? = nil,
        exchanges: [Exchange] = [],
        readiness: Readiness = .connecting
    ) {
        self.engine = engine
        self.voice = voice
        self.exchanges = exchanges
        self.readiness = readiness
        self.hasEverAnswered = exchanges.contains {
            if case .answered = $0.outcome { return true }
            return false
        }
    }

    // MARK: Derived state

    var isBusy: Bool { activeTurn != nil }

    /// True while the engine is still being built. Belt and braces beside
    /// `connect()`'s in-flight join: the composer stays live during start-up, so
    /// without this the owner can queue a turn into a half-built engine.
    var isWakingUp: Bool { readiness == .connecting }

    /// **`trouble == nil` is the owner's ruling on amber, made mechanical.**
    ///
    /// When the engine is blocked, Home used to draw an amber "Not ready yet"
    /// beside a Send button that was still live — so the only thing stopping a
    /// doomed turn was the owner reading a colour and inferring what it meant.
    /// He read that colour wrong once and reported a crash that had not
    /// happened, then ended the argument: *"if something is not working, we
    /// should disable the send button or something instead; that makes more
    /// visual sense"*.
    ///
    /// He is describing a better mechanism, not just a better look. A disabled
    /// Send cannot be misread, it needs no legend, and it stops the thing it is
    /// warning about instead of merely colouring it. The banner above the
    /// composer already carries the sentence and the fix.
    /// **Waking up is no longer a reason to refuse a message.**
    ///
    /// It was, and the owner named the cost: *"this is when you straight send a
    /// message when the app opens"*. Start-up is ten seconds on a good day and
    /// most of it is the node registering — so the person who opens Mynah
    /// specifically to ask something spent that time looking at a dead Send
    /// button, which is the whole of their first impression of the app.
    ///
    /// Safe because `runTurn` already awaits `connect()`, and `connect()` joins
    /// the start-up already in flight rather than starting a second one. A turn
    /// sent now appears on screen immediately, waits exactly as long as it was
    /// going to wait anyway, and runs against a fully built engine. Nothing is
    /// queued into a half-built one — that was the fear this guard encoded, and
    /// the join is what makes it unfounded.
    ///
    /// `trouble` still blocks, and that distinction is the point: waking up is
    /// a wait, being blocked is a wait that will never end without the owner
    /// doing something.
    var canSend: Bool {
        !isBusy
            && !isRecording
            && trouble == nil
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Voice capture is offered only when something can actually record and
    /// transcribe. See `VoiceCapture`.
    var canHoldToTalk: Bool { voice != nil }

    var trouble: Exchange.Failure? {
        if case .blocked(let failure) = readiness { return failure }
        return nil
    }

    var health: Health {
        switch readiness {
        case .connecting:
            return Health(tone: .neutral, title: "Waking up", detail: wakingStep?.rawValue)
        case .blocked:
            return Health(tone: .neutral, title: "Not ready yet", detail: "Finish the step below.")
        case .ready(let destination, let model, let staysOnDevice):
            return Health(
                tone: .good,
                // "Online", not "Listening".
                //
                // Listening is what a microphone does. On an appliance that
                // holds private conversations it reads as something switched on
                // in the room and pointed at you — which is the opposite of what
                // is true here: nothing on this Mac records anything, the owner
                // speaks into their phone. "Online" says the same thing about
                // readiness without the implication.
                title: isBusy ? "Answering" : "Online",
                // Was the sentence "your words go to DeepSeek". It is two
                // pills now — the company and the model — because a sentence
                // cannot be scanned and the model was missing from it entirely.
                detail: nil,
                provider: staysOnDevice ? "This Mac" : destination,
                model: model,
                staysOnDevice: staysOnDevice
            )
        }
    }

    // MARK: Connecting

    /// Builds the engine from what the owner chose during setup, and says
    /// plainly what to do when there is nothing to build from.
    /// Joins the connect already in flight, or starts one.
    ///
    /// Every caller awaits a finished connect. Bailing out early left `readiness`
    /// at `.connecting` for the caller that bailed, which `runTurn` then read as
    /// "no engine and no reason" — the owner's first question failing with a
    /// sentence about quitting the app, for a race with the app's own start-up.
    func connect() async {
        if let existing = connectTask {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performConnect()
        }
        connectTask = task
        await task.value
        connectTask = nil
    }

    /// Throws the current engine away and builds a new one.
    ///
    /// `connect()` keeps a live engine whenever the stored choice has not
    /// changed, which is right for every case but one: pasting a *replacement
    /// key* for the same brain. There the choice is identical and the engine is
    /// stale anyway, so without this the owner fixes their key in Settings and
    /// every answer keeps failing until they quit the app.
    func reconnect() async {
        if let existing = connectTask { await existing.value }
        let stale = engine
        engine = nil
        connectedOptionID = nil
        connectedStaysOnDevice = false
        await stale?.shutDown()
        await connect()
    }

    private func performConnect() async {
        // An engine outlives the setup flow, so "Change where your words go" has
        // to be able to reach it. Left alone, a live engine is never rebuilt: the
        // owner changes their brain, Settings shows the new one, and every answer
        // keeps going to the old provider until they quit the app. On a product
        // whose whole pitch is where your words go, that is the one contradiction
        // that cannot ship.
        //
        // Checked here rather than in a new method so that every existing caller
        // — Talk's `.task`, which re-runs when the shell comes back after setup —
        // gets it without a second call site to remember.
        if engine != nil {
            // Only an engine this model built can go stale. An injected one
            // (previews, tests) has no recorded choice and must survive, or
            // opening a preview on a Mac with a real brain saved would tear the
            // stub down and go looking for the owner's actual provider.
            guard let connectedOptionID,
                  BrainSelectionStore.current()?.id != connectedOptionID else { return }
            let stale = engine
            engine = nil
            self.connectedOptionID = nil
            self.connectedStaysOnDevice = false
            await stale?.shutDown()
        }

        readiness = .connecting

        guard let option = BrainSelectionStore.current() else {
            readiness = .blocked(
                Exchange.Failure(
                    headline: "Mynah doesn't know where to think yet.",
                    explanation: "Open Settings and choose where your words go. It takes a moment "
                        + "and you can change it again later.",
                    settingsActionTitle: "Open settings"
                )
            )
            return
        }

        // `keyProviderIdentifier`, not `backendIdentifier`: the same seam setup
        // files the key under. The two disagreed for Google, so a key that was
        // pasted and verified could not be found again.
        let key = option.keyProviderIdentifier.flatMap(KeyStorage.key(forProvider:))
        let company = MynahCopy.company(forBackend: option.backendIdentifier) ?? "the company you chose"
        if option.requirement == .apiKey, (key ?? "").isEmpty {
            readiness = .blocked(
                Exchange.Failure(
                    headline: "Mynah still needs your \(company) key.",
                    explanation: "Open Settings and paste the key you were given. Nothing else is missing.",
                    settingsActionTitle: "Open settings"
                )
            )
            return
        }

        let backend: BrainBackend
        do {
            backend = try BrainFactory.makeBackend(for: option, apiKey: key)
        } catch {
            conversationLog.error("could not build backend: \(String(describing: error))")
            readiness = .blocked(
                Exchange.Failure(
                    headline: "Mynah can't use that brain any more.",
                    explanation: "Open Settings and choose where your words go again.",
                    settingsActionTitle: "Open settings",
                    isSevere: true
                )
            )
            return
        }

        guard let memory = await Self.locateMemoryNode() else {
            readiness = .blocked(
                Exchange.Failure(
                    headline: "Mynah can't find what it remembers.",
                    // Not "install it once more". Reinstalling is the thing an
                    // owner reaches for and the thing that cannot help: the
                    // identity lives in Application Support, which macOS keeps
                    // when an app is trashed, and the node preserves an existing
                    // agent's capabilities when the same key registers again. A
                    // reinstalled Mynah comes back as exactly the same agent
                    // with exactly the same standing, having cost the owner a
                    // download to learn nothing.
                    explanation: "Quit Mynah and open it again. If that doesn't help, your SAGE node "
                        + "isn't running — open it, or check the Agents screen for what it says.",
                    isSevere: true
                )
            )
            return
        }

        // **The one place in the appliance that may arm a browser engine, and
        // it is here because of where `NSApp` can legally be read.**
        //
        // `performConnect()` is a method of `ConversationModel`, which is
        // `@MainActor`, so the main-actor-isolated `NSApp` is readable
        // synchronously. `ToolLoopTurnEngine.init` cannot do this — it belongs
        // to an `actor`, and the daemon reaches the same chain builder from a
        // non-main thread during start-up, where reading `NSApp` would mean an
        // isolation hop. See `BrowserEngineAvailability`.
        //
        // `NSApp` is nil until an `NSApplication` exists and reading it does not
        // create one. Under `@NSApplicationDelegateAdaptor` no view body runs
        // before it exists, so this is non-nil by the time anything connects —
        // and if it ever were nil the window would quietly fall back to the HTTP
        // search provider rather than fail, which is why the resolved chain is
        // logged below rather than assumed.
        let browserEngine = BrowserEngineAvailability.hostedBy(NSApp)
        conversationLog.info("search engine: browser \(browserEngine.isAvailable ? "armed" : "not armed")")
        let candidate = ToolLoopTurnEngine(
            backend: backend,
            memoryExecutable: memory,
            browserEngine: browserEngine
        )
        do {
            // Reported onto the main actor rather than assigned directly: the
            // steps are announced from wherever the work runs, and the pill is
            // read from here.
            try await candidate.prepare { step in
                Task { @MainActor [weak self] in self?.wakingStep = step }
            }
        } catch {
            conversationLog.error("could not prepare engine: \(String(describing: error))")
            wakingStep = nil
            readiness = .blocked(Self.explain(error, staysOnDevice: option.keepsWordsOnDevice))
            await candidate.shutDown()
            return
        }
        wakingStep = nil

        engine = candidate
        connectedStaysOnDevice = option.keepsWordsOnDevice
        // Recorded alongside the engine, never derived from `readiness`: two
        // options can share a destination company, so the displayed name cannot
        // tell one brain from another.
        connectedOptionID = option.id
        readiness = .ready(
            destination: company,
            model: option.modelName,
            staysOnDevice: option.keepsWordsOnDevice
        )
        // Not awaited: the owner can start typing while the prefill lands.
        if option.modelName != PersonaVoice.model { Task { await candidate.warmUp() } }
        prefillVoiceIfReady()
    }

    /// The same node every other part of this appliance talks to.
    ///
    /// **This preferred the vendored copy, and everything else prefers the
    /// installed one, so one app was running two SAGEs at once.** Verified from
    /// the live process tree on 4 August: a single window launch had two
    /// children — `/Applications/SAGE.app` for the Memories page and the agents
    /// roster, and `Mynah.app/Contents/Resources/SAGE.app` for the chat — while
    /// the daemon, resolving the same way as the former, had one.
    ///
    /// So the conversation was answering out of a different node, on a different
    /// version, from the screen that shows the owner what it remembers. Two
    /// writable stores with no arbiter, which `EventKitCalendar` has a paragraph
    /// about and this had none. The owner, on being shown it: *"we should not be
    /// doing that bro; will cause conflicts for sure"*.
    ///
    /// `SageNodeChoice.resolve` is the one answer, and it already encodes the
    /// right preference: an installed SAGE is the owner's own node with his own
    /// memories and his own governance, and a vendored copy is what a Mac
    /// without one falls back to. Preferring the bundle meant preferring an
    /// empty stranger over his real brain.
    ///
    /// The old reasoning — that the vendored copy inherits this app's
    /// notarization and so launches with nothing to approve — is true and is not
    /// worth a split appliance. It survives as the fallback, which is the case
    /// it was actually describing.
    ///
    /// The probe stays behind both, for a build that vendored nothing and a Mac
    /// with no SAGE in the usual places. It spawns processes, hence last.
    private static func locateMemoryNode() async -> URL? {
        if let chosen = SageNodeChoice.resolve(vendored: SageNodeLocator.vendoredExecutableURL()) {
            return chosen.executable
        }
        let probe = await EnvironmentProbe().run()
        guard let path = probe.sage.executablePath else { return nil }
        return URL(fileURLWithPath: path)
    }

    // MARK: Turns

    /// Whether the owner has stopped Mynah answering.
    ///
    /// Read from the shared file rather than `AppModel`, so the window and the
    /// appliance cannot disagree — and because `retry()` had no pause check at
    /// all, which made it demonstrable without a phone: pause, hit "Ask again"
    /// on a failed exchange, and a real turn ran under a header saying it would
    /// not.
    var isPaused: Bool { PauseState().isPaused() }


    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isPaused else { return }

        // Typing while it thinks used to do nothing whatsoever. The guard was
        // `!isBusy` and returned before clearing the draft, so Return left the
        // sentence sitting in the box and the owner watching a spinner, with no
        // way to tell a refused send from a slow one. On an appliance whose
        // turns run 20–60 s that is most of the time it is being used.
        //
        // Queued rather than sent, because Ollama serves one slot: a second
        // request now would either be refused or would evict the prompt cache
        // the running turn is built on.
        guard !isBusy else {
            queued.append(text)
            draft = ""
            return
        }

        draft = ""
        let exchange = Exchange(question: text)
        exchanges.append(exchange)
        startTurn(id: exchange.id, transcript: text)
    }

    /// What the owner typed while the last turn was still running.
    ///
    /// Sent as **one** question rather than several turns. Three sentences
    /// typed in a row while waiting are almost always one thought — "and the
    /// address", "and their number" — and answering them separately costs
    /// three full turns to say what one turn would have said better.
    private(set) var queued: [String] = []

    /// Starts a turn for everything queued during the last one.
    ///
    /// Joined with newlines, so the model reads them as consecutive lines of a
    /// single message and the transcript records what was actually asked.
    private func flushQueued() {
        guard !queued.isEmpty, !isPaused, !isBusy else { return }
        let text = queued.joined(separator: "\n")
        queued.removeAll()
        let exchange = Exchange(question: text)
        exchanges.append(exchange)
        startTurn(id: exchange.id, transcript: text)
    }

    /// Re-asks a question that failed. The failed attempt contributed nothing to
    /// `history`, so this is a clean second try rather than a continuation.
    func retry(_ id: UUID) {
        guard !isBusy, !isPaused, let index = exchanges.firstIndex(where: { $0.id == id }) else { return }
        let question = exchanges[index].question
        exchanges[index].askedAt = Date()
        exchanges[index].outcome = .thinking
        startTurn(id: id, transcript: question)
    }

    /// The owner's own escape hatch from a long turn. Not an error.
    func stop() {
        guard let active = activeTurn else { return }
        active.task.cancel()
        activeTurn = nil
        // Stop means stop, including whatever was typed while it ran. Draining
        // the queue here would answer Stop by immediately starting another
        // turn, which is the opposite of what the button says. Put back in the
        // box rather than discarded — the owner can press Return again.
        draft = ([queued.joined(separator: "\n"), draft]
            .filter { !$0.isEmpty }).joined(separator: "\n")
        queued.removeAll()
        finish(active.id, with: .failed(.stopped))
    }

    func clear() {
        stop()
        exchanges.removeAll()
        arrivals.removeAll()
    }

    private func startTurn(id: UUID, transcript: String) {
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runTurn(id: id, transcript: transcript)
        }
        activeTurn = (id: id, task: task)
    }

    private func runTurn(id: UUID, transcript: String) async {
        if engine == nil {
            await connect()
        }
        guard let engine else {
            // `trouble` is set by `connect()` on every failing path, but the
            // fallback matters: an exchange left waiting forever is a spinner
            // with no story, which is worse than any wrong sentence.
            finish(id, with: .failed(trouble ?? Self.explain(ConnectionUnavailable())))
            clearActiveTurn(id)
            return
        }

        do {
            let result = try await engine.run(
                transcript: transcript,
                history: threadContext?(transcript) ?? groundingHistory(excluding: id)
            )
            guard !Task.isCancelled else {
                clearActiveTurn(id)
                return
            }
            hasEverAnswered = true
            // Anything another agent sent back, as its own arrival: drawn as a
            // card, and written into the same record the answer above goes
            // into.
            //
            // **Both, not either.** The card is what the owner sees; the record
            // is what Mynah reads back on the next turn. When this only did the
            // first, the window relayed three replies and then told the owner
            // its inbox was empty — because `groundingHistory` is built from
            // the record and the card was never in it.
            let arrivedAt = Date()
            for reply in result.agentReplies {
                arrivals.append(AgentArrival(text: reply, at: arrivedAt))
                recordArrival(reply, arrivedAt)
            }
            finish(
                id,
                with: .answered(
                    Exchange.Answer(
                        text: result.reply,
                        seconds: result.seconds,
                        activity: ToolActivity.phrases(for: result.toolNames),
                        files: result.files
                    )
                )
            )
        } catch {
            if Task.isCancelled || error is CancellationError {
                finish(id, with: .failed(.stopped))
            } else {
                conversationLog.error("turn failed: \(String(describing: error))")
                finish(id, with: .failed(Self.explain(error, staysOnDevice: connectedStaysOnDevice)))
            }
        }
        clearActiveTurn(id)
    }

    /// Only ever resolves a turn that is still waiting, so a late answer cannot
    /// overwrite a Stop the owner already pressed.
    private func finish(_ id: UUID, with outcome: Exchange.Outcome) {
        guard let index = exchanges.firstIndex(where: { $0.id == id }),
              exchanges[index].isThinking else { return }
        exchanges[index].outcome = outcome
        // The one place a turn resolves, so the one place worth writing down.
        // Only answers: a failed or stopped turn is half an exchange, and half
        // an exchange in a record reads as Mynah ignoring somebody.
        guard case .answered(let answer) = outcome else { return }
        let asked = exchanges[index].askedAt
        recordTurn(
            exchanges[index].question,
            answer.text,
            asked,
            asked.addingTimeInterval(answer.seconds),
            answer.files
        )
    }

    private func clearActiveTurn(_ id: UUID) {
        guard activeTurn?.id == id else { return }
        activeTurn = nil
        // The one place a turn ends, so the one place the queue can drain.
        flushQueued()
    }

    /// **What Mynah answers from: exactly what is on the screen.**
    ///
    /// Derived every turn rather than accumulated, and that is the fix. There
    /// used to be a `history` array built from the previous turn's result, which
    /// meant the window's context and the window's contents were two different
    /// records kept in step by nothing. They drifted the moment a message
    /// arrived from the phone — the mirror drew it, the array never saw it — and
    /// the owner watched Mynah fail to see a recipe sitting directly above the
    /// question about it.
    ///
    /// One record cannot drift from itself. The phone's turns come first because
    /// they happened first, then this window's, then `trimmed` keeps the last
    /// few of the whole thing.
    ///
    /// Three exclusions, each deliberate:
    ///
    /// - **The turn being answered.** It is already in `exchanges` by the time
    ///   this runs — `send()` appends before starting — and it is passed to the
    ///   engine as `transcript`. Including it here would ask the question twice.
    /// - **Anything still thinking.** A question with no answer yet is half a
    ///   turn, and half a turn in a history is a model being told it already
    ///   replied when it did not.
    /// - **Anything that failed.** This was the old array's rule too, in
    ///   `retry`'s words: a failed attempt contributed nothing, so asking again
    ///   is a clean second try rather than a continuation.
    private func groundingHistory(excluding active: UUID) -> [BrainMessage] {
        var messages = priorContext()
        for exchange in exchanges where exchange.id != active {
            guard case .answered(let answer) = exchange.outcome else { continue }
            messages.append(BrainMessage(role: .user, content: exchange.question))
            messages.append(BrainMessage(role: .assistant, content: answer.text))
        }
        return Self.trimmed(messages, keepingLastTurns: Self.historyTurnLimit)
    }

    // MARK: History hygiene

    /// Reduces a finished turn to what the *next* turn should remember: the
    /// owner's words and the answer they were given. Nothing else.
    ///
    /// Keeping the tool calls and their results was a real bug on the appliance,
    /// not merely waste. Observed: turn 2 called a memory tool and answered;
    /// turns 3, 4 and 5 then called **no tools at all** and recycled that
    /// answer — including for "can you save a memory?", which should have
    /// written one. With last turn's tool output sitting in context a small
    /// model concludes it already has the facts, so Mynah goes stale the moment
    /// anything changes in what it remembers.
    ///
    /// The system turn goes too (`ToolLoop` prepends its own), as does every
    /// assistant turn that carried only tool calls and no sentence, since
    /// replaying those without their results is incoherent.
    ///
    /// Duplicated from `VoiceBridgeDaemon` on purpose: the originals are
    /// internal to `SageVoiceCore` and this app cannot call them. Behaviour is
    /// kept identical — if one changes, both must.
    static func conversationOnly(_ messages: [BrainMessage]) -> [BrainMessage] {
        messages.compactMap { message in
            switch message.role {
            case .system, .tool:
                return nil
            case .user:
                return message
            case .assistant:
                // Judged on what is kept, not on what arrived — see the same
                // guard in `VoiceBridgeDaemon.conversationOnly` for the whole
                // story. In short: a reply that is non-empty but strips to
                // nothing used to be stored as an empty assistant turn, which
                // goes back on the wire as `content: null` and is refused by the
                // provider from then on. Here it also draws an empty bubble.
                let spoken = ToolLoop.speakable(message.content)
                guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                return BrainMessage(role: .assistant, content: spoken)
            }
        }
    }

    /// Keeps the last `turns` exchanges, trimming from the front rather than
    /// summarising: prefill dominates the cost of a turn, and an old exchange is
    /// not worth re-paying it for.
    static func trimmed(_ messages: [BrainMessage], keepingLastTurns turns: Int) -> [BrainMessage] {
        guard turns > 0 else { return [] }
        var userIndices: [Int] = []
        for (index, message) in messages.enumerated() where message.role == .user {
            userIndices.append(index)
        }
        guard userIndices.count > turns else { return messages }
        return Array(messages[userIndices[userIndices.count - turns]...])
    }

    // MARK: Voice

    func beginRecording() {
        guard let voice, !isRecording, !finishingDictation, !isBusy else { return }
        isRecording = true
        micLevel = 0
        Task {
            do {
                try await voice.begin()
            } catch {
                conversationLog.error("could not start recording: \(String(describing: error))")
                stopSampling()
                isRecording = false
            }
        }
        // The meter is sampled rather than pushed so `VoiceCapture` stays a
        // three-method protocol instead of an observation contract.
        levelSampler = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let voice = self.voice else { return }
                self.micLevel = voice.level
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    /// Puts the words in the field rather than sending them.
    ///
    /// A mishearing that goes straight to a brain holding tools is exactly the
    /// failure the tool allowlist exists to bound; letting the owner read it
    /// first costs one keystroke and removes the whole class.
    func endRecording() {
        guard let voice, isRecording else { return }
        stopSampling()
        isRecording = false
        finishingDictation = true
        Task {
            defer { finishingDictation = false }
            do {
                let spoken = try await voice.finish()
                let trimmed = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                draft = draft.isEmpty ? trimmed : draft + " " + trimmed
            } catch {
                conversationLog.error("could not transcribe: \(String(describing: error))")
            }
        }
    }

    func cancelRecording() {
        guard let voice, isRecording else { return }
        stopSampling()
        isRecording = false
        voice.cancel()
    }

    private func stopSampling() {
        levelSampler?.cancel()
        levelSampler = nil
        micLevel = 0
    }

    // MARK: Error translation

    /// Maps whatever went wrong onto a sentence pair with a verb in it.
    ///
    /// The one place an error becomes owner-facing copy. Nothing that reaches a
    /// `Text` comes from `localizedDescription`, an HTTP status, or an exception
    /// — those go to `conversationLog` and stay there.
    static func explain(_ error: Error, staysOnDevice: Bool = false) -> Exchange.Failure {
        if let backendError = error as? BrainBackendError {
            switch backendError {
            case .missingCredential, .unauthorized:
                return Exchange.Failure(
                    headline: "Mynah can't sign in to its brain.",
                    explanation: "The key it has was refused. Open Settings and paste a new one.",
                    settingsActionTitle: "Open settings",
                    isSevere: true
                )
            case .rateLimited:
                return Exchange.Failure(
                    headline: "Mynah has used up its allowance for now.",
                    explanation: "The company answering for it caps how much you can ask at once. "
                        + "Wait a few minutes and ask again.",
                    canRetry: true
                )
            case .unreachable:
                // A brain that runs here cannot be unreachable for want of a
                // network. Telling that owner to check their Wi-Fi sends them
                // to inspect the one thing that is definitely fine, for a model
                // that was never installed.
                guard !staysOnDevice else {
                    return Exchange.Failure(
                        headline: "Mynah hasn't got its own brain on this Mac yet.",
                        explanation: "The brain that runs here still has to be installed before "
                            + "Mynah can use it. Open Settings and choose where your words go.",
                        settingsActionTitle: "Open settings",
                        isSevere: true
                    )
                }
                return Exchange.Failure(
                    headline: "Mynah can't reach its brain.",
                    explanation: "Check this Mac is online, then ask again.",
                    canRetry: true,
                    isSevere: true
                )
            case .misconfigured, .badResponse, .malformedResponse, .requestRejected:
                return Exchange.Failure(
                    headline: "Mynah couldn't finish that.",
                    explanation: "Something went wrong at the other end. Ask again — it usually "
                        + "works the second time.",
                    canRetry: true,
                    isSevere: true
                )
            }
        }

        if let loopError = error as? ToolLoopError {
            switch loopError {
            case .emptyReply:
                return Exchange.Failure(
                    headline: "Mynah didn't have an answer for that.",
                    explanation: "Try asking it a different way — it does better with a whole "
                        + "sentence than a couple of words.",
                    canRetry: true
                )
            case .replyRanLong:
                // Names the length, because that is the thing the owner can
                // change. The old copy sent him to rewrite a question that was
                // never at fault.
                return Exchange.Failure(
                    headline: "That one ran longer than Mynah could finish.",
                    explanation: "It was still writing when it ran out of room. Ask for it "
                        + "again in two halves, or ask for a shorter version, and it will "
                        + "get there.",
                    canRetry: true
                )
            case .noTools, .toolAllowlistMatchedNothing:
                return memoryUnreachable
            }
        }

        if error is MCPClientError || error is CompositeToolSource.Failure {
            return memoryUnreachable
        }

        return Exchange.Failure(
            headline: "Mynah couldn't finish that.",
            explanation: "Ask it again. If it keeps happening, quit Mynah and open it once more.",
            canRetry: true,
            isSevere: true
        )
    }

    /// The engine went missing without `connect()` recording a reason. Its own
    /// type so the generic branch of `explain(_:)` handles it, rather than a
    /// second copy of the same sentence pair.
    private struct ConnectionUnavailable: Error {}

    private static let memoryUnreachable = Exchange.Failure(
        headline: "Mynah can't get to what it remembers.",
        explanation: "Quit Mynah and open it again. Everything it knows is still on this Mac.",
        isSevere: true
    )
}
