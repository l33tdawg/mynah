import AVFoundation
import SageVoiceCore
import SwiftUI
import WebKit
#if canImport(KokoroEngine)
import KokoroEngine
#endif

private let desktopLog = MynahLog(category: "voice")

@MainActor @Observable
final class DesktopCall {
    var url: URL?
    var failure: String?
    var phase = CallTurnServer.Activity.listening
    var muted = false
    var destination = ""
    var caption = ""
    private var endpoint: Process?
    private var server: CallTurnServer?
    private var serving: Task<Void, Never>?
    private var folder: URL?
    private var ended = false

    private var finishTranscript: (() -> Void)?
    private var pendingFiles: [URL] = []

    func start(model: ConversationModel, record: WindowConversation) async {
        guard let option = BrainSelectionStore.current(), let (route, agent) = await model.voiceRoute() else {
            failure = "Mynah isn’t connected yet. Check your main model in Settings."
            return
        }
        let prefs = CallSettingsStore()
        let persona = prefs.personaVoice || option.modelName == PersonaVoice.model
        let compactQwen = option.backendIdentifier == "ollama"
            && option.modelName == LocalBrainModelCatalog.preferredModel
            && ProcessInfo.processInfo.physicalMemory >= LocalBrainModelCatalog.comfortableMemoryBytes
        if option.keepsWordsOnDevice && !persona && !compactQwen {
            failure = PersonaInstaller.shared.enoughMemory
                ? "In Settings → Models, start Persona Voice or choose a cloud main model for live calls."
                : "For live calls, go to Settings → Models → Main model → Change → Cloud. Your cloud model will also handle messages."
            return
        }
        destination = persona ? "Persona Voice · On this Mac" : option.label
        do {
            // Reopening the app can start the model and show Home at the same
            // time. Let an already-running launch finish before probing it.
            if persona {
                for _ in 0..<120 {
                    if !PersonaInstaller.shared.busy { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
            }
            try await route.select(persona: persona)
            guard !ended, !Task.isCancelled else { return }
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                failure = "Allow Mynah in System Settings → Privacy & Security → Microphone, then call again."
                return
            }
            let voice = prefs.voice
            let runtime = DesktopVoiceRuntime.shared
            let transcriber = try await runtime.recognizer()
            let synth = await runtime.speaker()
            let loop = await route.current
            guard !ended, !Task.isCancelled else { return }
            let id = record.beginCall()
            finishTranscript = { record.endCall(id) }
            let prior = record.priorMessages
            let dir = URL(fileURLWithPath: "/tmp/mynah-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            folder = dir
            let socket = dir.appendingPathComponent("voice.sock")
            let bridge = CallTurnServer(
                configuration: .init(socketURL: socket, voice: voice, speed: prefs.speed, turnCeilingSeconds: 40),
                transcriber: transcriber, synthesizer: synth,
                answer: { [weak self] words in
                    let history = await record.context(for: words, excludingCurrent: true)
                    let result = try await agent.answer(transcript: words, history: history, voice: loop)
                    try Task.checkCancellation()
                    await self?.stage(result, record: record, call: id)
                    return result.reply
                },
                log: { line in
                    // Only stage timings, never transcripts, tool arguments or model output.
                    if line.hasSuffix("filler(s)") || line.hasPrefix("[call] accepted ") {
                        desktopLog.info(line)
                    } else if line.hasPrefix("[call] could not recognise") {
                        desktopLog.error("Recognition failed")
                    }
                })
            server = bridge
            await bridge.onRecognition { [weak self] words in
                Task { @MainActor in
                    self?.caption = words.map { "You said: \($0)" } ?? "I missed that. Please say it again."
                }
            }
            await bridge.onActivity { [weak self] activity in
                desktopLog.info(activity.rawValue)
                Task { @MainActor in self?.phase = activity }
            }
            guard !ended, !Task.isCancelled else { return }
            serving = Task { [weak self] in
                do { try await bridge.run() }
                catch { self?.fail("Mynah couldn’t start the call. Try again.") }
            }
            await bridge.prepareDesktop(await runtime.takeGreeting(), prior: prior) { [weak self] line in
                // Preserve the server's order even when a reply is interrupted.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.ended else { return }
                    record.accept(line, call: id, files: line.speaker == .appliance ? self.pendingFiles : [])
                    self.pendingFiles = []
                }
            }
            for _ in 0..<100 {
                if FileManager.default.fileExists(atPath: socket.path) { break }
                try await Task.sleep(for: .milliseconds(30))
            }
            guard !ended, !Task.isCancelled else { return }
            guard FileManager.default.fileExists(atPath: socket.path) else {
                fail("The voice engine didn’t start."); return
            }
            let process = Process()
            process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/sage-voice-webrtc")
            let token = CallInvitation.token()
            process.arguments = ["-desktop", "-token", token, "-appliance", socket.path]
            let portPipe = Pipe()
            process.standardOutput = portPipe
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] _ in
                Task { @MainActor in self?.fail("The call disconnected. Try again.") }
            }
            try process.run()
            endpoint = process
            let data = await Task.detached { portPipe.fileHandleForReading.availableData }.value
            guard !ended, !Task.isCancelled else { return }
            guard let port = UInt16(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
                fail("Mynah couldn’t open the audio connection."); return
            }
            url = URL(string: "http://127.0.0.1:\(port)/\(token)")
        } catch CallModelRoute.Failure.unavailable {
            failure = "Persona Voice isn’t ready. Start it in Settings → Models."
        } catch {
            fail("Mynah couldn’t start voice mode. Check speech recognition in Settings.")
        }
    }

    func fail(_ message: String) {
        guard !ended else { return }
        failure = message
        stop()
    }

    private func stage(_ result: TurnResult, record: WindowConversation, call: UUID) {
        guard !ended, !Task.isCancelled else { return }
        pendingFiles = result.files
        for reply in result.agentReplies {
            record.accept(.init(speaker: .appliance, text: reply), call: call)
        }
    }

    func stop() {
        guard !ended else { return }
        ended = true
        finishTranscript?()
        finishTranscript = nil
        url = nil
        if let endpoint, endpoint.isRunning {
            endpoint.terminate()
            Task { await DesktopVoiceRuntime.shared.primeVoice() }
        }
        serving?.cancel()
        Task { [server, folder, serving] in
            await server?.stop()
            await serving?.value
            if let folder { try? FileManager.default.removeItem(at: folder) }
        }
    }
}

struct VoiceModeView: View {
    let model: ConversationModel
    let record: WindowConversation
    let settings: (() -> Void)?
    let close: () -> Void
    @State private var call = DesktopCall()
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 12) {
            Text("Voice mode").mynahFont(.title2)
            Text(call.destination).foregroundStyle(.secondary)
            Group {
                if let failure = call.failure {
                    VStack(spacing: 18) {
                        Text(failure).multilineTextAlignment(.center).frame(maxWidth: 350)
                        if let settings {
                            Button("Open Settings") { finish(); settings() }
                        }
                    }
                } else if let url = call.url {
                    VoiceCanvas(url: url, call: call)
                } else {
                    ProgressView("Preparing voice…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if call.url != nil {
                Text(verbatim: call.caption)
                    .lineLimit(2).multilineTextAlignment(.center)
                    .frame(maxWidth: 520, minHeight: 40)
                    .padding(.horizontal)
            }
            HStack(spacing: 24) {
                if call.url != nil {
                    Button { call.muted.toggle() } label: {
                        Image(systemName: call.muted ? "mic.slash.fill" : "mic.fill")
                            .frame(width: 52, height: 52)
                            .background(.secondary.opacity(0.15), in: Circle())
                    }
                    .accessibilityLabel(call.muted ? "Unmute" : "Mute")
                    .help(call.muted ? "Unmute" : "Mute")
                }
                Button(action: finish) {
                    Image(systemName: "phone.down.fill").foregroundStyle(.white)
                        .frame(width: 52, height: 52).background(Color.red, in: Circle())
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("End call").help("End call")
            }
            .font(.title2).buttonStyle(.plain)
        }
        .padding(.vertical, 20)
        .task { await call.start(model: model, record: record) }
        .onDisappear { call.stop(); close() }
        .onChange(of: app.isPaused) { _, paused in if paused { finish() } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if let window = event.object as? NSWindow, window.identifier?.rawValue.contains(MynahWindowID.main) == true || window.isMainWindow {
                finish()
            }
        }
    }

    private func finish() { call.stop(); close() }
}

private struct VoiceCanvas: NSViewRepresentable {
    let url: URL
    let call: DesktopCall
    func makeCoordinator() -> Coordinator { Coordinator(url: url, call: call) }
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "ended")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        let phase = call.phase.rawValue
        let muted = call.muted
        if context.coordinator.loaded {
            view.evaluateJavaScript("window.setPhase('\(phase)'); window.setMuted(\(muted))")
        }
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "ended")
        view.setMicrophoneCaptureState(.none)
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }

    @MainActor final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
        let url: URL
        let call: DesktopCall
        var loaded = false
        init(url: URL, call: DesktopCall) { self.url = url; self.call = call }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url == url && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            let local = frame.isMainFrame && webView.url == url && origin.host == "127.0.0.1"
                && origin.port == url.port && origin.protocol == "http"
            decisionHandler(local && type == .microphone ? .grant : .deny)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            webView.evaluateJavaScript("window.setPhase('\(call.phase.rawValue)'); window.setMuted(\(call.muted))")
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            call.fail("Mynah couldn’t open voice mode. Try calling again.")
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            call.fail("The audio connection closed.")
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            call.fail("The call ended. Return to chat to start another.")
        }
    }
}


/// Process lifetime, not window lifetime. A call arriving while the model loads
/// joins the same task. It never waits for the silent recognition probe.
actor DesktopVoiceRuntime {
    static let shared = DesktopVoiceRuntime()
    private var recognition: Task<CascadingAudioFileTranscriber, Error>?
    private var synthesis: Task<any SpeechSynthesizing, Never>?
    private var greeting: CallTurnServer.Greeting?
    private var rendering = false

    func recognizer() async throws -> CascadingAudioFileTranscriber {
        if let recognition { return try await recognition.value }
        let load = Task {
            let engine = try await LocalASRRuntime.shared.prepare()
            Task(priority: .utility) { await CallTurnServer.warmRecognition(engine) }
            return engine
        }
        recognition = load
        do { return try await load.value }
        catch { recognition = nil; throw error }
    }

    func speaker() async -> any SpeechSynthesizing {
        if let synthesis { return await synthesis.value }
        let load = Task.detached { () -> any SpeechSynthesizing in
            #if canImport(KokoroEngine)
            if let native = KokoroSpeechSynthesizer.ifReady() { return native }
            #endif
            var fallback = SystemSpeechSynthesizer()
            fallback.sampleRate = 48000
            return fallback
        }
        synthesis = load
        let result = await load.value
        // Never pin the fallback across a first-run voice download.
        if result is SystemSpeechSynthesizer { synthesis = nil }
        return result
    }

    func primeVoice() async {
        guard !rendering, greeting == nil else { return }
        rendering = true
        defer { rendering = false }
        let prefs = CallSettingsStore()
        let engine = await speaker()
        guard !(engine is SystemSpeechSynthesizer) else { return }
        greeting = try? await CallTurnServer.renderGreeting(with: engine, voice: prefs.voice, speed: prefs.speed)
    }

    func takeGreeting() -> CallTurnServer.Greeting? {
        defer { greeting = nil }
        return greeting
    }
}
