import AppKit
import Observation
import OSLog
import SageVoiceCore
import SwiftUI

// MARK: - What the owner chose

/// The brain the owner picked, kept so the app can still answer "where do my
/// words go?" after a restart.
///
/// Setup holds the choice in `SetupModel` for the length of the flow and then
/// drops it; only the API key is written to disk. That is enough to *run* but
/// not enough to *report*, and a settings screen that cannot name where the
/// owner's speech goes is worse than no settings screen.
struct BrainChoice: Codable, Equatable, Sendable {
    var optionID: String
    var label: String
    var backendIdentifier: String
    var modelName: String?
    var keepsWordsOnDevice: Bool

    init(_ option: BrainSetupOption) {
        self.optionID = option.id.rawValue
        self.label = option.label
        self.backendIdentifier = option.backendIdentifier
        self.modelName = option.modelName
        self.keepsWordsOnDevice = option.keepsWordsOnDevice
    }

    /// Where the owner's words end up, in a name they would recognise.
    var destination: String {
        if keepsWordsOnDevice { return "This Mac" }
        return MynahCopy.company(forBackend: backendIdentifier) ?? "A company"
    }

    /// The provider a pasted key belongs to. Goes through the option's own seam
    /// rather than the backend string, which is what made "Google" resolve to
    /// nothing and hid the key rows entirely.
    var keyProvider: String? {
        BrainSetupOptionID(rawValue: optionID)?.keyProviderIdentifier
    }

    var needsAKey: Bool {
        guard let keyProvider else { return false }
        return APIKeyOnboarding.instructions(forProvider: keyProvider) != nil
    }
}

/// Reading `BrainChoice` back out of where the app already keeps the decision.
///
/// This used to be a second store with its own defaults key, written only by
/// this screen's previews — so the owner could finish setup and still be told
/// their brain "wasn't recorded", because the two halves of the app were writing
/// and reading different keys. There is now exactly one record of what the owner
/// picked, `BrainSelectionStore`, written once when they press "Start using
/// Mynah"; this is a read-through projection of it for display.
///
/// `UserDefaults` rather than the 0600 key file, in both cases: this records
/// *which* brain, which is a preference, not a credential. The credential stays
/// in `KeyStorage` where it is already protected.
enum BrainChoiceStore {

    static func record(_ option: BrainSetupOption, defaults: UserDefaults = .standard) {
        BrainSelectionStore.save(option, defaults: defaults)
    }

    static func current(defaults: UserDefaults = .standard) -> BrainChoice? {
        BrainSelectionStore.current(defaults).map(BrainChoice.init)
    }

    static func clear(defaults: UserDefaults = .standard) {
        BrainSelectionStore.clear(defaults)
    }
}

// MARK: - The phone seam

/// What Mynah knows about the phone it answers.
struct PhoneStatus: Sendable, Equatable {
    /// Whether the Signal link this Mac uses is present. Not whether a
    /// message has ever arrived — that is a different, and slower, question.
    var isReachable: Bool
    /// Redacted for display. The full number is never rendered.
    var linkedNumber: String?
    /// For the diagnostics report, never for the owner.
    var socketPath: String

    /// The same question on the other channel: whether the WhatsApp bridge's
    /// events socket is there.
    ///
    /// **Weaker than `isReachable`, and the comment here used to claim they were
    /// equivalent.** It said `bridge.js` "unlinks it on the way out". It does
    /// not: `createEventSocket` returns a `stop()` that unlinks, `stop()` has no
    /// call site anywhere in the bridge, and there is no SIGTERM, SIGINT or exit
    /// handler in any of it. The only things that remove the file are the next
    /// start's `clearStaleSocket` and `SignalBackgroundServices.enable`.
    ///
    /// So this answers "was a bridge started" rather than "is a bridge running".
    /// The gap is reachable: remove Mynah from WhatsApp's Linked Devices and the
    /// bridge exits on `loggedOut` leaving the socket behind, while `creds.json`
    /// stays on disk — so the row reads Connected, in green, permanently, on the
    /// one screen an owner checks when nothing is being answered.
    ///
    /// Turning the channel off no longer leaves it: `enable` removes the socket
    /// on that path now. What is still outstanding is a bridge that dies on its
    /// own, which needs a liveness check rather than a `stat` — filed rather
    /// than bodged, because a wrong answer here is what this comment was.
    var whatsAppIsReachable: Bool = false

    /// Whether this Mac holds a WhatsApp session at all — WhatsApp's answer to
    /// `linkedNumber != nil`, and the difference between "not set up yet" and
    /// "set up and not running".
    var whatsAppIsLinked: Bool = false

    /// Which channels the owner asked for.
    ///
    /// **Reachability is only a fault on a channel that is meant to be
    /// running**, and without this the row could not tell the difference. A Mac
    /// answering WhatsApp with no Signal account was reported as unreachable,
    /// permanently, because the only thing this type looked at was a socket
    /// signal-cli would never create. The default matches
    /// `ChannelSelectionStore`'s: an absent choice is the Signal every existing
    /// install already has.
    var channels: ChannelSelection = .signalOnly

    static let unknown = PhoneStatus(isReachable: false, linkedNumber: nil, socketPath: "")

    /// The same reading, judged against the channels the owner actually chose.
    ///
    /// Applied by the caller rather than read here because `PhoneLinking` is a
    /// `Sendable` value that reaches the filesystem and nothing else — handing
    /// it a `UserDefaults` to read the selection from would give it a second
    /// source of truth for a setting `SettingsModel` already holds.
    func answering(on channels: ChannelSelection) -> PhoneStatus {
        var copy = self
        copy.channels = channels
        return copy
    }

    /// Where one channel has got to. `nil` when the owner did not ask for it,
    /// which is not a state worth reporting on.
    ///
    /// Split per channel because the answer differs per channel the moment
    /// there are two of them: a Mac with WhatsApp up and no Signal number is not
    /// "not connected", it is connected on the channel it has.
    enum Reach: Equatable {
        case up
        /// Nothing to connect. Waiting will not fix it; linking will.
        case notLinked
        /// Linked and not answering — starting, or genuinely down.
        case down
    }

    func reach(_ kind: ChannelKind) -> Reach? {
        guard channels.includes(kind) else { return nil }
        switch kind {
        case .signal:
            if isReachable { return .up }
            return linkedNumber == nil ? .notLinked : .down
        case .whatsapp:
            if whatsAppIsReachable { return .up }
            return whatsAppIsLinked ? .down : .notLinked
        }
    }

    private var reaches: [(kind: ChannelKind, reach: Reach)] {
        ChannelKind.allCases.compactMap { kind in reach(kind).map { (kind, $0) } }
    }

    /// Whether every channel the owner turned on is answering.
    ///
    /// The pill's tone, and deliberately not `isReachable`: that one is a fact
    /// about signal-cli, and this is the question the row is asking.
    var isReachableOnEveryChosenChannel: Bool {
        let all = reaches
        return !all.isEmpty && all.allSatisfy { $0.reach == .up }
    }

    /// What "Can Mynah reach it" says, and the reason it is a function.
    ///
    /// It had two branches for four states, all four of them about Signal. Out
    /// of the view so each one can be asserted rather than trusted.
    ///
    /// - No account linked is the state a new owner is in, and it used to be
    ///   told to turn answering off and on — advice that cannot work, because
    ///   the switch has no account to connect.
    /// - **Still starting** is the ordinary state for the first ten seconds
    ///   after launch. Measured on the owner's Mac: signal-cli's daemon began at
    ///   07:28:55 and its socket appeared at 07:29:04. Nine seconds is how long
    ///   a JVM takes, and none of it is a fault.
    /// - Only the last branch is a problem worth acting on.
    func reachabilityDetail(helper: BackgroundHelperState?) -> String {
        let all = reaches
        guard !all.isEmpty else {
            return "Nothing is switched on above, so there is no way to message Mynah yet."
        }
        if all.allSatisfy({ $0.reach == .up }) {
            return "The link between this Mac and \(Self.list(all.map(\.kind))) is up."
        }
        let notLinked = all.filter { $0.reach == .notLinked }.map(\.kind)
        let down = all.filter { $0.reach == .down }.map(\.kind)
        let up = all.filter { $0.reach == .up }.map(\.kind)

        // Named first, because it is the one thing on this row the owner can act
        // on — and saying "up on the other one" first would bury it.
        if !notLinked.isEmpty {
            let noun = notLinked.count == 1 ? "isn't linked yet" : "aren't linked yet"
            var sentence = "\(Self.list(notLinked)) \(noun) — link \(notLinked.count == 1 ? "it" : "them") above first."
            if !up.isEmpty {
                sentence += " \(Self.list(up)) \(up.count == 1 ? "is" : "are") answering in the meantime."
            }
            return sentence
        }
        if helper == .running {
            let verb = down.count == 1 ? "takes" : "take"
            return "Starting up — \(Self.list(down)) \(verb) about ten seconds after Mynah opens."
        }
        return "Mynah is starting the private link to \(Self.list(down)). If this does not "
            + "change, turn answering off and on once."
    }

    /// The word in the pill.
    ///
    /// "Not connected" is alarming and, for the first ten seconds, wrong: it
    /// describes a fault where there is a JVM starting. launchd already tells us
    /// which of the two it is, and that answer was on screen two rows down
    /// without being used here.
    ///
    /// "Signal only" and "WhatsApp only" exist because with two channels chosen,
    /// one working and one not, both of the old answers were lies.
    func reachabilityLabel(helper: BackgroundHelperState?) -> String {
        let all = reaches
        guard !all.isEmpty else { return "Not connected" }
        if all.allSatisfy({ $0.reach == .up }) { return "Connected" }
        if let only = all.first(where: { $0.reach == .up }), all.count > 1 {
            return "\(only.kind.displayName) only"
        }
        if all.contains(where: { $0.reach == .down }), helper == .running { return "Starting" }
        return "Not connected"
    }

    /// "Signal and WhatsApp", not "signal, whatsapp".
    private static func list(_ kinds: [ChannelKind]) -> String {
        let names = kinds.map(\.displayName)
        guard let last = names.last else { return "nothing" }
        return names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
    }
}

/// How the app reads, and changes, which phone Mynah answers.
///
/// **The note that used to be here said unlinking was impossible, and it had
/// gone stale.** It claimed the allowlist was read once from the environment
/// with no writer — true when it was written, and no longer: the daemon is
/// handed `--allow <account>` in a plist that `SignalServiceConfiguration`
/// regenerates from `SignalTooling.linkedNumber()` every time answering is
/// reconciled. signal-cli's own account store is the single source of truth, so
/// removing the account from it is a complete unlink rather than half of one.
protocol PhoneLinking: Sendable {
    var status: PhoneStatus { get }
    var canUnlink: Bool { get }
    /// - Returns: what to tell the owner afterwards, or nil when it went
    ///   cleanly. Not `throws`: the two halves of an unlink fail independently
    ///   and "it worked, but finish it on your phone" is not an error.
    func unlink() async throws -> String?
}

/// Reads the real state of the messaging bridge on this Mac.
struct SignalPhoneLink: PhoneLinking {

    enum Failure: LocalizedError {
        case noAccount
        case noHelper
        /// It ran and the keys are still there. Carries its own wording, because
        /// the caller cannot tell from the outside which half failed.
        case stillLinked(String)

        var errorDescription: String? {
            switch self {
            case .noAccount: return "There is no Signal account on this Mac to unlink."
            case .noHelper: return "Mynah could not find signal-cli, so it cannot unlink the account."
            case .stillLinked(let why): return why
            }
        }
    }

    var homeDirectory: String = NSHomeDirectory()
    var environment: [String: String] = ProcessInfo.processInfo.environment

    /// **Both channels, asked the same way.** This reported only on signal-cli's
    /// socket, so a Mac set up for WhatsApp alone was permanently "Not
    /// connected" over an appliance that was answering — the row asked about a
    /// file signal-cli would never create.
    ///
    /// The WhatsApp equivalent is NOT exact, though this used to say it was —
    /// the bridge never unlinks its socket. See `whatsAppIsReachable`.
    var status: PhoneStatus {
        let path = socketPath
        return PhoneStatus(
            isReachable: FileManager.default.fileExists(atPath: path),
            linkedNumber: redactedNumber,
            socketPath: path,
            whatsAppIsReachable: FileManager.default.fileExists(
                atPath: WhatsAppClient.defaultSocketPath()
            ),
            whatsAppIsLinked: WhatsAppPairing.isPaired(
                sessionDirectory: WhatsAppPairing.defaultSessionDirectory()
            )
        )
    }

    /// Only when there is something to unlink and something to do it with. A
    /// button that appears and then reports a missing binary is worse than no
    /// button.
    var canUnlink: Bool {
        SignalTooling.linkedNumber() != nil && SignalTooling.helper(environment: environment) != nil
    }

    func unlink() async throws -> String? {
        guard let account = SignalTooling.linkedNumber() else { throw Failure.noAccount }
        guard let helper = SignalTooling.helper(environment: environment) else { throw Failure.noHelper }

        let outcome = await SignalUnlink(helper: helper).run(account: account)
        // The keys are still on disk, so nothing was unlinked and saying
        // otherwise would leave the owner believing they can link a new phone.
        guard outcome.canRelink else {
            throw Failure.stillLinked(outcome.note ?? "Mynah could not unlink this Mac.")
        }
        return outcome.note
    }

    private var socketPath: String {
        switch SignalEndpoint.defaultUnixSocket(homeDirectory: homeDirectory) {
        case .unixSocket(let path): return path
        case .tcp(let host, let port): return "\(host):\(port)"
        }
    }

    private var redactedNumber: String? {
        if let linked = SignalTooling.linkedNumber() {
            return SignalSenderAllowlist.redact(linked)
        }
        guard let allowlist = try? SignalSenderAllowlist.fromEnvironment(environment: environment) else {
            return nil
        }
        let names = allowlist.identities
            .map { SignalSenderAllowlist.redact($0.description) }
            .sorted()
        return names.first
    }
}

// MARK: - How Mynah hears and speaks

/// The speech half of the appliance, as facts rather than settings.
///
// MARK: - Claims about where the owner's words go

/// The sentences in Settings that are promises rather than descriptions.
///
/// Named constants because they are **privacy claims**, and a privacy claim
/// should not be an anonymous literal inside a view body. Two reasons, and the
/// second one is why this type exists at all:
///
/// 1. A test can assert on the value. The alternative — reading this file off
///    disk and grepping it — cannot tell a claim from a comment *about* a
///    claim, so it fails on the honesty of the note recording what changed and
///    the only ways to make it pass are deleting that note or paraphrasing it
///    until the grep misses. Both make the codebase quieter about its own
///    history to satisfy a test.
/// 2. It puts every such promise in one place, where somebody adding a feature
///    can find the sentences their feature might have just falsified.
///
/// That is not hypothetical. `microphone` below used to read *"Your phone.
/// Mynah never listens through this Mac's microphone — it only hears the voice
/// notes you send it."* Shipping hold-to-talk made it false, and on a product
/// whose whole argument is where your words go, a Settings sentence one release
/// out of date is the most expensive thing this app can say.
enum PrivacyClaim {

    /// Deliberately not "never".
    ///
    /// "Never" was the wrong promise even before it became untrue — it is a
    /// claim about capability, and what an owner actually needs is a claim
    /// about *control*: nothing opens the microphone except them, holding a
    /// button. That survives the feature instead of being contradicted by it.
    static let microphone = "Your phone, or this Mac. Mynah opens the microphone only while "
        + "you hold the record button in the composer — never on its own, and there is no "
        + "wake word. Speech is turned into words on this Mac either way."

    /// What the update check tells a third party.
    static let updateCheckReach = "The update check asks GitHub every fifteen minutes whether a "
        + "newer version has been released. That request tells GitHub a Mac asked, which is a third "
        + "party learning this machine exists — the one thing Mynah does that you did not ask "
        + "for by speaking. Turn it off and Mynah never contacts GitHub at all."

    /// **Restored after it was lost in a density pass, which is why it is here
    /// rather than inline.**
    ///
    /// The old privacy row ended "Nothing is downloaded or installed on its
    /// own." The rearrangement kept the outbound half — what GitHub learns —
    /// and dropped the inbound one, so on a section headed "what leaves this
    /// Mac" the question an owner actually has about an update check no longer
    /// had an answer. Everything left was true; the reassurance was simply
    /// gone, which is the most expensive shape a copy edit can take.
    ///
    /// **Rewritten when Mynah learned to fetch its own update, because the
    /// second half stopped being true.** It used to end "a newer version is
    /// something you go and get", and from 1.2.5 it is something Mynah gets —
    /// when you press the button, never before. A privacy claim that survives
    /// the feature it describes by being vague is worse than no claim; what the
    /// owner is owed here is the trigger, which is still them.
    static let updateCheckNoAutoInstall = "Nothing is downloaded or installed on its own. Press "
        + "Update and Mynah fetches that release, checks it was signed by the same developer as "
        + "this copy, and puts it in place — and goes on running the copy you have until you "
        + "restart it."

    /// The second thing that can happen without the owner speaking, and the
    /// only one that puts a message on their phone.
    ///
    /// Written as a claim rather than left to the Settings row because the
    /// Privacy screen's whole promise is that everything unprompted is listed
    /// there. A feature that sends Signal messages on a timer and is described
    /// only on the screen where it is switched on would break that promise on
    /// the day it shipped.
    static let checkingOnThings = "Mynah can check your agent inbox and its own task list on a "
        + "timer and message you when something has changed. It is off until you turn it on, and "
        + "it says nothing when nothing has changed. Everything it looks at is on this Mac or on "
        + "your own SAGE node."

    /// The About caption, composed rather than written out.
    ///
    /// This is the enrolment half of the guarantee, and it is the half that was
    /// missing. Asserting that every member of this type is rendered protects
    /// only what somebody remembered to put in it, and the sentence most likely
    /// to be dropped is the one nobody thought to enrol. Composing the caption
    /// *from* the members inverts that: a claim cannot be quietly deleted from
    /// the screen without deleting it from here, where a test can see it.
    static var aboutCaption: String { "\(updateCheckReach) \(updateCheckNoAutoInstall)" }
}

/// There is deliberately no microphone picker here, and the reason changed
/// with hold-to-talk. It used to be that nothing in this product recorded from
/// the Mac at all. `MicrophoneVoiceCapture` now does, while the owner holds the
/// composer's record button — so the honest reason is no longer "that does not
/// happen" but "macOS already owns that choice". Input device selection lives
/// in System Settings, and a second picker here would be a second answer to one
/// question, which is how the two pause stores happened.
struct SpeechFacts: Sendable, Equatable {
    var transcriberPath: String?
    var modelPath: String?

    var isReady: Bool { transcriberPath != nil && modelPath != nil }

    /// "Large (turbo)" from `ggml-large-v3-turbo-q5_0.bin`. The filename itself
    /// belongs in the diagnostics report, not on a settings row.
    var modelName: String? {
        guard let modelPath else { return nil }
        let file = (modelPath as NSString).lastPathComponent.lowercased()
        let size: String
        switch true {
        case file.contains("large"): size = "Large"
        case file.contains("medium"): size = "Medium"
        case file.contains("small"): size = "Small"
        case file.contains("base"): size = "Base"
        case file.contains("tiny"): size = "Tiny"
        default: return (modelPath as NSString).deletingPathExtension.components(separatedBy: "/").last
        }
        return file.contains("turbo") ? "\(size) (turbo)" : size
    }

    static func detect() -> SpeechFacts {
        if let executable = WhisperKitServerBundleLocator.bundledExecutable(),
           let model = WhisperKitModelLocator.localModelPath(
                named: "openai_whisper-large-v3-v20240930_626MB"
           ) {
            return SpeechFacts(
                transcriberPath: executable.path,
                modelPath: model.path
            )
        }
        let discovery = LocalASRDiscovery()
        return SpeechFacts(
            transcriberPath: discovery.firstExecutable()?.path,
            modelPath: discovery.firstModel()?.path
        )
    }
}

// MARK: - Model

/// Everything the settings screen has to go and find out.
///
/// The environment probe is slow enough to notice (it shells out and talks to a
/// local daemon), so it runs once behind the screen and only the Advanced
/// disclosure is gated on it. Nothing above the fold waits.
@MainActor
@Observable
final class SettingsModel {

    /// The result of re-checking a stored key, in the validator's own words.
    enum CheckState: Equatable {
        case idle
        case checking
        case good(String)
        case bad(String)
    }

    private let log = MynahLog(category: "settings")
    private let defaults: UserDefaults
    private let phoneLink: any PhoneLinking
    private let calls: CallSettingsStore
    private let callPreview = CallVoicePreview()

    private(set) var probe: EnvironmentProbeResult?
    private(set) var isProbing = false
    private(set) var brain: BrainChoice?

    /// What the appliance last reported it was running.
    ///
    /// Read fresh rather than cached: the owner may have restarted the daemon
    /// onto a different provider since this screen opened, and a stale answer to
    /// "where do my words go" is the failure this exists to fix.
    var appliance: ApplianceStatus? { ApplianceStatus.current() }

    private(set) var speech: SpeechFacts
    private(set) var phone: PhoneStatus
    private(set) var checkState: CheckState = .idle

    // MARK: Calls
    //
    // Mirrored out of `CallSettingsStore` rather than read through it on every
    // draw, because `@Observable` cannot see into `UserDefaults` and a row bound
    // straight to the store would not redraw when the owner changed it.

    private(set) var callVoices: CallVoiceCatalogue = .checking
    private(set) var callVoice: String
    private(set) var personaCalls: Bool
    private(set) var personaReady = false
    private(set) var callSpeed: Double
    private(set) var sendsCallTranscript: Bool
    private(set) var isPlayingCallVoice = false
    /// One sentence for the owner when a preview will not play. The reason goes
    /// to the log; the synthesizer's own wording names ports and Python scripts.
    private(set) var callVoiceProblem: String?

    /// What the last unlink attempt left the owner to do, if anything.
    private(set) var unlinkNote: String?

    // MARK: Updates
    //
    // Mirrored out of the preferences file for the same reason the call
    // settings are: `@Observable` cannot see a file being written, so a row
    // bound straight through the store would not redraw when the owner set it.

    /// **Every one of these forwards to `UpdateWatch`, which owns them.**
    ///
    /// They used to live here, and that was fine while Settings was the only
    /// place an update could be seen. It is not any more: the banner under the
    /// header offers the same swap, and two objects each holding an install task
    /// can each start one. Two copies of Mynah replacing the same bundle at once
    /// is the single failure in this feature that leaves an owner with no working
    /// app, so there is one owner and this screen is a view onto it.
    ///
    /// Forwarded rather than having the views reach for `UpdateWatch.shared`
    /// themselves, because `SettingsView` takes an injected model in previews and
    /// tests, and a view that reaches past its model for state is one that cannot
    /// be shown without the real thing behind it.
    private var updates: UpdateWatch { UpdateWatch.shared }

    var update: UpdateAvailability? { updates.availability }
    typealias InstallState = UpdateWatch.InstallState
    var installState: InstallState? { updates.installState }
    var installedAndWaiting: String? { updates.installedAndWaiting }

    private(set) var checksForUpdates: Bool

    /// What launchd says about the background helper, or `nil` before the first
    /// answer. Read rather than mirrored from the switch — see
    /// `backgroundHelperRow` for why those are not the same question.
    private(set) var helperState: BackgroundHelperState?
    private let backgroundServices: any SignalBackgroundServicing

    func refreshHelperState() async {
        helperState = await backgroundServices.state()
    }
    private let updatePreferences: URL
    private let proactivePreferences: URL
    private let proactiveLedger: URL
    private let calendarPreferences: URL
    private let calendarLedger: URL

    init(
        defaults: UserDefaults = .standard,
        callPreferences: URL = CallPreferences.defaultFileURL(),
        updatePreferences: URL = UpdatePreferences.defaultFileURL(),
        proactivePreferences: URL = ProactivePreferences.defaultFileURL(),
        proactiveLedger: URL = ProactiveLedger.defaultFileURL(),
        calendarPreferences: URL = CalendarPreferences.defaultFileURL(),
        calendarLedger: URL = CalendarLedger.defaultFileURL(),
        phoneLink: any PhoneLinking = SignalPhoneLink(),
        backgroundServices: any SignalBackgroundServicing = SignalBackgroundServiceManager.shared
    ) {
        self.backgroundServices = backgroundServices
        // Call settings are a file rather than defaults, because the daemon has
        // to read them and it does not share this process's defaults domain.
        let calls = CallSettingsStore(fileURL: callPreferences)
        self.defaults = defaults
        self.phoneLink = phoneLink
        self.calls = calls
        self.brain = BrainChoiceStore.current(defaults: defaults)
        self.speech = SpeechFacts.detect()
        // From the injected defaults rather than the property's own initialiser,
        // which reads `.standard` — a test with a scratch domain would otherwise
        // judge reachability against whatever this Mac is really set to.
        self.channels = ChannelSelectionStore.current(defaults)
        self.phone = phoneLink.status.answering(on: ChannelSelectionStore.current(defaults))
        self.callVoice = calls.voice
        self.personaCalls = calls.personaVoice
        self.callSpeed = calls.speed
        self.sendsCallTranscript = calls.sendsTranscript
        self.updatePreferences = updatePreferences
        self.checksForUpdates = UpdatePreferences.load(from: updatePreferences).checksForUpdates
        self.proactivePreferences = proactivePreferences
        self.proactiveLedger = proactiveLedger
        let proactive = ProactivePreferences.load(from: proactivePreferences)
        self.checksOnThings = proactive.isOn
        self.checksEveryMinutes = proactive.clampedMinutes
        self.calendarPreferences = calendarPreferences
        self.calendarLedger = calendarLedger
        // One read for both fields. Two `load` calls would be two chances for
        // them to disagree about the same file.
        let calendar = CalendarPreferences.load(from: calendarPreferences)
        self.mirrorsToCalendar = calendar.isOn
        self.calendarTarget = calendar.target
    }

    /// Which apps the owner wants to be able to message Mynah on.
    ///
    /// Read from `ChannelSelectionStore` rather than mirrored into a second
    /// place: the daemon's plist is written from the same store, so a value here
    /// that disagreed with it would be a screen describing an appliance that
    /// does not exist.
    private(set) var channels: ChannelSelection = ChannelSelectionStore.current()

    /// - Returns: whether it changed. The caller reconciles launchd only when it
    ///   did, because a reconcile that changes nothing still costs the owner a
    ///   restart of signal-cli when it decides it cannot tell.
    @discardableResult
    func setChannels(_ selection: ChannelSelection) -> Bool {
        guard selection != channels else { return false }
        // **The empty set is refused here rather than at the plist.** It is a
        // legitimate value for `ChannelSelection` — an appliance in setup, with
        // nothing chosen yet — but it is not something the owner can choose from
        // this screen without making Mynah unreachable by every route it has.
        // The control below cannot produce it; this is the guard that says so.
        guard !selection.isEmpty else {
            log.error("refusing to turn off every channel from Settings; the appliance would answer nobody")
            return false
        }
        channels = selection
        ChannelSelectionStore.save(selection, to: defaults)
        // The reachability row two groups down is judged against this, and it is
        // re-read on a timer that has just gone to sleep. Without this the owner
        // switches to WhatsApp and the row goes on reporting Signal's socket for
        // up to two seconds — which is exactly when they are looking at it.
        phone = phone.answering(on: selection)
        return true
    }

    /// Whether this build can actually run WhatsApp.
    ///
    /// A bundle built without `provision-node.sh` has no interpreter, and
    /// offering a switch that installs a helper launchd cannot start would teach
    /// the owner their choices are not real. Same rule as the unlink button
    /// three rows down.
    ///
    /// **`SignalTooling.linkedNumber()`, not `phone.linkedNumber`.** The second
    /// is redacted for display — `+60******767` — and
    /// `ChannelSelectionStore.whatsAppNumbers` keeps the digits out of whatever
    /// it is handed, so this derived an allowlist of `60767`: a number that is
    /// nobody's, in a field labelled "who may talk to the appliance".
    ///
    /// It reached no plist, because the real one is built from
    /// `SignalServiceConfiguration.current()` — so this was one call site away
    /// from being a bridge that answers a stranger, or more likely nobody. Same
    /// confusion as the one this release exists to fix, one field over: a value
    /// for the owner to read is not a value to identify them by.
    var whatsAppAvailability: WhatsAppServiceConfiguration.Availability {
        WhatsAppServiceConfiguration.availability(
            Bundle.main.bundleURL.appendingPathComponent("Contents", isDirectory: true),
            signalAccount: SignalTooling.linkedNumber(),
            defaults: defaults
        )
    }

    var canRunWhatsApp: Bool {
        if case .ready = whatsAppAvailability { return true }
        return false
    }

    /// What to say under the channel picker, which is not one sentence.
    ///
    /// **It was one sentence chosen off a Bool, and for a whole class of owner
    /// it was false.** `canRunWhatsApp` is nil-checking a configuration that
    /// fails to build for two unrelated reasons, and the missing-Node one got
    /// the message: an owner with a perfectly good build and no Signal number
    /// linked was told "This build of Mynah can only do Signal" — which is
    /// wrong about the build and wrong about them, and named nothing they could
    /// do. It is the first screen a WhatsApp-only owner sees.
    var channelChoiceDetail: String { Self.channelChoiceDetail(for: whatsAppAvailability) }

    /// Static so a test can ask for all three sentences.
    ///
    /// Through the model it could only ever get one: `whatsAppAvailability`
    /// reads `Bundle.main`, which under XCTest is the test runner and has no
    /// vendored Node — so every case but `.notInThisBuild` was unreachable from
    /// a test, which is precisely how the wrong sentence shipped.
    static func channelChoiceDetail(for availability: WhatsAppServiceConfiguration.Availability) -> String {
        switch availability {
        case .ready:
            return "Everything works the same on either one — voice notes, photos, documents, "
                + "calls. Pick both and Mynah answers each in its own thread."
        case .notInThisBuild:
            return "This build of Mynah can only do Signal. A build with WhatsApp carries its own "
                + "copy of Node, and this one doesn't have it."
        case .noNumberToAllow:
            // The door. Pairing writes the number itself — see
            // `WhatsAppLinkSheet.number(inLinkedAccount:)` — so the owner does
            // not have to link Signal to use WhatsApp, which is exactly what the
            // old sentence implied they had to do.
            return "Mynah needs to know which number is yours before it will answer WhatsApp, and "
                + "nothing here has told it yet. Link WhatsApp below and it takes the number from "
                + "the account you scan with. Linking Signal would also do it."
        }
    }

    /// Whether this Mac holds a WhatsApp session, and the sentence to say about
    /// it.
    ///
    /// Recomputed on read rather than cached: pairing happens in a sheet that
    /// writes the file this looks at, and a cached answer would leave the row
    /// saying "not linked" over an account that had just been linked.
    var whatsAppPairing: (isPaired: Bool, detail: String) {
        let paired = WhatsAppPairing.isPaired(sessionDirectory: WhatsAppPairing.defaultSessionDirectory())
        return (
            paired,
            paired
                ? "Mynah listens to the thread you send yourself on WhatsApp. Messages from "
                    + "anyone else are ignored."
                : "Mynah hasn't been linked to WhatsApp yet. Linking shows a square you scan "
                    + "from Linked Devices on your phone."
        )
    }

    /// Where the vendored bridge lives inside this bundle, or `nil` on a build
    /// that did not vendor it. The pairing sheet needs both paths and must not
    /// be offered without them.
    ///
    /// **Gated on the executables and nothing else, which it was not.** This
    /// asked `inside(...)` for a whole configuration, and that also fails when
    /// there is no number to allowlist — so the one owner who most needs to
    /// pair, because pairing is what would give them a number, was the owner
    /// this returned `nil` to. The allowlist is not this question.
    var whatsAppExecutables: (node: URL, bridge: URL)? {
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents", isDirectory: true)
        switch WhatsAppServiceConfiguration.availability(
            contents,
            signalAccount: SignalTooling.linkedNumber(),
            defaults: defaults
        ) {
        case .ready(let configuration):
            return (configuration.node, configuration.bridge)
        case .noNumberToAllow:
            return (
                contents.appendingPathComponent("Resources/node/bin/node"),
                contents.appendingPathComponent("Resources/whatsapp/bridge.js")
            )
        case .notInThisBuild:
            return nil
        }
    }

    /// Whether this bundle carries the WhatsApp bridge at all.
    ///
    /// Distinct from `canRunWhatsApp`, which additionally requires a number to
    /// allowlist. The controls that *lead to* a number — the picker and the
    /// pairing row — have to be gated on this one, or they are switched off by
    /// the absence of the thing they exist to produce.
    var whatsAppIsInThisBuild: Bool {
        if case .notInThisBuild = whatsAppAvailability { return false }
        return true
    }

    /// Said out loud rather than swallowed: the owner has just pressed Unlink
    /// and the row will still say Linked, so silence here is the screen
    /// disagreeing with itself for no stated reason.
    func forgetWhatsAppFailed(_ error: Error) {
        log.error("could not forget the WhatsApp session: \(error.localizedDescription)")
    }

    var canUnlinkPhone: Bool { phoneLink.canUnlink }

    /// The option behind `brain`, read from this model's own defaults.
    ///
    /// Not a computed property on `BrainChoice`: that type has no idea which
    /// suite it came from, and a preview's throwaway defaults would silently
    /// answer with the real Mac's stored choice.
    var brainOption: BrainSetupOption? {
        BrainSelectionStore.current(defaults)
    }

    /// *Brain* providers with a key stored on this Mac. Real, persisted fact —
    /// shown when the brain choice itself was never recorded, so the screen
    /// still has something true to say.
    ///
    /// **Filtered, because the key file is no longer brains only.** It is read
    /// whole and rendered under the Brain heading as "Keys saved on this Mac",
    /// and it now also holds `brave-search` — a search provider, which has never
    /// been a brain. Unfiltered, an owner who connected search and no brain
    /// would be shown a Brain group announcing that he had one. Worse than a
    /// cosmetic slip: this row exists precisely for the case where nothing else
    /// on the screen knows what the brain is, so it is the one statement he has
    /// to take on trust.
    var providersWithKeys: [String] {
        KeyStorage.load().keys
            .filter { APIKeyOnboarding.instructions(forProvider: $0) != nil }
            .sorted()
    }

    func refresh() {
        brain = BrainChoiceStore.current(defaults: defaults)
        speech = SpeechFacts.detect()
        phone = phoneLink.status.answering(on: channels)
    }

    /// How often "Can Mynah reach it" is asked again while the screen is open.
    ///
    /// It is a `stat()` on one path, so this is nearly free. Two seconds because
    /// the thing it watches for appears without warning and the owner is
    /// *already looking at the row* when it does.
    static let phoneWatchInterval: Duration = .seconds(2)

    /// Keeps the reachability row honest while somebody is watching it.
    ///
    /// **It was read once, on appear, and never again.** The socket is created
    /// by signal-cli a few seconds after launch — longer on a cold Mac — so
    /// opening Settings early left "Not connected" on the screen permanently,
    /// under a sentence promising it would change on its own. Everything else in
    /// this pane that can change is already re-asked; this was the one that was
    /// not, and it is the one the owner reads to decide whether their phone
    /// works.
    ///
    /// SwiftUI cancels the enclosing `.task` when the pane goes away, so this
    /// costs nothing when nobody is looking.
    func watchPhoneReachability() async {
        while !Task.isCancelled {
            let latest = phoneLink.status.answering(on: channels)
            if latest != phone { phone = latest }
            try? await Task.sleep(for: Self.phoneWatchInterval)
        }
    }

    func probeIfNeeded() async {
        guard probe == nil, !isProbing else { return }
        isProbing = true
        defer { isProbing = false }
        probe = await EnvironmentProbe().run()
    }

    // MARK: Calls

    /// Asks the speech bridge again every time the screen appears.
    ///
    /// Not cached like the environment probe: an owner told "the natural voice
    /// isn't installed" will go and start it, and the first thing they do next is
    /// come back here. The previous answer stays on screen while this runs, so
    /// re-asking never flickers the row back to "looking".
    func loadCallVoices() async {
        let found = await CallVoiceLibrary.load()
        callVoices = found
        guard case .installed(let names) = found, !names.contains(callVoice) else { return }
        // The stored voice is no longer served — a changed voice pack, or a
        // different bridge. Left alone it would leave the picker showing nothing
        // selected, which reports no preference at all. Falling back to the name
        // the daemon itself falls back to keeps the row and the call agreeing.
        setCallVoice(names.contains(SageVoiceCore.KokoroVoices.defaultVoiceName)
            ? SageVoiceCore.KokoroVoices.defaultVoiceName
            : names[0])
    }

    func setCallVoice(_ name: String) {
        callVoice = name
        calls.voice = name
        callVoiceProblem = nil
    }

    /// How fast it talks on a call.
    ///
    /// Clamped here as well as on read. A slider cannot produce a value outside
    /// its range today, but the preference is a file the owner can edit and the
    /// consequence of an absurd rate is a voice they cannot understand.
    func setCallSpeed(_ rate: Double) {
        let clamped = min(max(rate, CallPreferences.slowest), CallPreferences.fastest)
        callSpeed = clamped
        calls.speed = clamped
    }

    func refreshPersona() async {
        personaReady = await PersonaVoice.ready()
    }

    func setPersonaCalls(_ enabled: Bool) {
        calls.personaVoice = enabled
        personaCalls = calls.personaVoice
    }

    func setSendsCallTranscript(_ isOn: Bool) {
        sendsCallTranscript = isOn
        calls.sendsTranscript = isOn
    }

    func playCallVoice() async {
        guard !isPlayingCallVoice else { return }
        isPlayingCallVoice = true
        callVoiceProblem = nil
        defer { isPlayingCallVoice = false }
        do {
            try await callPreview.play(voice: callVoice, speed: callSpeed)
        } catch {
            log.error("voice preview failed: \(String(describing: error))")
            // The reason, when there is one worth acting on.
            //
            // This was always "Mynah couldn't play that voice just now" — a
            // sentence that names no cause and no next step, on a button that
            // was wired to a service no shipped build runs, so it was the only
            // thing anyone ever saw. `Unavailable` says the model is not
            // downloaded yet and what happens meanwhile, which is a fact the
            // owner can do something with.
            callVoiceProblem = (error as? CallVoicePreview.Unavailable)?.errorDescription
                ?? "Mynah couldn't play that voice just now."
        }
    }

    // MARK: A newer Mynah

    /// Asks GitHub whether a newer version has been released.
    ///
    /// Nothing on this screen waits for this. The row draws as "asking" and is
    /// replaced when an answer arrives, or is not. Whether today's request has
    /// already been made is `UpdateCheck`'s decision, not this screen's — the
    /// same limit has to hold however many places end up calling it.
    func checkForUpdate() async {
        await updates.check()
    }

    var isCheckingForUpdate: Bool { updates.isChecking }

    /// Asks GitHub now, whatever the daily limit and the switch say.
    ///
    /// `force: true` for the reason spelled out on `UpdateCheck.run` — the
    /// limit exists so the appliance does not pester GitHub *unprompted*, and
    /// somebody pressing a button is the opposite of unprompted. Without it the
    /// first press of the day answers and every press after it reports "hasn't
    /// managed to check yet", which reads as a broken control.
    func checkForUpdateNow() async {
        await updates.checkNow()
    }

    /// When GitHub was last asked, in words.
    ///
    /// On the switch's row rather than the answer's, and it is the only
    /// feedback a press of Check now produces when the answer does not change:
    /// "Up to date" that was already on screen looks identical to "Up to date"
    /// that has just been confirmed, and a button with no visible effect reads
    /// as a broken one.
    var lastCheckedDescription: String { updates.lastCheckedDescription }

    /// Turning the check off stops the requests, not merely the reporting.
    ///
    /// Turning it back on clears the day's timestamp on purpose: an owner who
    /// has just switched this on is asking to be told now, and being met with
    /// "hasn't managed to check yet" until tomorrow reads as a control that did
    /// nothing.
    func setChecksForUpdates(_ isOn: Bool) {
        checksForUpdates = isOn
        UpdatePreferences.amend(at: updatePreferences) { preferences in
            preferences.checksForUpdates = isOn
            if isOn { preferences.lastCheckedAt = nil }
        }
        updates.forgetAnswer()
        Task { await checkForUpdate() }
    }

    // MARK: Checking on things unasked

    private(set) var checksOnThings: Bool
    private(set) var mirrorsToCalendar: Bool = true
    private(set) var calendarRemoval: CalendarRemoval = .idle
    /// Which calendar the mirror writes into. See `CalendarTarget`.
    private(set) var calendarTarget: CalendarTarget = .own
    /// The owner's own calendars, once they have been asked for.
    ///
    /// Empty until `loadCalendarChoices()` runs, which is not on appearance —
    /// see that method for why a settings tab must not be able to raise a
    /// permission prompt on its own.
    private(set) var calendarChoices: [CalendarChoice] = []
    private(set) var isLoadingCalendarChoices = false
    /// Set when macOS refused, so the row can say so instead of showing an
    /// empty menu and letting the owner conclude they have no calendars.
    private(set) var calendarChoicesRefused: String?
    private(set) var checksEveryMinutes: Int

    /// The intervals offered. Not a free-text field: the useful range is narrow,
    /// and the two ends of it — a phone that buzzes all day, and a check so rare
    /// it might as well be off — are both worse than any option here.
    /// What the picker offers, and it has to agree with
    /// `ProactivePreferences.fastest` — a choice below the floor is silently
    /// clamped, so offering one would be a control that lies.
    ///
    /// **Five was added when the floor moved from fifteen.** Without this line
    /// that change is inert: the constant permits five and no surface offers
    /// it, which is the half-change this codebase keeps paying for. The owner
    /// asked for five after watching the appliance do it by accident for an
    /// evening — see `ProactivePreferences.fastest` for the measurement.
    static let checkIntervals = [5, 15, 30, 60, 120, 240]

    static func intervalName(_ minutes: Int) -> String {
        switch minutes {
        case ..<60: return "Every \(minutes) minutes"
        case 60: return "Every hour"
        default: return "Every \(minutes / 60) hours"
        }
    }

    func setChecksOnThings(_ isOn: Bool) {
        checksOnThings = isOn
        ProactivePreferences.amend(at: proactivePreferences) { $0.isOn = isOn }
        if isOn {
            // A fresh start each time it is switched on. The ledger remembers
            // what was already there so the first check after this is silent —
            // otherwise flicking the switch would dump every open task and a
            // fortnight of inbox into one message.
            try? ProactiveLedger().save(to: proactiveLedger)
        }
    }

    func setChecksEveryMinutes(_ minutes: Int) {
        checksEveryMinutes = minutes
        ProactivePreferences.amend(at: proactivePreferences) { $0.everyMinutes = minutes }
    }

    // MARK: The calendar

    /// **Off stops future writes and deliberately deletes nothing.**
    ///
    /// Conflating the two would be a switch that destroys data, and somebody
    /// flicking it to see what it does would lose their appointments. Taking
    /// them back is `removeMynahCalendar()`, which says so in those words and
    /// asks first.
    func setMirrorsToCalendar(_ isOn: Bool) {
        mirrorsToCalendar = isOn
        CalendarPreferences.amend(at: calendarPreferences) { $0.isOn = isOn }
    }

    /// Fills the picker, asking macOS for access if it has never been asked.
    ///
    /// **Called from the button, never from `onAppear`.** `EventKitCalendar`
    /// asks for calendar access at the first moment there is a dated task to
    /// write, deliberately and with a comment saying why: a prompt that arrives
    /// before the feature has done anything for the owner is one people decline
    /// for ever, and a refusal is remembered permanently. Listing the calendars
    /// needs the same access, so opening this tab must not be able to trigger
    /// it — pressing a button that says "Choose a calendar" is the owner asking,
    /// which is the only honest time.
    func loadCalendarChoices() async {
        isLoadingCalendarChoices = true
        defer { isLoadingCalendarChoices = false }
        let calendar = EventKitCalendar()
        guard await calendar.prepare() else {
            calendarChoicesRefused = EventKitCalendar.wasRefused
                ? "macOS has not given Mynah access to your calendar. System Settings → Privacy "
                    + "& Security → Calendars → turn on Mynah, then try again."
                : "Mynah could not reach your calendars. System Settings → Privacy & Security → "
                    + "Calendars."
            return
        }
        calendarChoicesRefused = nil
        calendarChoices = calendar.choices()
    }

    /// Moves the mirror to another calendar, taking what it already wrote with it.
    ///
    /// **The events move rather than being abandoned.** Leaving them behind
    /// would orphan them in a calendar Mynah has stopped tracking, with nothing
    /// able to take them back — the exact failure `CalendarPreferences` was
    /// written to avoid, one field along. They are removed from the old calendar
    /// here and the ledger is emptied, so the next tick re-adds every dated task
    /// to the new one through `CalendarMirror.plan`. One tick of latency buys a
    /// move that reuses the machinery already under test rather than a bespoke
    /// one that is not.
    ///
    /// The preference is written **last and unconditionally**. A failure to
    /// clear the old calendar must not strand the owner on a choice they have
    /// already made — they would press it again and it would fail the same way
    /// for ever.
    func setCalendarTarget(_ target: CalendarTarget) async {
        guard target != calendarTarget else { return }
        calendarTarget = target

        let held = CalendarLedger.load(from: calendarLedger)
        if !held.events.isEmpty {
            // **No target passed, and the old one is not needed either.**
            // `takeBack` finds events by the identifiers the ledger holds, so it
            // reaches into whichever calendar they are actually in — which is by
            // definition the one being left behind. Handing it the outgoing
            // target would imply the target steers it, and the next reader would
            // reasonably conclude that a wrong target could take back the wrong
            // events.
            let calendar = EventKitCalendar()
            if await calendar.prepare() {
                // Whole-calendar deletion is never right here: `own` is being
                // left behind, not uninstalled, and the owner may put the mirror
                // back on it tomorrow. Take out exactly what was written.
                //
                // The count is dropped rather than reported: this is a move, and
                // the owner asked to change calendars, not to hear how many
                // events were in the old one. `_ =` rather than a bare `try?`
                // because `@discardableResult` does not survive being wrapped in
                // an optional, so the bare form warns.
                _ = try? await calendar.takeBack(eventIDs: Array(held.events.values))
            }
            try? FileManager.default.removeItem(at: calendarLedger)
        }

        CalendarPreferences.amend(at: calendarPreferences) { $0.target = target }
    }

    /// What the undo button is doing, and what it did.
    enum CalendarRemoval: Equatable {
        case idle
        case removing
        case removed(String)
        case refused(String)
    }

    /// Removes Mynah's calendar and everything in it.
    ///
    /// The whole undo, and the same thing dragging the calendar to the bin in
    /// Calendar.app does — deliberately, so the button is not a second mechanism
    /// the owner has to trust. Removing events one at a time would leave an
    /// empty calendar behind and call that finished.
    ///
    /// **The ledger goes too.** It maps task ids to event ids, so keeping it
    /// after the events are gone would leave the next tick believing it had
    /// already mirrored everything, and nothing would ever be written again.
    ///
    /// **Since the owner can choose a calendar, this button has two jobs and
    /// must never do the wrong one.** Deleting a whole calendar is the right
    /// uninstall for the one Mynah made and would destroy the owner's own
    /// appointments if aimed at theirs. So it dispatches on the target: `own`
    /// deletes the calendar, `existing` takes back exactly the events named in
    /// the ledger and leaves everything else in that calendar untouched.
    func removeMynahCalendar() async {
        calendarRemoval = .removing
        // The dispatch is the `switch` below, not this object. Neither branch
        // reads a target: `forget` finds Mynah's calendar by title and
        // `takeBack` finds events by identifier.
        let target = calendarTarget
        let calendar = EventKitCalendar()
        // Asked rather than assumed. Without access `forget()` finds no calendar
        // and returns quietly, which would report success for having done
        // nothing — the dead end that lies, and this screen's whole job is to
        // not be that.
        guard await calendar.prepare() else {
            calendarRemoval = .refused(
                "macOS has not given Mynah access to your calendar, so there is nothing it can "
                    + "remove. System Settings → Privacy & Security → Calendars."
            )
            return
        }
        let ledger = CalendarLedger.load(from: calendarLedger)
        let held = ledger.events.count
        do {
            switch target {
            case .own:
                try calendar.forget()
            case .existing:
                try await calendar.takeBack(eventIDs: Array(ledger.events.values))
            }
        } catch {
            calendarRemoval = .refused("The calendar could not be removed: \(error)")
            return
        }
        try? FileManager.default.removeItem(at: calendarLedger)
        calendarRemoval = .removed(target.removalSentence(held: held))
    }

    // MARK: Fetching a newer Mynah
    //
    // All four moved to `UpdateWatch`, which owns the install task. The bodies
    // did not change — in particular `restartIntoNewVersion` kept every comment
    // it had earned, because each one records a way that button has already
    // failed in the owner's hands.

    func installUpdate() async { await updates.install() }
    func stopInstalling() { updates.stopInstalling() }
    func dismissInstall() { updates.dismissInstall() }
    func restartIntoNewVersion(bundleURL: URL = Bundle.main.bundleURL) {
        updates.restartIntoNewVersion(bundleURL: bundleURL)
    }

    // MARK: Re-checking the key

    /// Does what a real turn does, rather than asking the provider whether the
    /// key exists. `BrainKeyValidator` was written because the cheap check
    /// passed on a key every actual turn then failed with.
    func recheckKey() async {
        guard let brain else { return }
        checkState = .checking

        let result = await EnvironmentProbe().run()
        probe = result

        guard let optionID = BrainSetupOptionID(rawValue: brain.optionID),
              let option = BrainSetupPlanner().plan(for: result).option(withID: optionID) else {
            checkState = .bad("Mynah can't find that brain on this Mac any more. Set it up again.")
            return
        }
        guard option.isAvailable else {
            checkState = .bad(option.availability.reason
                ?? "Mynah can't use that brain on this Mac right now. Set it up again.")
            return
        }

        do {
            let backend = try BrainFactory.makeBackend(
                for: option,
                apiKey: option.keyProviderIdentifier.flatMap(KeyStorage.key(forProvider:))
            )
            let verdict = await BrainKeyValidator().validate(backend)
            checkState = verdict.isUsable
                ? .good(verdict.spokenDescription)
                : .bad(verdict.spokenDescription)
        } catch {
            log.error("re-check failed: \(String(describing: error))")
            checkState = .bad("Mynah couldn't set that brain up. Set it up again.")
        }
    }

    /// Takes this Mac off the owner's Signal account.
    ///
    /// The outcome reaches the screen either way. A failure logged and swallowed
    /// left the owner pressing a button that appeared to do nothing, and a
    /// *partial* success — unlinked here, still listed on their phone — has an
    /// action attached to it that only they can take.
    func unlinkPhone() async {
        unlinkNote = nil
        do {
            unlinkNote = try await phoneLink.unlink()
            phone = phoneLink.status
        } catch {
            log.error("unlink failed: \(String(describing: error))")
            unlinkNote = error.localizedDescription
            phone = phoneLink.status
        }
    }

    // MARK: Diagnostics

    /// Everything a person helping the owner would ask for, in one paste.
    ///
    /// This is the one place in the app where paths and version strings are
    /// allowed, and it only ever reaches the pasteboard on an explicit press.
    func diagnostics() -> String {
        var lines: [String] = ["Mynah diagnostics", "Written \(Date().formatted(date: .abbreviated, time: .standard))", ""]

        lines.append("App \(Self.appVersion)")
        lines.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // "It never tells me about updates" is a report somebody will make, and
        // it has two completely different answers: the owner turned it off, or
        // GitHub is not answering.
        lines.append("Update check \(checksForUpdates ? "on" : "off"), \(updateSummary)")

        if let brain {
            lines.append("Brain \(brain.label) [\(brain.backendIdentifier)\(brain.modelName.map { " / \($0)" } ?? "")]")
            lines.append("Words go to \(brain.destination)")
        } else {
            lines.append("Brain not recorded")
        }
        // **Every stored key, not the brain-filtered list.**
        //
        // `providersWithKeys` is filtered because the Brain heading above it
        // would otherwise call a search key a brain. A diagnostics paste has the
        // opposite job: it is what somebody reads when search is not working,
        // and the first question is whether a key is stored at all. Reusing the
        // filtered property here hid `brave-search` from the one place it most
        // needed to appear — one property, two headings, opposite requirements.
        let allStoredKeys = KeyStorage.load().keys.sorted()
        lines.append("Stored keys \(allStoredKeys.isEmpty ? "none" : allStoredKeys.joined(separator: ", "))")

        lines.append("Transcriber \(speech.transcriberPath ?? "not found")")
        lines.append("Speech model \(speech.modelPath ?? "not found")")
        lines.append("Channels \(channels.summary)")
        lines.append("Signal socket \(phone.socketPath) \(phone.isReachable ? "(present)" : "(absent)")")
        // Both, because "WhatsApp isn't answering" is now a report somebody can
        // send, and a diagnostics file that only names Signal's socket answers
        // the other half of the appliance with silence.
        lines.append(
            "WhatsApp socket \(WhatsAppClient.defaultSocketPath()) "
                + "\(phone.whatsAppIsReachable ? "(present)" : "(absent)"), "
                + "session \(phone.whatsAppIsLinked ? "linked" : "not linked")"
        )

        // "It used the wrong voice" and "no transcript arrived" are both things
        // the owner will report, and both are answered by these two lines.
        let natural: String
        switch callVoices {
        case .checking: natural = "not checked"
        case .installed(let names): natural = "\(names.count) available"
        case .missing: natural = "not reachable"
        }
        lines.append("Call voice \(callVoice) (natural voice \(natural))")
        lines.append("Call transcripts \(sendsCallTranscript ? "sent to chat" : "not sent")")

        if let probe {
            lines.append("Memory node \(probe.sage.executablePath ?? "not found")")
            lines.append("Memory folder \(probe.sage.stateDirectory ?? "not found")")
            lines.append("Local runtime \(probe.localRuntime.runtimeExecutablePath ?? "not installed") "
                + "at \(probe.localRuntime.baseURL) "
                + "\(probe.localRuntime.isDaemonReachable ? "(running)" : "(not running)")")
            lines.append("Local models \(probe.localRuntime.installedModels.sorted().joined(separator: ", "))")
            lines.append("Hardware \(probe.hardware.cpuBrand ?? "unknown"), "
                + "\(probe.hardware.physicalCoreCount) cores, "
                + "\(MynahCopy.downloadSize(Int64(probe.hardware.physicalMemoryBytes))) memory")
        } else {
            lines.append("Environment not probed")
        }
        lines.append("Key folder \(KeyStorage.url().deletingLastPathComponent().path)")
        return lines.joined(separator: "\n")
    }

    /// The last answer, in the shape whoever is helping would need it: which of
    /// the three states it is in, and — when it could not check — which way it
    /// failed.
    private var updateSummary: String {
        switch update {
        case .none: return "not asked yet"
        case .upToDate?: return "up to date"
        case .newer(let version, _)?: return "\(version) available"
        case .cannotTell(let problem)?: return "could not check (\(problem))"
        }
    }

    /// Through the shared accessor, so About and the sidebar cannot disagree
    /// about which build is running — which is the one thing a version string
    /// exists to settle.
    static var appVersion: String { MynahReleaseVersion.currentBuildLabel() }

    /// The version of the SAGE this Mac is actually running.
    ///
    /// **It reported the wrong one.** This resolved through
    /// `probe?.sage.executablePath`, and the probe is vendored-first — its job
    /// is finding *a* runnable node on a bare machine. So on a Mac with SAGE
    /// installed, About named the version of the copy inside this app, which is
    /// not the copy operating the owner's memories. `SageNodeChoice` exists
    /// precisely because an installed node wins and is never managed, and this
    /// is now the third place that had to learn it — after the memories screen
    /// and the task board.
    ///
    /// The two versions happen to match today, which is exactly why nobody saw
    /// it and exactly why it is worth fixing before they diverge. Same shape as
    /// the pause file, the ghost identity and the plist-versus-launchctl
    /// question: reporting what we shipped rather than what is running.
    var nodeVersion: String? {
        let executable = SageNodeChoice
            .resolve(vendored: SageNodeLocator.vendoredExecutableURL())?.executable
            ?? probe?.sage.executablePath.map(URL.init(fileURLWithPath:))
        guard let executable,
              let bundle = SageNodeLocator.appBundle(containing: executable) else { return nil }
        return SageNodeLocator.bundleVersion(at: bundle)
    }
}

// MARK: - What the screen is made of

/// Every group heading on the settings screen, named once.
///
/// Literals in two places is how a tab quietly stops carrying a group: the
/// switch that renders the pane and the list that says which tab owns what would
/// each look right on their own. `SettingsTabsTests` asserts that every name
/// below is claimed by exactly one tab, which only means anything because both
/// sides read these constants rather than typing the words again.
enum SettingsGroupTitle {
    static let unfinished = "Unfinished"
    static let brain = "Where your words go"
    static let voice = "Voice"
    static let calls = "Calls"
    static let phone = "Your phone"
    static let privacy = "What leaves this Mac"
    static let answering = "Answering"
    static let appearance = "Appearance"
    static let advanced = "Advanced"
    static let about = "About"

    /// Everything a tab has to account for. `unfinished` is not here: it is a
    /// call to action rather than a category, so it sits above the tabs and is
    /// visible whichever one is open.
    static let tabbed = [
        brain, voice, calls, phone, privacy, answering, appearance, advanced, about
    ]
}

/// The tabs, in the order they appear.
///
/// Four. It was five, and the fifth was the tell: "Where your words go" sat
/// under General and "What leaves this Mac" sat under a Privacy tab of its own,
/// which is one idea — the only idea this product is really about — split across
/// two screens so that neither said the whole thing. Merging them into **Your
/// words** left Phone alone on a tab holding three rows, and Phone belongs with
/// the other facts about how this Mac behaves.
///
/// `Your words` is first because it is what the owner came to check.
enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case words
    case voice
    case general
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .words: return "Your words"
        case .voice: return "Voice"
        case .general: return "General"
        case .about: return "About"
        }
    }

    /// The groups this tab shows, in the order it shows them.
    var groups: [String] {
        switch self {
        case .words:
            // Where they go, then what leaves. The second is the audit of the
            // first, and reading them together is the point.
            return [SettingsGroupTitle.brain, SettingsGroupTitle.privacy]
        case .voice:
            return [SettingsGroupTitle.voice, SettingsGroupTitle.calls]
        case .general:
            return [
                SettingsGroupTitle.phone,
                SettingsGroupTitle.answering,
                SettingsGroupTitle.appearance
            ]
        case .about:
            // About before Advanced: a tab named About that opens on a folded
            // "Advanced" row is a tab that answers a question nobody asked. The
            // Support row's copy names where the diagnostics are, so the order
            // costs the owner nothing.
            return [SettingsGroupTitle.about, SettingsGroupTitle.advanced]
        }
    }
}

// MARK: - Screen

/// Settings as a sidebar destination, not a `Settings` scene.
///
/// A preferences window is a second window: it can end up behind the main one,
/// on a different Space, or invisible to a screen-share — and the owner of this
/// appliance is exactly the person who will be on a call with someone helping
/// them when they need it.
struct SettingsView: View {
    var onOpenSection: (MainSection) -> Void

    @Environment(AppModel.self) private var app
    @State private var model: SettingsModel
    /// Which tab is open. Not persisted: the owner arrives here to do one thing,
    /// and a screen that reopens on wherever they last were is a screen that
    /// hides the thing they came back for.
    @State private var tab: SettingsTab = .words
    @State private var isAdvancedOpen = false
    @State private var didCopyDiagnostics = false
    @State private var isBuiltOnOpen = false
    @State private var didCopyEmail = false
    /// Which deferred step is being finished right now, if any. The sheets are
    /// the whole point of the "Unfinished" list: a row that names a task and
    /// then restarts the wizard is a five-screen detour to reach the one screen
    /// the owner asked for.
    @State private var isLinkingPhone = false
    @State private var isLinkingWhatsApp = false
    @State private var isConfirmingUnlink = false
    @State private var isPastingKey = false
    @State private var isChangingModel = false
    @State private var isChangingProvider = false

    /// Seeded from disk rather than defaulted, so the switch shows what the
    /// daemon will actually do rather than what this app assumes.
    @State private var voiceNotes = ReplyPreferences().style().usesVoiceNotes

    private static let log = MynahLog(category: "settings")

    /// The conversation's own view of whether Mynah can think.
    ///
    /// Settings used to report the *stored* choice and nothing else, so it could
    /// say "Mynah thinks with: Claude Code" on the same session where Home said
    /// "Mynah can't use that brain any more". On a screen whose whole job is
    /// answering "where do my words go?", naming a destination that receives
    /// nothing is the one thing it must not do.
    private var conversation: ConversationModel { .shared }

    /// `@MainActor` because `SettingsModel` is, and a `View`'s initialiser is
    /// not isolated by default even though SwiftUI only ever calls it here.
    ///
    /// `openOn` exists for the previews and nothing else. A tab that cannot be
    /// opened without clicking is a tab whose layout nobody looks at until an
    /// owner finds it broken, and this screen has five of them.
    @MainActor
    init(
        onOpenSection: @escaping (MainSection) -> Void = { _ in },
        model: SettingsModel? = nil,
        openOn tab: SettingsTab = .words
    ) {
        self.onOpenSection = onOpenSection
        _model = State(initialValue: model ?? SettingsModel())
        _tab = State(initialValue: tab)
    }

    var body: some View {
        @Bindable var app = app
        return VStack(alignment: .leading, spacing: 0) {
            head(app: app)
            // A hairline under the band, running the full width of the pane
            // rather than the width of the column. It is what turns the title
            // and the tabs into chrome that stays put and the rest into content
            // that scrolls under it — the same read as a Mac settings window.
            MynahDivider()
            pane(app: app)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Palette.surface.canvas)
        .onAppear { model.refresh() }
        .task { await model.watchPhoneReachability() }
        .task { await model.probeIfNeeded() }
        .task { await model.loadCallVoices() }
        .task { await model.refreshPersona() }
        // Beside the screen, never in front of it. The row below carries its own
        // "asking" state, and no part of this page is waiting on GitHub.
        .task { await model.checkForUpdate() }
        // Asked every time the screen appears, not cached: the owner may have
        // just come back from switching Mynah off in Login Items, and that is
        // the trip this row exists to report on.
        //
        // The answer is also what retracts a stale "macOS could not start
        // local.sage.voicebridge" above it — see `AppModel.noteHelperObserved`.
        // Without this the toggle claimed the bridge was broken while the row
        // directly beneath it said Running, and only one of them had asked.
        .task {
            await model.refreshHelperState()
            if let state = model.helperState { app.noteHelperObserved(state) }
        }
        // Asked before doing it, because it cannot be undone from this screen:
        // relinking means getting the phone out and scanning a new code. The
        // destructive verb is on the button rather than on "OK", so the choice
        // is readable without reading the sentence above it.
        .confirmationDialog(
            "Unlink this Mac from Signal?",
            isPresented: $isConfirmingUnlink,
            titleVisibility: .visible
        ) {
            Button("Unlink", role: .destructive) {
                Task {
                    await model.unlinkPhone()
                    await app.reconcileAnsweringService(becauseTheOwnerAsked: true)
                    model.refresh()
                }
            }
            Button("Keep it linked", role: .cancel) { isConfirmingUnlink = false }
        } message: {
            Text("Mynah will stop answering this number and forget it. To use it again — or a "
                 + "different phone — you'll scan a new code from Signal. Nothing on your phone "
                 + "is deleted.")
        }
        .sheet(isPresented: $isLinkingPhone) {
            PhoneLinkSheet {
                app.resolveDeferredStep(id: AppModel.DeferredStep.phoneLinkID)
                isLinkingPhone = false
                Task {
                    await app.reconcileAnsweringService(becauseTheOwnerAsked: true)
                    model.refresh()
                }
            } onClose: {
                model.refresh()
                isLinkingPhone = false
            }
        }
        .sheet(isPresented: $isLinkingWhatsApp) {
            if let executables = model.whatsAppExecutables {
                WhatsAppLinkSheet(
                    node: executables.node,
                    bridge: executables.bridge,
                    // **Stopped before pairing, and started again after.** Two
                    // Baileys processes on one auth state invalidate each
                    // other's keys and both ends stop decrypting silently — see
                    // `WhatsAppPairingSession`. `disable` takes every managed
                    // job, which is more than this needs; `reconcileAnsweringService`
                    // below puts them all back, and the alternative is a second
                    // way to stop one job that can disagree with the first.
                    stopBackgroundBridge: { await SignalBackgroundServiceManager.shared.disable(
                        because: "pairing WhatsApp, which cannot share the session with the running bridge"
                    ) },
                    // **Deliberately does not reconcile.** `Done` calls this
                    // and then `onClose`, and both used to spawn their own
                    // `Task { await app.reconcileAnsweringService() }` — two
                    // `enable(_:)` runs interleaving inside a reentrant actor,
                    // over the same plists and the same launchctl. One can
                    // observe the other's half-finished world, conclude the
                    // build will not start, and put it in `failedToApply`.
                    //
                    // That latch no longer strands the owner for the life of the
                    // app — an explicit request clears it and tries once more —
                    // but the race is still worth not running: two reconciles
                    // over one launchctl is how the appliance ends up in a state
                    // neither of them intended, and being recoverable is not a
                    // reason to enter it.
                    //
                    // `onClose` runs on every exit from this sheet, successful
                    // or not, so one reconcile there covers both.
                    onLinked: {},
                    onClose: {
                        // Reconciled on close as well as on success. A pairing
                        // the owner abandoned still left the bridge booted out,
                        // and a cancelled sheet must not be how WhatsApp stops
                        // working until the next launch.
                        Task {
                            await app.reconcileAnsweringService(becauseTheOwnerAsked: true)
                            model.refresh()
                        }
                        isLinkingWhatsApp = false
                    }
                )
            }
        }
        .sheet(isPresented: $isChangingProvider) {
            if let probe = model.probe {
                BrainProviderSheet(
                    choices: BrainSetupPlanner().plan(for: probe),
                    current: model.brainOption,
                    // What Ollama has actually pulled, whatever the brain is
                    // now — this is the sheet somebody uses to *become* local.
                    // The sheet lists these and offers no way to type a name: a
                    // model named by hand is a typo that becomes a failure two
                    // screens later, and the machine already knows the answer.
                    installedLocalModels: installedLocalModels
                ) { outcome in
                    isChangingProvider = false
                    switch outcome {
                    case .cancelled:
                        break
                    case .chose(let option):
                        // **No `needsAKeyFirst` any more.** That case closed this
                        // sheet, saved a brain that could not answer, and opened a
                        // second sheet to collect the key — which is why the owner
                        // reported there was nowhere to set one. The field is on
                        // the sheet now, and nothing arrives here unverified.
                        BrainSelectionStore.save(option)
                        model.refresh()
                        // Both consumers, same as the model picker. The window
                        // builds its own engine and the appliance reads the
                        // choice at launch, so changing one and not the other
                        // is how the phone and the window end up on different
                        // brains.
                        Task {
                            await conversation.reconnect()
                            await app.reconcileAnsweringService(becauseTheOwnerAsked: true)
                            // The call voice is not fetched on an on-device
                            // brain, so moving to a cloud one has to ask for it
                            // here. Without this the owner switches, calls, and
                            // hears the macOS robot until the next launch —
                            // which is the complaint that made this download
                            // every-launch in the first place.
                            await app.installCallVoiceIfNeeded()
                        }
                    }
                }
            } else {
                // The probe is what lists the options. Without it there is
                // nothing to choose between, and a sheet of nothing is worse
                // than the button having done nothing.
                ProbeUnavailableSheet { isChangingProvider = false }
            }
        }
        .sheet(isPresented: $isChangingModel) {
            if let option = model.brainOption {
                BrainModelSheet(
                    option: option,
                    // The same list the row decided to show a button for. Two
                    // catalogue picks for a cloud provider, or what Ollama has
                    // pulled for a local one — never the local list handed to a
                    // cloud brain, which is what put qwen and gemma in front of
                    // an owner on DeepSeek.
                    choices: offeredModels,
                    provider: cloudProvider
                ) { chosen in
                    isChangingModel = false
                    guard let chosen else { return }
                    BrainSelectionStore.save(chosen)
                    model.refresh()
                    // Both halves, because the model is two things: the window
                    // builds its own engine, and the appliance answering the
                    // phone is a separate process that reads the choice at
                    // launch. Changing one and not the other is how the window
                    // and the phone end up on different models.
                    Task {
                        await conversation.reconnect()
                        await app.reconcileAnsweringService(becauseTheOwnerAsked: true)
                        // See the brain picker above: a cloud brain needs the
                        // voice that an on-device one deliberately never fetched.
                        await app.installCallVoiceIfNeeded()
                    }
                }
            }
        }
        // Bound to the state rather than a flag of its own, so there is one
        // answer to "is an update happening" and the card cannot be open over a
        // run that has finished.
        .sheet(isPresented: Binding(
            get: { model.installState != nil },
            set: { isOpen in if !isOpen { model.dismissInstall() } }
        )) {
            if let state = model.installState {
                UpdateInstallSheet(
                    version: offeredVersion,
                    state: state,
                    onStop: { model.stopInstalling() },
                    onClose: { model.dismissInstall() },
                    onRestart: { model.restartIntoNewVersion() },
                    onOpenReleases: { open(releasesPage) }
                )
            }
        }
        .sheet(isPresented: $isPastingKey) {
            if let option = model.brainOption,
               let provider = option.keyProviderIdentifier,
               let instructions = APIKeyOnboarding.instructions(forProvider: provider) {
                BrainKeySheet(option: option, provider: provider, instructions: instructions) { accepted in
                    if accepted {
                        app.resolveDeferredStep(id: AppModel.DeferredStep.brainKeyID)
                        // A replacement key for the same brain leaves the stored
                        // choice untouched, so `connect()` would keep the engine
                        // that is failing on the old key.
                        Task { await conversation.reconnect() }
                    }
                    isPastingKey = false
                }
            }
        }
    }

    // MARK: The band, and what scrolls under it

    /// Title, anything unfinished, and the tabs.
    ///
    /// The title is here because the window has none — `RootView` clears it so
    /// the sidebar can carry the app's identity alone — and because the memories
    /// pane names itself the same way. Without it the tab strip floats at the
    /// top of an empty canvas with nothing holding it down.
    private func head(app: AppModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings")
                .mynahFont(.title1)
                .foregroundStyle(Palette.ink.primary)
                .accessibilityAddTraits(.isHeader)

            // Above the tabs, not inside one. A step the owner deferred is the
            // reason they are on this screen at all, and burying it behind a tab
            // is the "Later that leads nowhere" this list exists to prevent.
            unfinished(app: app)

            MynahTabBar(tabs: SettingsTab.allCases, selection: $tab) { $0.title }
                .padding(.top, s6)
                .accessibilityLabel("Settings sections")
        }
        .frame(maxWidth: MynahWidth.settings, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, s8)
        .padding(.top, s7)
        .padding(.bottom, s6)
    }

    private func pane(app: AppModel) -> some View {
        ScrollView {
            groups(app: app)
                .frame(maxWidth: MynahWidth.settings, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, s8)
                .padding(.bottom, s9)
                // A tab is a change of subject, not a change of place, so the
                // groups fade rather than slide. A slide here would read as
                // navigation and invite the owner to look for a way back.
                .id(tab)
                .transition(.opacity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .mynahAnimation(Motion.fade, value: tab)
    }

    /// `spacing: 0` on purpose: `SectionHeader` already carries the air above a
    /// group, and adding a second gap put half a line of empty canvas between
    /// every heading and the group it belongs to.
    @ViewBuilder
    private func groups(app: AppModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            switch tab {
            case .words:
                brainSection
                privacySection
            case .voice:
                voiceSection
                callSection
            case .general:
                phoneSection(app: app)
                answeringSection(app: app)
                appearanceSection(app: app)
            case .about:
                aboutSection
                advancedSection
                colophon
            }
        }
    }

    /// Who made this, at the foot of the pane.
    ///
    /// It was a row inside the About card, which put a name and a copyright
    /// year in the same treatment as a version number and an update switch —
    /// things you read once beside things you act on. At the foot it is what a
    /// Mac app's colophon is: quiet, last, and unmistakably not a control.
    private var colophon: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(MynahAbout.author)
                .mynahFont(.label)
                .foregroundStyle(Palette.ink.secondary)
            Text(MynahAbout.copyright)
                .mynahFont(.label)
                .foregroundStyle(Palette.ink.tertiary)
        }
        .padding(.top, s7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: Unfinished

    /// Every row here goes to the screen it names.
    ///
    /// `restartSetup()` was the destination for all of them, which meant an owner
    /// who skipped linking their phone was put back through the welcome screen
    /// and made to re-pick where their words go. `SignalLinkView` was explicitly
    /// factored out of its stage "so Settings can present the same thing in a
    /// sheet" and nothing did.
    @ViewBuilder
    private func unfinished(app: AppModel) -> some View {
        if !app.deferredSetupSteps.isEmpty {
            SettingsGroup(SettingsGroupTitle.unfinished) {
                ForEach(Array(app.deferredSetupSteps.enumerated()), id: \.element.id) { index, step in
                    // Between rows, never after the last one — a trailing
                    // divider inside a card draws a line under nothing.
                    if index > 0 { MynahDivider() }
                    SettingsRow(step.title, detail: step.detail) {
                        MynahButton("Set this up", kind: .secondary) { open(step, app: app) }
                    }
                }
            }
        }
    }

    private func open(_ step: AppModel.DeferredStep, app: AppModel) {
        switch step.id {
        case AppModel.DeferredStep.phoneLinkID:
            isLinkingPhone = true
        case AppModel.DeferredStep.brainKeyID where model.brain?.needsAKey == true:
            isPastingKey = true
        default:
            // No sheet knows how to finish this one, so the full run is the
            // honest answer rather than a button that opens nothing.
            app.restartSetup()
        }
    }

    /// Times only — the date is noise for something that restarts most days.
    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter
    }()

    // MARK: Brain

    /// The trouble banner sits above the card rather than inside it.
    ///
    /// It is an alert about the whole group, not a row in it, and a bordered
    /// note nested inside a bordered card is two boxes saying one thing.
    @ViewBuilder
    private var brainSection: some View {
        if let trouble = conversation.trouble, model.brain != nil {
            // One source of truth for "can Mynah think right now": the same
            // authored sentence Home is showing, on the screen the owner came to
            // in order to fix it.
            InlineBanner(
                tone: trouble.isSevere ? .critical : .info,
                headline: trouble.headline,
                explanation: trouble.explanation
            )
            .padding(.top, s6)
        }
        if model.brain == nil {
            InlineBanner(
                headline: "Mynah hasn't recorded where your words go.",
                explanation: "Set it up again and it will remember your answer this time.",
                actionTitle: "Set Mynah up again",
                action: { app.restartSetup() }
            )
            .padding(.top, s6)
        }
        brainGroup
    }

    /// No card at all when there is nothing true to put in one.
    ///
    /// With no recorded brain and no stored key, the banner above already says
    /// everything there is to say, and an empty bordered box under a heading
    /// reads as a group that failed to load.
    @ViewBuilder
    private var brainGroup: some View {
        if model.brain != nil {
            SettingsGroup(SettingsGroupTitle.brain) { recordedBrainRows }
        } else if !model.providersWithKeys.isEmpty {
            SettingsGroup(SettingsGroupTitle.brain) {
                // Real, persisted fact, shown when the brain choice itself was
                // never recorded, so the screen still has something true to say.
                SettingsRow(
                    "Keys saved on this Mac",
                    detail: model.providersWithKeys
                        .map { MynahCopy.company(forBackend: $0) ?? $0 }
                        .joined(separator: ", ")
                ) {
                    EmptyView()
                }
            }
        }
    }

    @ViewBuilder
    private var recordedBrainRows: some View {
        if let brain = model.brain {
            // Scoped to the window, because that is all this record covers.
            // `BrainSelectionStore` is what the owner picked in the app and
            // nothing outside MynahMac reads it — the appliance builds its own
            // backend from its launch flags. Reporting it as "Mynah" made the
            // one question this product exists to answer wrong.
            SettingsRow("When you ask from this window", detail: brain.label) {
                StatusPill(destinationTitle(brain), tone: destinationTone(brain))
            }
            MynahDivider()
            applianceRow
            MynahDivider()
            // **A sheet, not the whole of setup**, on the owner's report:
            // *"changing the model shouldn't redo the whole setup."*
            //
            // This called `restartSetup()`, which drops `hasCompletedSetup` and
            // sends a Mac that was configured hours ago back to Welcome. Worse
            // than the annoyance: `hasCompletedSetup == false` is a `stop`
            // intent, so entering that flow **removed both LaunchAgents** and
            // his phone stopped being answered until he finished or backed out.
            // Opening it out of curiosity cost him the appliance.
            //
            // Same shape as the Calls row that used to send him to onboarding
            // to change a model — a small reversible change routed through the
            // largest irreversible flow in the product.
            SettingsRow(
                "Change where your words go",
                detail: "Pick somewhere else for Mynah to think. It is asked a real question "
                    + "before the change is kept, and what Mynah already remembers stays "
                    + "where it is."
            ) {
                MynahButton("Change", kind: .secondary) { isChangingProvider = true }
            }
            MynahDivider()
            modelRow
            if brain.needsAKey {
                MynahDivider()
                SettingsRow(
                    "The key Mynah uses",
                    detail: "Paste a new one whenever the old one stops working. "
                        + "It stays on this Mac and is never shown again."
                ) {
                    MynahButton("Paste a key", kind: .secondary) { isPastingKey = true }
                }
                MynahDivider()
                recheckRow
            }
        }
    }

    // **"Why Claude Code and Codex aren't options" is gone**, on the owner's
    // instruction: *"remove claude and codex if we can't use it bro - wtf is the
    // point of this section and message?!"*
    //
    // He is right, and the reasoning that put it here was about the wrong
    // problem. It began as two greyed cards in the brain picker, which read as
    // "not detected" for software he was visibly running. Moving the sentence to
    // Settings fixed the misreading and kept the mistake underneath it: a
    // settings screen is for things you can change, and this was several
    // paragraphs about two things that will never appear, shown only to the
    // people most likely to be annoyed by them. The honest fix for an
    // explanation nobody asked for is to stop explaining, not to relocate it.

    /// The appliance's own report, or an honest absence.
    @ViewBuilder
    private var applianceRow: some View {
        if let appliance = model.appliance {
            SettingsRow(
                "When you ask from your phone",
                detail: "\(appliance.model), as of \(Self.time.string(from: appliance.startedAt))."
                    + (appliance.keepsWordsOnDevice
                       ? " Nothing you say leaves this Mac."
                       : " What you say goes to \(appliance.destination).")
            ) {
                StatusPill(
                    appliance.destination,
                    // This used to say "neutral, not caution", on the grounds
                    // that the name is more specific than a colour which also
                    // meant paused. The colour no longer means paused — it
                    // means one thing — so the objection is spent, and the
                    // company's name and the colour now say the same thing
                    // twice rather than one of them saying four.
                    tone: appliance.keepsWordsOnDevice ? .good : .caution
                )
            }
        } else {
            // Not the same sentence as any provider name: nobody has answered a
            // phone on this Mac yet.
            SettingsRow(
                "When you ask from your phone",
                detail: "Mynah hasn't answered your phone on this Mac yet, so there is "
                    + "nothing to report."
            ) {
                StatusPill("Not yet", tone: .neutral)
            }
        }
    }

    /// The stored destination, unless the conversation says nothing is getting
    /// through — in which case the pill says so rather than naming a company
    /// that is receiving nothing.
    private func destinationTitle(_ brain: BrainChoice) -> String {
        conversation.trouble == nil ? brain.destination : "Not answering"
    }

    /// Green only when it is genuinely private, amber when it is not.
    ///
    /// *"if user is using api key, these model thing should be in yellow /
    /// orange - green only when its fully private; makes sense i think"*. It
    /// does: green has only ever meant "stays on this Mac", so leaving the
    /// other half grey made the absence of green the only signal — and an
    /// absence is not something anybody notices. See `Palette.state.caution`
    /// for why this one amber is allowed where the old four-job one was not.
    ///
    /// Still neutral while the engine is in trouble: that is a different fact,
    /// and letting it borrow this colour is exactly how the old amber came to
    /// mean nothing.
    private func destinationTone(_ brain: BrainChoice) -> MynahTone {
        guard conversation.trouble == nil else { return .neutral }
        return brain.keepsWordsOnDevice ? .good : .caution
    }

    /// Changing which model does the thinking.
    ///
    /// **There was no way to do this at all.** The key could be replaced and
    /// re-checked, but the model could only be changed by re-running the whole
    /// of setup through "Change where your words go" — and the Calls row
    /// actively sends the owner there: *"Change where your words go to one of
    /// the API models and calling works."* So the app named the fix and then
    /// made him reinstall to apply it. Changing model is an ordinary thing an
    /// owner does; it is not a reinstallation.
    ///
    /// It sits beside the key because that is the other thing about the brain
    /// he can change, and the two fail in related ways — a model name the
    /// provider does not serve and a key it will not accept produce the same
    /// silence at the same moment.
    /// Sits under both destination rows on purpose.
    ///
    /// This is the owner's *choice*, and the two rows above are the two places
    /// that choice has to land — this window, which picks it up at once, and
    /// the appliance, which reads its model from launch flags and therefore
    /// only learns about it when it next starts. They normally agree, because
    /// changing the model here rewrites the appliance's job as well.
    ///
    /// **They can drift, and one of the ways is new.** A reconcile that cannot
    /// read the configuration now deliberately changes nothing rather than
    /// tearing the appliance down — which is right, and it means a model change
    /// made in that window updates the store while the running appliance keeps
    /// the model it was started with. So this row must not say "the model
    /// Mynah uses" as though there were one place to look. The appliance row
    /// above reports what the phone is *actually* running, and if the two ever
    /// disagree the owner can see it rather than being told a number that is
    /// true of only half the product.
    /// **The owner picks between two, never out of a catalogue.**
    ///
    /// The row offered nothing at all for a cloud provider for a while, on the
    /// argument that a model name is a lookup against a vendor list that changes
    /// without notice, in a vocabulary the owner has no reason to have learned.
    /// That argument is still right about *catalogues* and was wrong about
    /// *choices*: it concluded from "they cannot rank nine ids" that they cannot
    /// want a slower better answer, which does not follow. Quick or careful is a
    /// judgement about the question in front of them.
    ///
    /// So both kinds of brain now offer the same button, over a list this
    /// product controls the length of — two, from `CloudBrainModelCatalog` — or
    /// over what Ollama has actually pulled, which is the same shape of choice
    /// for the same reason.
    private var modelRow: some View {
        SettingsRow(
            "The model it thinks with",
            detail: modelRowDetail
        ) {
            // One thing to pick is not a choice, and a sheet showing a single
            // row the owner cannot move off is a button that wastes their time.
            if offeredModels.count > 1 {
                MynahButton("Change", kind: .secondary) { isChangingModel = true }
            }
        }
    }

    /// Model names the local runtime actually has. Empty for an API provider —
    /// which is also what hides the button.
    /// The local runtime's models, **and only when a local runtime is what is
    /// doing the thinking.**
    ///
    /// The sheet's own comment already said this — "the probe knows exactly
    /// what is installed for a local runtime; for an API provider nobody here
    /// knows what the company is serving this week" — and then the value was
    /// passed in unconditionally. So an owner on DeepSeek, with Ollama also
    /// installed, opened "change the model" and was offered qwen and gemma:
    /// *"it's showing me local model picker but i am using deepseek api"*.
    ///
    /// Worse than confusing, it was actionable: picking one would have stored a
    /// local model name against a cloud provider.
    ///
    /// Empty for a cloud brain, whose two choices come from the catalogue
    /// instead — see `offeredModels`.
    ///
    /// **Only for "change the model".** For "change where the words go", use
    /// `installedLocalModels`, and see why below.
    private var localModels: [String] {
        guard model.brain?.keepsWordsOnDevice == true else { return [] }
        return installedLocalModels
    }

    /// Everything the local runtime has pulled, whatever the brain is now.
    ///
    /// **The gate on `localModels` above is right there and wrong here**, and
    /// shipping it on both was a bug the owner hit within the hour: on DeepSeek,
    /// opening "where your words go", picking "On this Mac" and being told *"No
    /// local model has finished downloading"* — with qwen3.5:4b sitting on the
    /// disk, pulled by this app.
    ///
    /// The gate exists because offering an owner's Ollama models while they are
    /// on DeepSeek would let them store a local model name against a cloud
    /// provider. That reasoning holds for the sheet that changes the *model*
    /// within a provider. It inverts here: this sheet is how somebody on a cloud
    /// brain moves *to* local, so requiring them to already be local shuts the
    /// door from the only side anybody needs to open it from.
    private var installedLocalModels: [String] {
        var names = model.probe?.localRuntime.installedModels.sorted() ?? []
        names.removeAll { $0 == PersonaVoice.model }
        if model.personaReady { names.append(PersonaVoice.model) }
        return names
    }

    /// The provider identifier the model catalogue is keyed by, or `nil` for a
    /// local runtime, which has no vendor to ask.
    private var cloudProvider: String? {
        guard model.brain?.keepsWordsOnDevice != true else { return nil }
        return model.brain?.keyProvider
    }

    /// What the owner may choose between, whichever kind of brain they are on.
    ///
    /// Deliberately one property rather than two branches at every call site.
    /// The row, its wording and the sheet all have to agree about whether there
    /// is a choice, and the previous shape — a `localModels` that the sheet was
    /// then passed *unconditionally* — is exactly how they came to disagree:
    /// an owner on DeepSeek with Ollama also installed opened "change the
    /// model" and was offered qwen and gemma. Picking one would have stored a
    /// local model name against a cloud provider.
    private var offeredModels: [String] {
        if let cloudProvider {
            return CloudBrainModelCatalog.models(forProvider: cloudProvider)
        }
        return localModels
    }

    private var modelRowDetail: String {
        let current = model.brain?.modelName.map { "Currently \($0)." }
            ?? "Mynah hasn't recorded which model it is on."
        guard offeredModels.count > 1 else {
            // Nothing to pick between: either a local runtime with one model
            // pulled, or a provider this build has no picks for.
            return current + " Mynah picks the model for this provider."
        }
        let choice = cloudProvider == nil
            ? " Pick from what this Mac has pulled."
            : " Pick the quick one or the careful one."
        return current + choice + " This window changes over straight away. Your phone "
            + "picks it up the next time the appliance starts."
    }

    private var recheckRow: some View {
        VStack(alignment: .leading, spacing: s3) {
            SettingsRow(
                "Check the key still works",
                detail: "Asks a real question, the way Mynah does, so a key that has "
                    + "run out of credit is caught here rather than mid-answer."
            ) {
                if case .checking = model.checkState {
                    ProgressView().controlSize(.small).tint(Palette.accent.fill)
                } else {
                    MynahButton("Check now", kind: .secondary) {
                        Task { await model.recheckKey() }
                    }
                }
            }
            checkResult
        }
    }

    @ViewBuilder
    private var checkResult: some View {
        switch model.checkState {
        case .idle, .checking:
            EmptyView()
        case .good(let sentence):
            Text(sentence)
                .mynahFont(.body)
                .foregroundStyle(Palette.state.good)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, s4)
        case .bad(let sentence):
            Text(sentence)
                .mynahFont(.body)
                .foregroundStyle(Palette.state.critical)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, s4)
                .transition(.push(from: .top).combined(with: .opacity))
        }
    }

    // MARK: Voice

    private var voiceSection: some View {
        SettingsGroup(SettingsGroupTitle.voice) {
            SettingsRow("You speak into", detail: PrivacyClaim.microphone) {
                Text("Phone or Mac").mynahFont(.bodyEmphasis).foregroundStyle(Palette.ink.secondary)
            }
            MynahDivider()

            SettingsRow(
                "Turning your voice into words",
                detail: model.speech.isReady
                    ? "Happens on this Mac. Your recordings are not uploaded anywhere."
                    : "Mynah can't find what it uses to turn speech into words on this Mac."
            ) {
                if model.speech.isReady, let name = model.speech.modelName {
                    StatusPill(name, tone: .good)
                } else {
                    MynahButton("Set Mynah up again", kind: .secondary) { app.restartSetup() }
                }
            }
            MynahDivider()

            SettingsRow(
                "Speaking the answer",
                detail: "The voice Mynah answers in is generated on this Mac."
            ) {
                Text("This Mac").mynahFont(.bodyEmphasis).foregroundStyle(Palette.ink.secondary)
            }
            MynahDivider()

            // The detail line explains the consequence, not the mechanism. The
            // owner is choosing how they want to be answered; that this rewrites
            // a section of the system prompt is not their problem.
            // The daemon reads this file once at start-up (main.swift
            // resolveReplyStyle), so saving also reconciles the supervised
            // service. The switch and the running appliance then tell the same
            // truth immediately.
            // **The "Answer with voice notes" switch is deliberately absent.**
            //
            // Mynah speaking its replies is built and tested; it is not offered.
            // The owner's call: sending voice notes and calling both earn their
            // place, but an assistant answering aloud when you typed at it is a
            // step past what people will use. Shipping a capability is not the
            // same decision as enabling it.
            //
            // The switch that matters is `ReplyStyle.spokenRepliesAreAvailable`,
            // not this row. Gating the behaviour rather than hiding the control
            // is what stops an owner who turned it on yesterday being stranded
            // with a spoken appliance and no way to turn it off.
        }
    }

    // MARK: Calls

    /// Talking to Mynah out loud: whether it can happen, how it sounds, and
    /// whether anything survives it.
    private var callSection: some View {
        SettingsGroup(SettingsGroupTitle.calls) {
            callReadinessRow
            MynahDivider()

            SettingsRow(
                "Gemma 4 Persona Voice",
                detail: model.brain?.modelName == PersonaVoice.model
                    ? "Already your main model. Calls use it too."
                    : "Use this local 31B model for live calls only. Messages and follow-up work use your usual model."
            ) {
                if model.brain?.modelName == PersonaVoice.model {
                    StatusPill("Main model", tone: .neutral)
                } else {
                    Toggle("", isOn: Binding(
                        get: { model.personaCalls },
                        set: { model.setPersonaCalls($0) }
                    ))
                    .labelsHidden()
                    .mynahToggle()
                    .disabled(!model.personaReady && !model.personaCalls)
                }
            }
            if !model.personaReady {
                SettingsRow(
                    "Local server unavailable",
                    detail: "Start Persona Voice on this Mac before calling with it. The model is a separate 18.7 GB download."
                ) {
                    Link("Setup", destination: URL(string: "https://l33tdawg.github.io/mynah/#persona")!)
                    MynahButton("Check again", kind: .secondary) {
                        Task { await model.refreshPersona() }
                    }
                }
            }
            MynahDivider()
            callVoiceRow
            MynahDivider()

            SettingsRow(
                "Send the transcript to my chat",
                detail: "When a call ends, what was said is posted back into your chat, "
                    + "so there is a record of it."
            ) {
                Toggle("", isOn: Binding(
                    get: { model.sendsCallTranscript },
                    set: { model.setSendsCallTranscript($0) }
                ))
                .labelsHidden()
                .mynahToggle()
            }
        }
    }

    /// Whether `//call` will work, taken from the fact the refusal is built on.
    ///
    /// **This row used to be about the model and it was the wrong barrier.** It
    /// reported `keepsWordsOnDevice`, because that was what
    /// `CallInvitation.refusal` refused on — a brain running on this Mac was
    /// assumed too slow to hold a call. That assumption died on measurement (see
    /// `CallInvitation.refusal(isSetUpForCalls:)`), and this row died with it.
    ///
    /// The barrier that remains is the relay secret, and it is the one the owner
    /// was never told about: on a Mac without it, an owner following this row's
    /// old advice switched to an API model, tried again, and was refused for a
    /// reason nothing had mentioned. So the row reports the *real* condition.
    ///
    /// **It reads the daemon's own refusal now, not one of the facts behind it.**
    ///
    /// That doc line used to say `CallHost` was the single source, "so the two
    /// cannot drift into disagreeing" — and then 1.7.0 gave the refusal a second
    /// barrier, `BrainCapabilities.holdsARealtimeCall`, and they disagreed
    /// immediately. On a Mac with the relay secret and a local brain the row
    /// showed a green "Ready" and an instruction to text //call, while //call
    /// answered that a call needs a cloud brain. The secret is minted for every
    /// owner at phone linking, so that was the default state, not an edge.
    ///
    /// Asking `CallInvitation.refusal` is what makes the claim structurally
    /// true: a third barrier added tomorrow reaches this row without anybody
    /// remembering it exists. Found by the 1.7.0 audit.
    @ViewBuilder
    private var callReadinessRow: some View {
        // `.hosted` when the brain choice was never recorded: that was this
        // row's behaviour before the barrier existed, and an unset choice is not
        // evidence of a local model.
        let refusal = CallInvitation.refusal(
            isSetUpForCalls: CallHost.isSetUpForCalls(),
            brain: model.brainOption?.keepsWordsOnDevice == true ? .onDevice : .hosted
        )
        SettingsRow(
            "Talking to Mynah out loud",
            detail: refusal?.sentence
                ?? "Text \(CallInvitation.command) to yourself and tap the link it sends back. "
                    + "You can interrupt it mid-sentence."
        ) {
            StatusPill(
                refusal == nil ? "Ready" : "Not set up",
                tone: refusal == nil ? .good : .neutral
            )
        }
    }

    @ViewBuilder
    private var callVoiceRow: some View {
        switch model.callVoices {
        case .checking:
            SettingsRow(
                "The voice on a call",
                detail: "Mynah is looking for the natural voice on this Mac."
            ) {
                ProgressView().controlSize(.small).tint(Palette.accent.fill)
            }

        case .missing:
            // No picker at all in this state, on purpose. A menu of voices that
            // cannot be spoken is a control the owner sets and never hears.
            SettingsRow(
                "The voice on a call",
                detail: "The natural voice isn't installed on this Mac, so calls use the voice "
                    + "built into macOS. It works, and it sounds robotic."
            ) {
                StatusPill("Built-in voice", tone: .neutral)
            }

        case .installed(let names):
            VStack(alignment: .leading, spacing: s3) {
                SettingsRow(
                    "The voice on a call",
                    detail: "Generated on this Mac, like the voice notes. A name tells you "
                        + "nothing about how a voice sounds, so listen to one before you keep it."
                ) {
                    HStack(spacing: s4) {
                        // A play glyph, not the word "Listen".
                        //
                        // The word did not fit: at 220pt of picker beside it the
                        // row ran out of width and AppKit broke the label across
                        // two lines as "List" / "en", which is worse than any
                        // icon. It is also the one control here whose meaning a
                        // triangle carries better than a verb — everything else
                        // on this screen is a switch or a menu.
                        //
                        // The accessibility label keeps the word, because a
                        // screen reader saying "play" alone would not say what
                        // is being played.
                        if model.isPlayingCallVoice {
                            ProgressView().controlSize(.small).tint(Palette.accent.fill)
                                .frame(width: 28)
                        } else {
                            Button {
                                Task { await model.playCallVoice() }
                            } label: {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Palette.ink.primary)
                                    .frame(width: 28, height: 24)
                                    .background(Palette.surface.sunken, in: RoundedRectangle(cornerRadius: 7))
                            }
                            .buttonStyle(.plain)
                            .pointingHandCursor()
                            .help("Hear this voice")
                            .accessibilityLabel("Hear this voice")
                        }
                        Picker("", selection: Binding(
                            get: { model.callVoice },
                            set: { model.setCallVoice($0) }
                        )) {
                            ForEach(names, id: \.self) { name in
                                Text(CallVoiceLibrary.displayName(name)).tag(name)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 220)
                    }
                }
                // Beside the voice, because they are one decision: a voice at
                // the wrong pace is the wrong voice, and Listen plays both so
                // the owner judges the thing they will actually hear rather
                // than a number.
                SettingsRow(
                    "How fast it talks",
                    detail: "The default is a little quicker than normal reading pace. "
                        + "A call is an exchange, not an audiobook."
                ) {
                    HStack(spacing: s4) {
                        Slider(
                            value: Binding(
                                get: { model.callSpeed },
                                set: { model.setCallSpeed($0) }
                            ),
                            in: CallPreferences.slowest...CallPreferences.fastest
                        )
                        .frame(width: 180)
                        Text(String(format: "%.2f×", model.callSpeed))
                            .mynahFont(.mono)
                            .foregroundStyle(Palette.ink.secondary)
                            .frame(width: 52, alignment: .trailing)
                            .monospacedDigit()
                    }
                }
                if let problem = model.callVoiceProblem {
                    Text(problem)
                        .mynahFont(.body)
                        .foregroundStyle(Palette.state.critical)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, s4)
                }
            }
            .mynahAnimation(Motion.fade, value: model.callVoiceProblem)
        }
    }

    // MARK: Phone

    /// **The number came out of the value slot, and that is most of the fix.**
    ///
    /// It was a bare number, right-aligned in mono where a *value* goes,
    /// directly above a row about calling. Everything about that placement says
    /// "this is the number you ring" — the owner read it that way and he was
    /// reading the layout correctly. The words never claimed it; the position
    /// did.
    ///
    /// So the number moves into a sentence, where it can be given a job, and the
    /// value slot gets a status instead. "Nothing dials this number" is the
    /// clause doing the work — the rest is the sentence it needed to sit in. It
    /// also keeps the allowlist fact, which was in the old detail and is worth
    /// not losing.
    private var signalAccountRow: some View {
        SettingsRow(
            "Your Signal account",
            detail: model.phone.linkedNumber.map {
                "Mynah listens to the thread you send yourself, on \($0). Nothing dials "
                    + "this number — and messages from anyone else are ignored."
            } ?? "Mynah hasn't been told which Signal account to listen on."
        ) {
            if model.phone.linkedNumber != nil {
                StatusPill("Linked", tone: .good)
            } else {
                // **A status is not an instruction.** "Not set" told a new owner
                // what was wrong and nothing about what to do, and the only
                // button that opens the QR screen was two groups away in
                // Unfinished — which renders solely when `deferredSetupSteps` is
                // non-empty. An owner who was never offered the step, or whose
                // step was resolved, saw the problem stated on a row that could
                // not fix it.
                //
                // Same sheet the Unfinished row opens, so linking from here
                // clears that step too and the two cannot disagree. The pill
                // goes rather than sitting beside the button: the detail line
                // already says it is not set, and no other row in this window
                // puts a status and a control in the same slot.
                MynahButton("Link my phone", kind: .secondary) { isLinkingPhone = true }
            }
        }
    }

    private func phoneSection(app: AppModel) -> some View {
        SettingsGroup(SettingsGroupTitle.phone) {
            channelChoiceRow(app: app)
            MynahDivider()

            // **Only when Signal is part of this appliance**, which is the same
            // rule `whatsAppPairingRow` has had since the picker shipped and
            // this row did not. An owner who chose WhatsApp was still shown
            // "Mynah hasn't been told which Signal account to listen on" over a
            // Link button — a fault, stated in the value slot, about a channel
            // they had switched off.
            //
            // The second clause keeps the way out: a Mac with Signal linked and
            // the channel turned off still shows the row, because the unlink
            // control lives under it and hiding it would strand the account.
            if model.channels.includes(.signal) || model.phone.linkedNumber != nil {
                signalAccountRow
                MynahDivider()
            }

            // The phone group is where an owner looks for what their phone can
            // do, and until now it said only that Mynah answers. Calling was
            // documented once, under a heading about model speed, which is not
            // where anybody goes to ask "what can I do with this thing".
            //
            // The condition is stated rather than left to the Calls group: an
            // unqualified "you can call it" sends an owner on a local model to
            // be refused, and the refusal is not a bug they can act on.
            SettingsRow(
                "You can also call it",
                // **Two barriers, not one.** The model refusal fires first and
                // hid the other: `CallHost` also needs a relay secret, which
                // does not exist on the owner's Mac — verified — so calling has
                // never been possible here for two reasons and this row named
                // one. An owner who switched to an API model on `thread`'s word
                // would have been refused again, for a reason nothing had
                // mentioned.
                //
                // The last sentence is checked rather than hoped:
                // `handleCallRequest` wraps `calls.start()` in a `catch` and
                // replies, so a failure does reach him as a message.
                //
                // **"in Signal" became a lie the day the picker shipped.** The
                // command works on whichever channel the message arrives on —
                // `ChannelSet` routes the reply back to the thread it came from
                // — so naming one channel sent a WhatsApp-only owner to an app
                // they had deliberately not linked.
                detail: "Send \(CallInvitation.command) to yourself on \(model.channels.summary) "
                    + "and tap the link it sends back — you talk out loud and can interrupt it "
                    + "mid-sentence. It needs a brain that answers fast, so it is turned down on "
                    + "a model that runs on this Mac, and this Mac has to be set up for calls. "
                    + "If it can't, it tells you when you ask."
            ) { EmptyView() }
            MynahDivider()

            whatsAppPairingRow(app: app)
            MynahDivider()
            GlassesPairingView(channels: model.channels)
            MynahDivider()

            SettingsRow(
                "Can Mynah reach it",
                detail: model.phone.reachabilityDetail(helper: model.helperState)
            ) {
                StatusPill(
                    model.phone.reachabilityLabel(helper: model.helperState),
                    // **Every chosen channel, not signal-cli's socket.** Green
                    // here used to mean "Signal is up", which on a WhatsApp-only
                    // Mac could never happen and on a Both Mac was green with
                    // WhatsApp dead.
                    tone: model.phone.isReachableOnEveryChosenChannel ? .good : .neutral
                )
            }

            // Ships the moment the engine can honour it. Until then no button
            // appears, because a control that quietly does nothing teaches the
            // owner their choices are not real.
            if model.canUnlinkPhone, model.phone.linkedNumber != nil {
                MynahDivider()
                SettingsRow(
                    "Link a different phone",
                    detail: "Mynah stops answering this number and forgets it, so you can scan a "
                        + "new code. Your messages stay on your phone."
                ) {
                    MynahButton("Unlink", kind: .secondary) { isConfirmingUnlink = true }
                }
                // Whatever the attempt left for the owner to do — most often
                // "it worked, now remove Mynah from Linked Devices on your
                // phone", which is a real step and not an error.
                if let note = model.unlinkNote {
                    Text(note)
                        .mynahFont(.body)
                        .foregroundStyle(Palette.ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, s3)
                }
            } else if model.phone.linkedNumber != nil {
                MynahDivider()
                SettingsRow(
                    "Changing which phone Mynah answers",
                    detail: "This is set when Mynah is installed on this Mac, and changing it "
                        + "means setting Mynah up again."
                ) {
                    MynahButton("Set Mynah up again", kind: .secondary) { app.restartSetup() }
                }
            }
        }
    }

    // MARK: Privacy

    /// Specific and honest, one line per thing that could leave.
    ///
    /// No reassurance that is not a fact, and no fact stated more warmly than it
    /// deserves — the cloud row says the company's name.
    private var privacySection: some View {
        SettingsGroup(SettingsGroupTitle.privacy) {
            SettingsRow(
                "What you say, while Mynah thinks",
                detail: leavesForThinking
            ) {
                StatusPill(
                    model.brain?.destination ?? "Not chosen",
                    // The Privacy list is where the pair reads most plainly:
                    // "Stays here" green two rows down, the provider amber
                    // here. Nothing chosen stays grey — an unanswered question
                    // is not a destination.
                    tone: model.brain.map { $0.keepsWordsOnDevice ? .good : .caution } ?? .neutral
                )
            }
            MynahDivider()

            SettingsRow(
                "Your recordings",
                detail: "They are turned into words here and never sent anywhere."
            ) {
                StatusPill("Stays here", tone: .good)
            }
            MynahDivider()

            SettingsRow(
                "What Mynah remembers",
                detail: "Kept on this Mac, in a folder only you can read."
            ) {
                MynahButton("See it", kind: .secondary) { onOpenSection(.memories) }
            }
            MynahDivider()

            SettingsRow(
                "Looking something up on the web",
                detail: "When a question needs the internet, the words Mynah searches for go "
                    + "to a search engine. The rest of what you said does not."
            ) {
                StatusPill("Only when needed", tone: .neutral)
            }
            MynahDivider()

            // On this list because it is a thing that leaves. It is also the
            // only one the owner did not cause by speaking — it happens on its
            // own — which makes leaving it off the list the worst omission
            // available. The switch is in About, named here so it can be found.
            // Shortened, and the length was duplication rather than thoroughness:
            // the About tab carries the same explanation at the row where the
            // owner can actually act on it. This one's job is to appear on the
            // list of things that leave, which it now does in a line.
            SettingsRow(
                "Checking for a newer Mynah",
                detail: "Mynah asks GitHub every fifteen minutes whether there is a newer version. "
                    + "The switch is on the About tab."
            ) {
                StatusPill(
                    model.checksForUpdates ? "Every 15 minutes" : "Turned off",
                    tone: model.checksForUpdates ? .neutral : .good
                )
            }
        }
    }

    private var leavesForThinking: String {
        guard let brain = model.brain else {
            return "Mynah hasn't recorded where it sends your words to think."
        }
        if brain.keepsWordsOnDevice {
            return "Nothing. Mynah works out its answer here, on this Mac."
        }
        return "Sent to \(brain.destination) each time you ask something, so it can work "
            + "out an answer."
    }

    // MARK: Answering

    private func answeringSection(app: AppModel) -> some View {
        @Bindable var app = app
        return SettingsGroup(SettingsGroupTitle.answering) {
            // Names the panel, because the panel is the visible half of this
            // setting. The row used to promise something with no evidence on
            // screen: the window closed, one menu-bar glyph appeared, and the
            // owner had no way to tell whether anything was still listening.
            SettingsRow(
                "Keep answering from my phone",
                detail: app.answeringServiceError
                    // "Window closed" and "quit" are two different things and
                    // this sentence now says which is which, because getting
                    // them confused is exactly what happened: the owner quit
                    // Mynah, Signal kept answering, and nothing anywhere had
                    // told him it would.
                    ?? ("Mynah runs privately in the background with this window closed. "
                        + "Turn this off, or quit Mynah, to stop the phone bridge.")
            ) {
                Toggle("", isOn: $app.keepsAnsweringWhenClosed).labelsHidden().mynahToggle()
            }
            MynahDivider()
            backgroundHelperRow
            MynahDivider()
            SettingsRow("Pause answering", detail: "Mynah stays open but stops replying.") {
                Toggle("", isOn: $app.isPaused).labelsHidden().mynahToggle()
            }
            MynahDivider()
            checkingOnThingsRow
            if model.checksOnThings {
                MynahDivider()
                checkingIntervalRow
            }
            MynahDivider()
            calendarRow
            if model.mirrorsToCalendar {
                MynahDivider()
                calendarTargetRow
                calendarTargetTrouble
            }
            MynahDivider()
            calendarUndoRow
            calendarRemovalResult
        }
    }

    /// **The switch a thing that writes to your calendar has to have.**
    ///
    /// Until 1.7.8 the only way to stop the mirror was revoking a system
    /// permission, which is a blunt instrument that leaves everything already
    /// written behind with nothing able to take it back.
    ///
    /// The sentence names the calendar by name, because that is what the owner
    /// will look for in Calendar.app, and says what turning it off does *not*
    /// do — the question anybody reaching for this switch is actually asking.
    private var calendarRow: some View {
        SettingsRow(
            "Put dated tasks in my calendar",
            detail: "Mynah keeps its own calendar, named Mynah, and puts tasks that have a date "
                + "in it so your Mac, phone and watch do the reminding. Turning this off stops "
                + "new ones; anything already there stays until you remove it below."
        ) {
            Toggle("", isOn: Binding(
                get: { model.mirrorsToCalendar },
                set: { model.setMirrorsToCalendar($0) }
            ))
            .labelsHidden()
            .mynahToggle()
        }
    }

    /// **Which calendar, because until now nobody could say.**
    ///
    /// The owner, 22 August 2026: *"we need a ui interface to configure which
    /// calendar it writes to so you can choose"*. Before this, the account was
    /// picked by `EventKitCalendar.writableSource()` — iCloud, then any other
    /// CalDAV account, then this Mac — and no screen anywhere said which one had
    /// won, so an owner whose phone shows a Google calendar had no way to say so
    /// and no way to find out where their events had gone.
    ///
    /// **The menu is empty until the owner presses the button, on purpose.**
    /// Listing calendars needs the same permission as writing to them, and
    /// `EventKitCalendar.prepare()` is deliberately called at the first moment
    /// there is a dated task rather than at launch — a prompt that arrives
    /// before the feature has done anything for you is one people decline for
    /// ever, and macOS remembers a refusal permanently. Opening a settings tab
    /// must therefore not be able to raise that prompt; pressing a button that
    /// says "Choose a calendar" is the owner asking for it.
    @ViewBuilder
    private var calendarTargetRow: some View {
        SettingsRow(
            "Which calendar",
            detail: model.calendarChoices.isEmpty
                ? "Mynah keeps its own calendar unless you pick one of yours."
                : "Pick one of your own calendars and dated tasks go straight there, so they show "
                    + "up wherever that calendar already does."
        ) {
            if model.calendarChoices.isEmpty {
                if model.isLoadingCalendarChoices {
                    ProgressView().controlSize(.small).tint(Palette.accent.fill)
                } else {
                    MynahButton("Choose a calendar", kind: .secondary) {
                        Task { await model.loadCalendarChoices() }
                    }
                }
            } else {
                Picker("", selection: Binding(
                    get: { model.calendarTarget },
                    set: { target in Task { await model.setCalendarTarget(target) } }
                )) {
                    // Mynah's own first and always, because it must stay
                    // pickable on a Mac where the list below is empty — and
                    // because "make me one" is a different kind of answer from
                    // "use that one", not just another row.
                    Text(CalendarTarget.own.name(among: model.calendarChoices))
                        .tag(CalendarTarget.own)
                    Divider()
                    ForEach(model.calendarChoices) { choice in
                        Text("\(choice.title) — \(choice.account)")
                            .tag(CalendarTarget.existing(identifier: choice.id))
                    }
                }
                .labelsHidden()
                .frame(width: 240)
            }
        }
        // **Only when macOS has already said yes.** `alreadyAllowed` reads the
        // authorization status and asks nothing, so this cannot raise a prompt
        // — which is the whole constraint. An owner who granted access weeks ago
        // gets the list straight away; one who has not sees the button, and
        // pressing it is them asking. Without the guard this would be exactly
        // the launch-time prompt the subsystem refuses to make.
        .task {
            guard model.calendarChoices.isEmpty, EventKitCalendar.alreadyAllowed else { return }
            await model.loadCalendarChoices()
        }
    }

    /// Why the list is empty, when it is empty for a reason.
    ///
    /// An empty menu with no explanation reads as "you have no calendars", which
    /// is almost never what happened — see `every dead end needs a door`: the
    /// sentence names the System Settings pane rather than leaving the owner to
    /// find it.
    @ViewBuilder
    private var calendarTargetTrouble: some View {
        if let trouble = model.calendarChoicesRefused {
            Text(trouble)
                .mynahFont(.body)
                .foregroundStyle(Palette.state.critical)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, s4)
        }
    }

    /// The undo, which is a real one: the calendar and everything in it.
    ///
    /// Same act as dragging it to the bin in Calendar.app, deliberately — a
    /// second mechanism the owner has to trust separately is a worse answer than
    /// the one they already know.
    ///
    /// **Both halves of the sentence change with the target.** Aimed at one of
    /// the owner's own calendars this button does not delete a calendar at all —
    /// it takes back the events named in the ledger — and a row that still said
    /// "Deletes the Mynah calendar" would be describing something it is not
    /// about to do, on the one control in this app that destroys data.
    private var calendarUndoRow: some View {
        SettingsRow(
            model.calendarTarget == .own
                ? "Remove Mynah's calendar"
                : "Take Mynah's events back out",
            detail: model.calendarTarget == .own
                ? "Deletes the Mynah calendar and every event it put there. Your own calendars "
                    + "are untouched, and your tasks stay on the board."
                : "Removes only the events Mynah added to the calendar you chose. That calendar "
                    + "and everything else in it stay exactly as they are, and your tasks stay "
                    + "on the board."
        ) {
            if model.calendarRemoval == .removing {
                ProgressView().controlSize(.small).tint(Palette.accent.fill)
            } else {
                MynahButton("Remove", kind: .secondary) {
                    Task { await model.removeMynahCalendar() }
                }
            }
        }
    }

    @ViewBuilder
    private var calendarRemovalResult: some View {
        switch model.calendarRemoval {
        case .idle, .removing:
            EmptyView()
        case .removed(let sentence):
            Text(sentence)
                .mynahFont(.body)
                .foregroundStyle(Palette.state.good)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, s4)
        case .refused(let sentence):
            Text(sentence)
                .mynahFont(.body)
                .foregroundStyle(Palette.state.critical)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, s4)
        }
    }

    /// The one switch that lets Mynah message first.
    ///
    /// Everything else this appliance sends is an answer to something the owner
    /// said. This is not, which is why it is off until somebody turns it on and
    /// why the sentence says exactly what would arrive rather than describing a
    /// capability.
    private var checkingOnThingsRow: some View {
        SettingsRow(
            "Check on things and tell me",
            detail: "Mynah looks at what your other agents have sent and what's on its task "
                + "list, and messages every chat you linked only when something has changed. "
                + "It uses your own self-chat, so nothing it sends makes your phone ring."
        ) {
            Toggle("", isOn: Binding(
                get: { model.checksOnThings },
                set: { model.setChecksOnThings($0) }
            ))
            .labelsHidden()
            .mynahToggle()
        }
    }

    /// **"signal or whatsapp or both" — the owner's words, 7 August 2026.**
    ///
    /// A `Picker` over three named states rather than two toggles, and the
    /// reason is the fourth state two toggles have: neither. Two switches let an
    /// owner turn both off, at which point Mynah is running, healthy, and
    /// unreachable — with no row on this screen saying so, because each switch
    /// individually looks like a reasonable thing to have off. The picker cannot
    /// express it, so it cannot happen by accident.
    ///
    /// Turning WhatsApp on does not pair it. That is the row underneath, and it
    /// is deliberately a separate step: the choice is a setting, and pairing is
    /// a QR code the owner has to be holding their phone for.
    private func channelChoiceRow(app: AppModel) -> some View {
        SettingsRow(
            "Where you message it",
            detail: model.channelChoiceDetail
        ) {
            Picker("", selection: Binding(
                get: { model.channels },
                set: { selection in
                    guard model.setChannels(selection) else { return }
                    // Only on a real change. `setChannels` returns false when
                    // nothing moved, and reconciling anyway would bounce
                    // signal-cli for a picker the owner opened and closed.
                    Task { await app.reconcileAnsweringService(becauseTheOwnerAsked: true) }
                }
            )) {
                Text("Signal").tag(ChannelSelection.signalOnly)
                // **Always offered, even on a build that cannot run WhatsApp.**
                //
                // These were conditional, and a `Picker` whose selection is not
                // among its tags shows blank. The stored choice is read from
                // disk independently of whether this build has the bridge, so an
                // owner who chose Both and then installed a build without Node
                // — or copied their preferences to another Mac — got an empty,
                // disabled control holding a value they could no longer see or
                // change. The one thing they would want at that moment is to set
                // it back to Signal, and that was the one thing the screen made
                // impossible.
                //
                // The picker is still disabled below, so nothing new can be
                // chosen. It can now always *show* what is set and always be
                // returned to Signal by a build that can honour it.
                Text("WhatsApp").tag(ChannelSelection.whatsAppOnly)
                Text("Both").tag(ChannelSelection.both)
            }
            .labelsHidden()
            .frame(width: 180)
            // Disabled only when this build has no bridge AND the stored choice
            // does not involve it. A stored choice this build cannot honour has
            // to stay changeable, or it is permanent.
            //
            // **`whatsAppIsInThisBuild`, not `canRunWhatsApp`.** The second is
            // also false when no number has been allowlisted yet — and that is
            // precisely the owner who needs to pick WhatsApp, because picking it
            // is what reveals the pairing row that supplies the number. Gating
            // on it closed the only way out of the state.
            .disabled(!model.whatsAppIsInThisBuild && !model.channels.includes(.whatsapp))
        }
    }

    /// Whether WhatsApp is actually paired, and the way to pair it.
    ///
    /// Shown only when WhatsApp is chosen, because a pairing control for a
    /// channel that is off is an invitation to link an account nothing will
    /// then read.
    @ViewBuilder
    private func whatsAppPairingRow(app: AppModel) -> some View {
        // `whatsAppIsInThisBuild` rather than `canRunWhatsApp`: pairing is how
        // an owner with no allowlisted number gets one, so hiding it until they
        // have one is a locked door with the key behind it.
        if model.channels.includes(.whatsapp), model.whatsAppIsInThisBuild {
            MynahDivider()
            SettingsRow(
                "Your WhatsApp account",
                detail: model.whatsAppPairing.detail
            ) {
                if model.whatsAppPairing.isPaired {
                    StatusPill("Linked", tone: .good)
                } else {
                    MynahButton("Link WhatsApp", kind: .secondary) { isLinkingWhatsApp = true }
                }
            }
            MynahDivider()
            // **The way back, which did not exist.** `isPaired` only asks
            // whether creds.json is there, so a session WhatsApp had already
            // invalidated — the owner removed the device from their phone, which
            // is the ordinary way this ends — showed "Linked" for ever over a
            // bridge that could not connect, with no control to clear it.
            SettingsRow(
                "Link a different WhatsApp",
                detail: "Mynah forgets this WhatsApp session so you can scan a new code. "
                    + "Do this if you removed Mynah under Linked Devices on your phone, or if "
                    + "WhatsApp stopped answering and re-linking is the fix."
            ) {
                MynahButton("Unlink", kind: .secondary) {
                    Task {
                        // Stopped first: removing the session from under a
                        // running Baileys is how a half-written one gets
                        // recreated a second later.
                        await SignalBackgroundServiceManager.shared.disable(
                            because: "unlinking WhatsApp, which cannot happen while the bridge holds the session"
                        )
                        do {
                            try WhatsAppPairing.forgetSession()
                        } catch {
                            model.forgetWhatsAppFailed(error)
                        }
                        await app.reconcileAnsweringService(becauseTheOwnerAsked: true)
                        model.refresh()
                    }
                }
                .disabled(!model.whatsAppPairing.isPaired)
            }
        }
    }

    private var checkingIntervalRow: some View {
        SettingsRow("How often it looks", detail: "Nothing is sent unless something changed.") {
            Picker("", selection: Binding(
                get: { model.checksEveryMinutes },
                set: { model.setChecksEveryMinutes($0) }
            )) {
                ForEach(SettingsModel.checkIntervals, id: \.self) { minutes in
                    Text(SettingsModel.intervalName(minutes)).tag(minutes)
                }
            }
            .labelsHidden()
            .frame(width: 180)
        }
    }

    /// What macOS is actually doing with the helper, as opposed to what Mynah
    /// last asked it to do.
    ///
    /// **The switch above is a request; this row is the answer.** Writing a
    /// LaunchAgent puts an entry in System Settings → General → Login Items, and
    /// the owner can turn it off there. When they do, the phone stops being
    /// answered and every screen in this app carried on saying answering was on
    /// — because nothing asked. That is why `state()` exists and why this row
    /// reads it rather than mirroring the toggle.
    ///
    /// Deliberately not a control. Mynah cannot switch a Login Item back on from
    /// in here; only the owner can, in System Settings. A button that could not
    /// do the thing it named would be worse than the sentence that says where
    /// the thing is.
    @ViewBuilder
    private var backgroundHelperRow: some View {
        // "With the window closed", not "when Mynah is closed". The helper
        // stops when Mynah quits, so the old title named the wrong event and
        // read as a promise the app no longer keeps.
        SettingsRow("The helper that answers with the window closed", detail: helperDetail) {
            switch model.helperState {
            case .running:
                StatusPill("Running", tone: .good)
            case .installedButNotRunning:
                StatusPill("Switched off", tone: .neutral)
            case .absent:
                StatusPill("Not installed", tone: .neutral)
            case .unknown, .none:
                // No pill at all while the first answer is in flight. A pill
                // that says "Off" for half a second and then corrects itself is
                // the screen guessing out loud.
                EmptyView()
            }
        }
    }

    private var helperDetail: String {
        switch model.helperState {
        case .running:
            return "macOS is running it, so your phone reaches Mynah with this window closed."
        case .installedButNotRunning:
            // The one that needed saying. macOS has stopped it, Mynah cannot
            // start it, and until now nothing told the owner either fact.
            return "macOS has it switched off, so nothing is answering your phone right now. "
                + "Turn Mynah back on in System Settings, under General → Login Items & Extensions."
        case .absent:
            return "Mynah installs a small background helper when the switch above is on. "
                + "It appears in System Settings, under General → Login Items & Extensions."
        case .unknown, .none:
            return "Mynah is checking whether macOS is running it."
        }
    }

    private func appearanceSection(app: AppModel) -> some View {
        @Bindable var app = app
        return SettingsGroup(SettingsGroupTitle.appearance) {
            // Named for what it does rather than for the mechanism. "Tooltips"
            // is the word the owner used and the word every other Mac app uses,
            // so it is what he will look for.
            SettingsRow(
                "Explanations on hover",
                detail: "Hold the pointer over a row and Mynah explains it. Turn this off once "
                    + "you know your way around — nothing is only in a tooltip."
            ) {
                Toggle("", isOn: $app.showsTooltips).labelsHidden().mynahToggle()
            }
            MynahDivider()
            SettingsRow("Text size") {
                Picker("", selection: $app.textSize) {
                    ForEach(MynahTextSize.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .frame(width: 150)
            }
        }
    }

    // MARK: Advanced

    /// Folded away, because none of it is for the owner — it is for whoever they
    /// call when something is wrong.
    ///
    /// Hand-built rather than a `DisclosureGroup`. The stock one brings AppKit's
    /// default content indentation, so these eight rows and their dividers were
    /// pushed right while every other row on the page started at the section's
    /// leading edge — the only indented content in Settings, in the one section
    /// somebody helping over the phone will be reading out. The chevron is the
    /// single button glyph this app permits.
    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isAdvancedOpen.toggle()
            } label: {
                HStack(spacing: s3) {
                    Text(SettingsGroupTitle.advanced)
                        .mynahFont(.eyebrow)
                        .foregroundStyle(Palette.ink.secondary)
                    Image(systemName: "chevron.right")
                        .mynahIcon(.inline)
                        .foregroundStyle(Palette.ink.tertiary)
                        .rotationEffect(.degrees(isAdvancedOpen ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                // The same air `SectionHeader` puts above and below a group
                // heading, so a folded Advanced sits on the page at exactly the
                // rhythm the headings above it set.
                .padding(.top, s6)
                .padding(.bottom, s4)
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .accessibilityLabel(SettingsGroupTitle.advanced)
            .accessibilityValue(isAdvancedOpen ? "Open" : "Closed")

            if isAdvancedOpen { advancedRows }
        }
        .mynahAnimation(Motion.snap, value: isAdvancedOpen)
    }

    private var advancedRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            pathRow("Mynah", value: SettingsModel.appVersion)
            MynahDivider()
            pathRow("Memory", value: model.nodeVersion ?? model.probe?.sage.executablePath ?? placeholder)
            MynahDivider()
            pathRow("Memory folder", value: model.probe?.sage.stateDirectory ?? placeholder)
            MynahDivider()
            pathRow("Speech model", value: model.speech.modelPath ?? "Not found")
            MynahDivider()
            pathRow("Transcriber", value: model.speech.transcriberPath ?? "Not found")
            MynahDivider()
            pathRow("Messaging link", value: model.phone.socketPath.isEmpty ? placeholder : model.phone.socketPath)
            MynahDivider()
            pathRow("Keys", value: KeyStorage.url().deletingLastPathComponent().path)
            MynahDivider()
            pathRow(
                "On-device models",
                value: model.probe.map { report in
                    report.localRuntime.installedModels.isEmpty
                        ? "None installed"
                        : report.localRuntime.installedModels.sorted().joined(separator: ", ")
                } ?? placeholder
            )

            MynahDivider()
            SettingsRow(
                "Copy diagnostics",
                detail: "Puts all of the above on the clipboard, so you can paste it to "
                    + "whoever is helping you."
            ) {
                MynahButton(didCopyDiagnostics ? "Copied" : "Copy", kind: .secondary) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.diagnostics(), forType: .string)
                    didCopyDiagnostics = true
                }
            }
            .mynahAnimation(Motion.fade, value: didCopyDiagnostics)
        }
        .mynahGroupCard()
        .transition(.push(from: .top).combined(with: .opacity))
    }

    // MARK: About

    /// Last on the page, because it is read once.
    ///
    /// Both version numbers are read rather than written down: Mynah's from its
    /// own bundle, SAGE's from the copy vendored inside it. A number typed into
    /// source is a number that survives the release that invalidated it, and an
    /// About panel reporting a version the owner is not running is worse than
    /// one reporting none.
    private var aboutSection: some View {
        SettingsGroup(
            SettingsGroupTitle.about,
            // No promise of a page to visit instead. This repository is private:
            // a link most people would get a 404 from is worse than no link,
            // which is why About carries none either.
            caption: PrivacyClaim.aboutCaption
        ) {
            // The full name here, and only here. In running copy it stays
            // "Mynah" — "Mynah (Sage Voice Bridge) keeps what you tell it" is a
            // sentence nobody wants to read twice. The parenthetical exists to
            // answer "what IS this" once, in the place someone goes to ask.
            SettingsRow(
                "Mynah (Sage Voice Bridge)",
                detail: "A private voice appliance. It answers only your phone."
            ) {
                Text(SettingsModel.appVersion)
                    .mynahFont(.mono)
                    .foregroundStyle(Palette.ink.secondary)
                    .textSelection(.enabled)
            }
            MynahDivider()

            // Directly under the product, which is where a Mac About panel puts
            // a byline and where somebody looking for "who made this" looks
            // The author's byline used to sit here, as a row. It has moved to
            // the foot of the pane — see `colophon` — which is where a Mac app
            // puts a copyright line and where it stops competing with the rows
            // that do something.

            updateRow
            MynahDivider()

            // The explanation moved to the group's caption. It is the longest
            // sentence in Settings and it made this row four lines tall with a
            // switch stranded beside it; under the card it is the same words,
            // available to anyone who wants them, costing the list nothing.
            SettingsRow(
                "Check GitHub for a newer version",
                detail: model.lastCheckedDescription
            ) {
                HStack(spacing: s4) {
                    // Offered even when the daily check is switched off, and
                    // that is deliberate: turning the timer off is a decision
                    // about what Mynah does unprompted, and pressing this is the
                    // owner asking. Refusing to look because the automatic check
                    // is off would be the app deciding it knows better than the
                    // person clicking.
                    //
                    // It is on this screen as well as the privacy page because
                    // this is where somebody comes when they have heard there is
                    // a new version — and "Up to date" with nothing to press is
                    // a screen that cannot be asked again until tomorrow.
                    if model.isCheckingForUpdate {
                        ProgressView().controlSize(.small).tint(Palette.accent.fill)
                    } else {
                        MynahButton("Check now", kind: .secondary) {
                            Task { await model.checkForUpdateNow() }
                        }
                    }
                    Toggle("", isOn: Binding(
                        get: { model.checksForUpdates },
                        set: { model.setChecksForUpdates($0) }
                    ))
                    .labelsHidden()
                    .mynahToggle()
                }
            }
            MynahDivider()

            SettingsRow(
                "SAGE",
                detail: "What Mynah remembers, and the agent layer it thinks with. "
                    + "Open source, Apache 2.0."
            ) {
                HStack(spacing: s4) {
                    // The address, underlined, rather than a button reading
                    // "View". It was already a link and did not look like one —
                    // an owner scanning for somewhere to click found a verb
                    // rather than a destination. No new colour: underlined
                    // `ink.primary` is the affordance, and this app has no link
                    // token because `accent` means "the one live thing" and a
                    // link is not that.
                    Button { open(MynahAbout.sageURL) } label: {
                        Text(MynahAbout.sageURL.host ?? "github.com")
                            .mynahFont(.mono)
                            .foregroundStyle(Palette.ink.primary)
                            .underline()
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .help(MynahAbout.sageURL.absoluteString)
                    .accessibilityLabel("Open the SAGE project page")
                    Text(model.nodeVersion ?? placeholder)
                        .mynahFont(.mono)
                        .foregroundStyle(Palette.ink.secondary)
                        .textSelection(.enabled)
                }
            }
            MynahDivider()

            SettingsRow(
                "Mynah",
                detail: "This app's own source. Open source, Apache 2.0, and built on SAGE."
            ) {
                // Absent until 1.2.0, when the repository became public. A row
                // that looks like a link and delivers a 404 is worse than no
                // row, so it waited for the link to be real.
                Button { open(MynahAbout.projectURL) } label: {
                    Text(MynahAbout.projectURL.host ?? "github.com")
                        .mynahFont(.mono)
                        .foregroundStyle(Palette.ink.primary)
                        .underline()
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help(MynahAbout.projectURL.absoluteString)
                .accessibilityLabel("Open the Mynah project page")
            }
            MynahDivider()

            SettingsRow(
                "Support",
                // Names the place rather than pointing at it. Advanced used to
                // sit above this row and now sits below it, and a sentence whose
                // truth depends on the order of two groups is a sentence that
                // goes stale the next time either moves.
                detail: "One person maintains this. Write to them and say what happened — "
                    + "the diagnostics under Advanced are the thing to paste."
            ) {
                HStack(spacing: s4) {
                    MynahButton(didCopyEmail ? "Copied" : "Copy", kind: .quiet) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(MynahAbout.supportEmail, forType: .string)
                        didCopyEmail = true
                    }
                    // `mailto:` rather than a second copy button: on a Mac this
                    // opens the owner's mail app with the address already in it,
                    // which is the whole errand.
                    MynahButton("Email", kind: .secondary) {
                        guard let url = URL(string: "mailto:\(MynahAbout.supportEmail)") else { return }
                        open(url)
                    }
                }
            }
            .mynahAnimation(Motion.fade, value: didCopyEmail)
            MynahDivider()

            builtOnDisclosure
        }
    }

    /// The version the check named, for the card's title.
    private var offeredVersion: String {
        if case .newer(let version, _)? = model.update { return version }
        return model.installedAndWaiting ?? ""
    }

    /// Where the card sends somebody when the swap could not be done here. The
    /// release's own page when GitHub named one, so they land on the build that
    /// was being offered rather than on a list.
    private var releasesPage: URL {
        if case .newer(_, let page)? = model.update { return page }
        return UpdateCheck.releasesPage
    }

    /// Notice, tell, fetch — and hand the restart to the owner.
    ///
    /// **This row used to end at a link, and the reasoning was half right.** The
    /// argument was that an appliance holding a live Signal connection and, on a
    /// call, an open microphone must not rewrite itself underneath either. True
    /// of the *restart*; not true of the file. Replacing a bundle disturbs
    /// nothing already running out of it, so Mynah now fetches the release,
    /// checks who signed it, and puts it in place while it carries on answering
    /// the phone. The only interruption is the restart, and that is a button.
    ///
    /// The link is still here for every case where the swap will not work —
    /// running from the disk image, a folder this owner cannot write to, GitHub
    /// refusing — because a dead end has to name a door.
    ///
    /// "Could not check" is its own state and looks nothing like "up to date". A
    /// 404 is silence, not agreement, and an owner told they were current on the
    /// strength of one would be told it every single day.
    @ViewBuilder
    private var updateRow: some View {
        if let waiting = model.installedAndWaiting {
            // Ahead of the check, and deliberately: the running copy is still
            // the old version, so `UpdateCheck` goes on reporting a newer one.
            // It is right, and it is not the sentence this owner needs.
            SettingsRow(
                "A newer Mynah",
                detail: "Version \(waiting) is on this Mac and isn't running yet. Mynah keeps "
                    + "answering your phone on the version you have until you restart it."
            ) {
                MynahButton("Restart Mynah", kind: .secondary) { model.restartIntoNewVersion() }
            }
        } else {
            checkedUpdateRow
        }
    }

    @ViewBuilder
    private var checkedUpdateRow: some View {
        switch model.update {
        case .none:
            SettingsRow("A newer Mynah", detail: "Mynah is asking GitHub whether there is one.") {
                ProgressView().controlSize(.small).tint(Palette.accent.fill)
            }

        case .upToDate?:
            SettingsRow(
                "A newer Mynah",
                detail: "There isn't one. This is the newest version GitHub has been given."
            ) {
                StatusPill("Up to date", tone: .good)
            }

        case .newer(let version, _)?:
            SettingsRow(
                "A newer Mynah",
                detail: "Version \(version) has been released. Mynah can fetch it and put it in "
                    + "place from here — it keeps answering your phone until you restart it."
            ) {
                HStack(spacing: s4) {
                    StatusPill(version, tone: .neutral, showsDot: false)
                    MynahButton("Download and install", kind: .secondary) {
                        Task { await model.installUpdate() }
                    }
                }
            }

        // Turned off is a choice, not a failure, so it does not get the pill
        // that means something went wrong.
        case .cannotTell(.turnedOff)?:
            SettingsRow("A newer Mynah", detail: UpdateCheckProblem.turnedOff.spokenDescription) {
                StatusPill("Not checking", tone: .neutral)
            }

        case .cannotTell(let problem)?:
            SettingsRow("A newer Mynah", detail: problem.spokenDescription) {
                StatusPill("Couldn't check", tone: .neutral)
            }
        }
    }

    /// Folded, for the same reason Advanced is: eleven rows of licence names is
    /// a wall in front of the three facts above it. Folded is not hidden — the
    /// list is in the app, one press away, which is what attribution requires.
    private var builtOnDisclosure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isBuiltOnOpen.toggle()
            } label: {
                HStack(spacing: s3) {
                    Text("What Mynah is built on")
                        .mynahFont(.title3)
                        .foregroundStyle(Palette.ink.primary)
                    Image(systemName: "chevron.right")
                        .mynahIcon(.inline)
                        .foregroundStyle(Palette.ink.tertiary)
                        .rotationEffect(.degrees(isBuiltOnOpen ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .padding(.vertical, s4)
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .accessibilityLabel("What Mynah is built on")
            .accessibilityValue(isBuiltOnOpen ? "Open" : "Closed")

            if isBuiltOnOpen {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Other people's work, and what each is licensed under.")
                        .mynahFont(.callout)
                        .foregroundStyle(Palette.ink.secondary)
                        .mynahProse()
                        .padding(.bottom, s4)

                    ForEach(Array(MynahAbout.components.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { MynahDivider() }
                        attributionRow(item)
                    }
                }
                .transition(.push(from: .top).combined(with: .opacity))
            }
        }
        .mynahAnimation(Motion.snap, value: isBuiltOnOpen)
    }

    private func attributionRow(_ item: Attribution) -> some View {
        // A copyleft component is not discharged by being credited: whoever
        // holds this build is entitled to its source, and the offer has to be
        // where they would look for it rather than in a file nobody opens.
        let detail = [item.role, item.sourceOffer].compactMap { $0 }.joined(separator: " ")

        return SettingsRow(item.name, detail: detail) {
            HStack(spacing: s4) {
                // The licence, not a pill. A pill is for state that changes, and
                // eleven coloured chips down one column would read as eleven
                // things needing attention.
                Text(item.licence)
                    .mynahFont(.mono)
                    .foregroundStyle(Palette.ink.secondary)
                    .textSelection(.enabled)
                MynahButton("View", kind: .quiet) { open(item.url) }
            }
        }
    }

    /// Every link in this section goes through here, so none of them can quietly
    /// become an in-app browser later.
    private func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    private var placeholder: String { model.isProbing ? "Looking…" : "Not found" }

    private func pathRow(_ title: String, value: String) -> some View {
        SettingsRow(title) {
            Text(value)
                .mynahFont(.mono)
                .foregroundStyle(Palette.ink.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: 300, alignment: .trailing)
                .help(value)
        }
    }
}

// MARK: - Finishing a deferred step

/// The phone stage's own body, in a sheet.
///
/// `SignalLinkView` was factored out of `SignalLinkStage` for exactly this and
/// nothing presented it, so "Set this up" on an unlinked phone restarted the
/// whole wizard. No progress rail here: the owner is not in a flow, they are
/// finishing one thing.
private struct PhoneLinkSheet: View {
    let onLinked: () -> Void
    let onClose: () -> Void

    @State private var model = SignalLinkModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Link your phone")
                .mynahFont(.title1)
                .foregroundStyle(Palette.ink.primary)
                .accessibilityAddTraits(.isHeader)

            ScrollView {
                SignalLinkView(model: model)
                    .padding(.vertical, s6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)

            ActionRow {
                MynahButton(model.phase.isLinked ? "Done" : "Close", isDefault: true, action: dismiss)
            }
            .padding(.top, s5)
        }
        .padding(s8)
        .frame(width: 620, height: 700)
        .background(Palette.surface.overlay)
        .task { model.refresh() }
        .onDisappear { model.stop() }
        // Escape closes it. A modal with no keyboard way out is a trap, and
        // this one has nothing to confirm.
        .onExitCommand(perform: dismiss)
    }

    /// Deliberately does not fire the moment the link succeeds: the screen's
    /// own "your phone is linked" card is the confirmation, and yanking the
    /// sheet away at that instant reads as a crash rather than a success.
    private func dismiss() {
        let linked = model.phase.isLinked
        model.stop()
        if linked { onLinked() } else { onClose() }
    }
}

/// Pasting a key without walking the whole wizard.
///
/// This is the missing terminal escape from the loop the owner could otherwise
/// not leave: Home said "open Settings and paste the key you were given", and
/// Settings had no field to paste one into anywhere. Same components as the
/// connect stage, no rail.
private struct BrainKeySheet: View {
    let option: BrainSetupOption
    let provider: String
    let instructions: APIKeyOnboarding.Instructions
    /// `true` when a key was accepted and stored.
    let onClose: (Bool) -> Void

    @State private var key = ""
    /// What the provider last said. The offline shape check is derived from the
    /// text instead, so typing never has to round-trip through here.
    @State private var verdict: BrainKeyValidator.Verdict?
    @State private var isChecking = false
    @State private var didAccept = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Paste your \(instructions.providerName) key")
                .mynahFont(.title1)
                .foregroundStyle(Palette.ink.primary)
                .accessibilityAddTraits(.isHeader)
            Text("Mynah keeps it on this Mac and never shows it again.")
                .mynahFont(.body)
                .foregroundStyle(Palette.ink.secondary)
                .mynahProse()
                .padding(.top, s2)

            ScrollView {
                VStack(alignment: .leading, spacing: s6) {
                    MynahCard {
                        VStack(alignment: .leading, spacing: s6) {
                            NumberedStepList(steps: instructions.steps)
                            MynahButton("Get \(BrainSetupPlanner.indefiniteArticle(for: instructions.providerName)) \(instructions.providerName) key", kind: .secondary) {
                                NSWorkspace.shared.open(instructions.keyPageURL)
                            }
                        }
                    }
                    KeyField(
                        label: "\(instructions.providerName) key",
                        text: $key,
                        state: fieldState,
                        onSubmit: check
                    )
                }
                .padding(.vertical, s6)
            }
            .scrollBounceBehavior(.basedOnSize)

            ActionRow(quietTitle: "Cancel", quietAction: { onClose(didAccept) }) {
                MynahButton(
                    didAccept ? "Done" : "Check this key",
                    isEnabled: didAccept || (!isChecking && !normalisedKey.isEmpty),
                    isDefault: true
                ) {
                    if didAccept { onClose(true) } else { check() }
                }
            }
            .padding(.top, s5)
        }
        .padding(s8)
        .frame(width: 620, height: 660)
        .background(Palette.surface.overlay)
        .mynahAnimation(Motion.snap, value: fieldState)
        // Escape is Cancel. A key that verified is already saved, so leaving
        // this way never loses one.
        .onExitCommand { onClose(didAccept) }
    }

    private var normalisedKey: String { APIKeyOnboarding.normalise(key) }

    private var fieldState: KeyFieldState {
        if isChecking { return .checking("Checking this key with \(instructions.providerName)…") }
        if let verdict {
            return verdict.isUsable
                ? .accepted(verdict.spokenDescription)
                : .rejected(verdict.spokenDescription)
        }
        if !normalisedKey.isEmpty,
           let problem = APIKeyOnboarding.shapeProblem(of: normalisedKey, expecting: provider) {
            return .shapeProblem(problem.spokenDescription)
        }
        return .idle(helper: instructions.looksLikeHint)
    }

    private func check() {
        guard !isChecking, !normalisedKey.isEmpty else { return }
        let candidate = normalisedKey
        verdict = nil
        isChecking = true
        Task {
            defer { isChecking = false }
            do {
                let backend = try BrainFactory.makeBackend(for: option, apiKey: candidate)
                let result = await BrainKeyValidator().validate(backend)
                verdict = result
                guard result.isUsable else { return }
                try KeyStorage.save(candidate, forProvider: provider)
                didAccept = true
            } catch {
                // The owner pasted exactly what they were asked for; whatever
                // went wrong here is ours. The detail goes to the log.
                settingsLog.error("key sheet failed: \(String(describing: error))")
                verdict = .unusable("Mynah couldn't save that key. Quit Mynah and open it again.")
            }
        }
    }
}

/// Choosing which model does the thinking, without walking the whole of setup.
///
/// **It verifies rather than accepting.** A model name is a string the provider
/// either serves or does not, and the failure mode of a wrong one is not an
/// error dialog — it is Mynah going quiet the next time the owner asks it
/// something, hours later, with nothing on screen connecting the two. So this
/// does what `recheckKey` does: builds the real backend with the candidate name
/// and asks it a real question. The same machinery that catches a key which has
/// run out of credit catches a model that does not exist.
///
/// **Always a list, never a text field.** It used to have a second mode — a
/// free-text box for API providers — and that mode is gone for good. A model
/// name typed by hand is a typo that becomes an appliance going quiet two
/// screens later.
///
/// What replaced it differs by brain but not in kind: two curated picks for a
/// cloud provider, or whatever this Mac has pulled for a local runtime. Both
/// are short lists somebody can read; neither is a vendor catalogue.
///
/// The verification stays regardless, and matters most for the local case — a
/// model that is installed but will not drive tools fails here rather than
/// mid-answer.
private struct BrainModelSheet: View {
    let option: BrainSetupOption
    /// What the owner may pick between. Never fewer than two: the row that
    /// opens this sheet is hidden below that, so "a sheet you cannot move
    /// within" is unreachable rather than handled.
    let choices: [String]
    /// The catalogue provider, or `nil` for a local runtime. Decides whether
    /// each row gets a tier name over its id.
    let provider: String?
    /// The option to save, or `nil` when the owner backed out.
    let onClose: (BrainSetupOption?) -> Void

    @State private var name: String
    @State private var verdict: BrainKeyValidator.Verdict?
    @State private var isChecking = false

    init(
        option: BrainSetupOption,
        choices: [String],
        provider: String?,
        onClose: @escaping (BrainSetupOption?) -> Void
    ) {
        self.option = option
        self.choices = choices
        self.provider = provider
        self.onClose = onClose
        _name = State(initialValue: option.modelName ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("The model Mynah thinks with")
                .mynahFont(.title1)
                .foregroundStyle(Palette.ink.primary)
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .mynahFont(.body)
                .foregroundStyle(Palette.ink.secondary)
                .mynahProse()
                .padding(.top, s2)

            ScrollView {
                VStack(alignment: .leading, spacing: s5) {
                    list
                    resultLine
                }
                .padding(.vertical, s6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)

            ActionRow(quietTitle: "Cancel", quietAction: { onClose(nil) }) {
                MynahButton(
                    "Use this model",
                    isEnabled: !isChecking && !trimmed.isEmpty && trimmed != option.modelName,
                    isDefault: true,
                    action: check
                )
            }
            .padding(.top, s5)
        }
        .padding(s8)
        .frame(width: 620, height: 560)
        .background(Palette.surface.overlay)
        .mynahAnimation(Motion.snap, value: verdict)
        // Escape is Cancel. Nothing here is saved until it verifies.
        .onExitCommand { onClose(nil) }
    }

    private var subtitle: String {
        let where_ = provider == nil
            ? "These are the models installed on this Mac."
            : "Mynah offers two of your provider's models: one that answers quickly, "
                + "one that thinks harder."
        return where_ + " Mynah asks the one you pick a real question before keeping it, "
            + "so one that can't drive its tools is caught here rather than mid-answer."
    }

    private var list: some View {
        VStack(spacing: s3) {
            ForEach(Array(choices.enumerated()), id: \.element) { _, candidate in
                Button { name = candidate } label: {
                    HStack(alignment: .firstTextBaseline, spacing: s3) {
                        StatusDot(candidate == trimmed ? .good : .neutral)
                        VStack(alignment: .leading, spacing: 2) {
                            // The tier name leads for a cloud provider because
                            // it is the part the owner is actually choosing
                            // between; the id stays underneath because it is
                            // what a support conversation needs. A local model
                            // has no tier and the id *is* the name.
                            if let tier = tierOf(candidate) {
                                Text(tier.ownerFacingName)
                                    .mynahFont(.bodyEmphasis)
                                    .foregroundStyle(Palette.ink.primary)
                                Text(tier.ownerFacingDetail)
                                    .mynahFont(.callout)
                                    .foregroundStyle(Palette.ink.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                // Whether this one can look at a photo, on the
                                // rows where the answer differs. See
                                // `CloudBrainModelCatalog.pictureNote`.
                                if let note = provider.flatMap({
                                    CloudBrainModelCatalog.pictureNote(
                                        forProvider: $0,
                                        tier: tier
                                    )
                                }) {
                                    Text(note)
                                        .mynahFont(.callout)
                                        .foregroundStyle(
                                            note.hasPrefix("Can't")
                                                ? Palette.state.caution
                                                : Palette.state.good
                                        )
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Text(candidate)
                                    .mynahFont(.mono)
                                    .foregroundStyle(Palette.ink.tertiary)
                                    .padding(.top, 2)
                            } else {
                                Text(candidate)
                                    .mynahFont(.mono)
                                    .foregroundStyle(Palette.ink.primary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(s5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // **The picked one is a green card, not a dot.**
                    //
                    // These were two rows in one bordered group separated by a
                    // divider, with a small filled dot as the only difference
                    // between chosen and not: *"make it obvious which is
                    // highlighted - use a green card"*. A 6pt dot carrying the
                    // whole answer to "which am I on" is the same mistake as a
                    // one-word toolbar button carrying "pause what".
                    //
                    // Green is the palette's "this is the good, settled state",
                    // which is what the model you are actually using is.
                    .background(
                        candidate == trimmed ? Palette.state.goodWash : Palette.surface.raised,
                        in: RoundedRectangle.mynah(r.card)
                    )
                    .mynahBorder(
                        r.card,
                        candidate == trimmed ? Palette.state.good.opacity(0.55) : Palette.line.hairline
                    )
                    .contentShape(RoundedRectangle.mynah(r.card))
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
            }
        }
        .mynahAnimation(Motion.snap, value: trimmed)
    }

    /// The tier a candidate belongs to, or `nil` for a local model and for a
    /// name stored by an older build that the catalogue has since moved off.
    private func tierOf(_ candidate: String) -> CloudBrainModelCatalog.Tier? {
        provider.flatMap { CloudBrainModelCatalog.tier(ofModel: candidate, forProvider: $0) }
    }

    @ViewBuilder
    private var resultLine: some View {
        if isChecking {
            HStack(spacing: s3) {
                ProgressView().controlSize(.small).tint(Palette.accent.fill)
                Text("Asking \(trimmed) a question…")
                    .mynahFont(.body)
                    .foregroundStyle(Palette.ink.secondary)
            }
        } else if let verdict {
            Text(verdict.spokenDescription)
                .mynahFont(.body)
                .foregroundStyle(verdict.isUsable ? Palette.state.good : Palette.state.critical)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func check() {
        guard !isChecking, !trimmed.isEmpty else { return }
        var candidate = option
        candidate.modelName = trimmed
        verdict = nil
        isChecking = true
        Task {
            defer { isChecking = false }
            do {
                let backend = try BrainFactory.makeBackend(
                    for: candidate,
                    apiKey: candidate.keyProviderIdentifier.flatMap(KeyStorage.key(forProvider:))
                )
                let result = await BrainKeyValidator().validate(backend)
                verdict = result
                guard result.isUsable else { return }
                onClose(candidate)
            } catch {
                settingsLog.error("model change failed: \(String(describing: error))")
                verdict = .unusable("Mynah couldn't set that model up. Check the name and try again.")
            }
        }
    }
}

private let settingsLog = MynahLog(category: "settings")

// MARK: - Previews

/// A phone link that reports a linked, reachable phone — and, in the second
/// preview, one that can actually be unlinked.
private struct PreviewPhoneLink: PhoneLinking {
    var status: PhoneStatus
    var canUnlink: Bool = false
    /// The partial outcome rather than the clean one, because it is the branch
    /// with words in it and therefore the one a preview should be laying out.
    func unlink() async throws -> String? {
        "This Mac is unlinked and ready for a different phone. It may still be listed on your "
            + "phone under Signal → Settings → Linked Devices — remove \"Mynah\" there when you "
            + "get a moment."
    }
}

/// Builds a throwaway defaults suite, model and `AppModel` in its own
/// initialiser, so the preview shows the real screen driven by real stores
/// rather than a mock of it — and so opening a preview never rewrites the app's
/// settings on this machine.
private struct SettingsPreviewHost: View {
    private let model: SettingsModel
    private let app: AppModel
    private let tab: SettingsTab

    @MainActor
    init(brainRecorded: Bool, phone: PreviewPhoneLink, tab: SettingsTab = .words) {
        self.tab = tab
        let defaults = UserDefaults(suiteName: "mynah.settings.preview.\(UUID().uuidString)") ?? .standard
        defaults.set(true, forKey: "mynah.setupComplete")
        if brainRecorded {
            BrainChoiceStore.record(
                BrainSetupOption(
                    id: .fullyLocal,
                    label: "Fully on this Mac",
                    summary: "Runs here.",
                    requirement: .download,
                    keepsWordsOnDevice: true,
                    availability: .available,
                    tier: .fullyLocal,
                    backendIdentifier: "ollama",
                    modelName: "qwen3.5:4b"
                ),
                defaults: defaults
            )
        }
        // A throwaway preferences file, with the check turned off in it before
        // the screen is built. Opening a design canvas must not rewrite the
        // owner's real preference, and it certainly must not send a request to
        // GitHub from somebody's Xcode.
        let updates = FileManager.default.temporaryDirectory
            .appendingPathComponent("mynah.settings.preview.\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("update-preferences.json", isDirectory: false)
        UpdatePreferences.amend(at: updates) { $0.checksForUpdates = false }

        self.model = SettingsModel(defaults: defaults, updatePreferences: updates, phoneLink: phone)
        self.app = AppModel(defaults: defaults)
    }

    var body: some View {
        HStack(spacing: 0) {
            pane.environment(\.colorScheme, .light)
            pane.environment(\.colorScheme, .dark)
        }
    }

    private var pane: some View {
        SettingsView(model: model, openOn: tab).environment(app)
    }
}

private extension PreviewPhoneLink {
    static let linked = PreviewPhoneLink(
        status: PhoneStatus(
            isReachable: true,
            linkedNumber: SignalSenderAllowlist.redact("+60123456789"),
            socketPath: "/Users/owner/.local/share/signal-cli/daemon.socket"
        )
    )
}

#Preview("Settings — Your words") {
    SettingsPreviewHost(brainRecorded: true, phone: .linked)
        .frame(width: 1440, height: 900)
}

#Preview("Settings — Voice") {
    SettingsPreviewHost(brainRecorded: true, phone: .linked, tab: .voice)
        .frame(width: 1440, height: 900)
}

#Preview("Settings — General") {
    SettingsPreviewHost(brainRecorded: true, phone: .linked, tab: .general)
        .frame(width: 1440, height: 900)
}

#Preview("Settings — About") {
    SettingsPreviewHost(brainRecorded: true, phone: .linked, tab: .about)
        .frame(width: 1440, height: 900)
}

/// The state the card idiom is easiest to get wrong in: no recorded brain, so
/// the group above is a banner with nothing under it.
#Preview("Settings — nothing recorded") {
    SettingsPreviewHost(brainRecorded: false, phone: PreviewPhoneLink(status: .unknown))
        .frame(width: 1440, height: 900)
}
