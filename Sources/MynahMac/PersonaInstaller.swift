import CryptoKit
import SageVoiceCore
import SwiftUI

/// Only the signed executable ships in the app. Weights stay outside the bundle.
enum PersonaAssets {
    static let bytes: Int64 = 18_687_064_064
    static let digest = "ecc91950beaff35d7b3057dfe2b5e5d6a5e0f66bf69228b179b08bd3054619f7"
    static let file = "Gemma-4-31B-Persona-Voice-Q4_K_M.gguf"
    static let revision = "9791d4282fa7ccd5ef5b24818fbcf7b20f8c50e2"
    static let source = "https://huggingface.co/ego-ai/Gemma-4-31B-Persona-Voice-GGUF/resolve/\(revision)/\(file)"
    static let directory = CallPreferences.defaultFileURL().deletingLastPathComponent()
        .appendingPathComponent("Persona", isDirectory: true)
    static let model = directory.appendingPathComponent(file)
    static let partial = directory.appendingPathComponent(file + ".part")
    static let cached = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cache/huggingface/hub/models--ego-ai--Gemma-4-31B-Persona-Voice-GGUF/blobs/\(digest)")
    static var server: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/llama-server") }

    static func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func verify(_ url: URL, expected: String) throws -> Bool {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        while let chunk = try input.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == expected
    }

    static var arguments: [String] {
        ["-m", model.path, "--jinja", "--reasoning", "off", "-ngl", "999", "-fa", "on",
         "-c", "16384", "--alias", PersonaVoice.model, "--host", "127.0.0.1", "--port", "18437"]
    }
}

@MainActor @Observable
final class PersonaInstaller {
    static let shared = PersonaInstaller()
    private(set) var status = ""
    private(set) var busy = false
    private(set) var ready = false
    private var child: Process?
    private var download: Process?
    private var job: Task<Void, Never>?
    private let assets = PersonaAssets.self
    var enoughMemory: Bool { ProcessInfo.processInfo.physicalMemory >= 32 * 1024 * 1024 * 1024 }
    var installed: Bool { assets.size(assets.model) == assets.bytes }
    private var rejectedCache = false
    var hasCache: Bool { !rejectedCache && assets.size(assets.cached) == assets.bytes }

    func start(enableCalls: Bool) {
        guard !busy, enoughMemory else { return }
        busy = true
        ready = false
        job = Task {
            defer { busy = false; download = nil; job = nil }
            do {
                if !(await PersonaVoice.ready()) {
                    try await install()
                    try Task.checkCancellation()
                    try await launch()
                }
                if enableCalls { CallSettingsStore().personaVoice = true }
                ready = true
                ConversationModel.shared.prefillVoiceIfReady()
                status = "Persona Voice is ready."
            } catch {
                status = Task.isCancelled ? "Download paused." : error.localizedDescription
            }
        }
    }

    func pause() {
        job?.cancel()
        if let download, download.isRunning { download.terminate() }
    }

    func stopIfUnused() {
        guard !CallSettingsStore().personaVoice,
              BrainSelectionStore.current()?.modelName != PersonaVoice.model else { return }
        shutdown()
    }

    func shutdown() {
        pause()
        if let child, child.isRunning { child.terminate() }
        ready = false
        status = ""
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func install() async throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: assets.server.path) else {
            throw Failure("The Persona runtime is missing. Reinstall Mynah.")
        }
        if installed { return }
        try fm.createDirectory(at: assets.directory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: assets.model.path) {
            // Only an incomplete copy from a previous, interrupted cache import.
            try fm.removeItem(at: assets.model)
        }
        if hasCache {
            status = "Checking the existing download…"
            let cache = assets.cached
            if try await verified(cache) {
                try Task.checkCancellation()
                let destination = assets.model
                try await Task.detached {
                    let staging = destination.appendingPathExtension("import")
                    defer { try? FileManager.default.removeItem(at: staging) }
                    try? FileManager.default.removeItem(at: staging)
                    try FileManager.default.copyItem(at: cache, to: staging)
                    try FileManager.default.moveItem(at: staging, to: destination)
                }.value
                return
            }
            rejectedCache = true
            throw Failure("Cached copy damaged. Choose Download for calls to get a verified copy (18.7 GB).")
        }
        if assets.size(assets.partial) < assets.bytes {
            let free = try assets.directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            guard Int64(free.volumeAvailableCapacity ?? 0) >= assets.bytes - assets.size(assets.partial) + 4_000_000_000 else {
                throw Failure("Make room for Persona Voice (18.7 GB plus 4 GB free), then retry.")
            }
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            task.arguments = ["-q", "-fLsS", "--proto", "=https", "--retry", "3",
                              "--connect-timeout", "30", "--speed-time", "90", "--speed-limit", "1024",
                              "-C", "-", "-o", assets.partial.path, assets.source]
            download = task
            try task.run()
            while task.isRunning {
                status = "Downloading Persona Voice · \(100 * assets.size(assets.partial) / assets.bytes)%"
                try await Task.sleep(for: .milliseconds(500))
            }
            try Task.checkCancellation()
            guard task.terminationStatus == 0 else { throw Failure("Download interrupted. Retry to resume.") }
        }
        status = "Verifying Persona Voice…"
        guard assets.size(assets.partial) == assets.bytes, try await verified(assets.partial) else {
            try? fm.removeItem(at: assets.partial)
            throw Failure("Download failed verification. Please retry.")
        }
        try Task.checkCancellation()
        try fm.moveItem(at: assets.partial, to: assets.model)
    }

    private func verified(_ url: URL) async throws -> Bool {
        let verification = Task.detached {
            try PersonaAssets.verify(url, expected: PersonaAssets.digest)
        }
        return try await withTaskCancellationHandler {
            try await verification.value
        } onCancel: { verification.cancel() }
    }

    private func launch() async throws {
        status = "Starting Persona Voice…"
        let task = Process()
        task.executableURL = assets.server
        task.arguments = assets.arguments
        task.standardError = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.terminationHandler = { [weak self] process in
            Task { @MainActor in
                guard let self, self.child === process else { return }
                self.child = nil
                self.ready = false
                if !self.busy { self.status = "" }
            }
        }
        try task.run()
        child = task
        var started = false
        defer { if !started && task.isRunning { task.terminate() } }
        for _ in 0..<120 {
            if !task.isRunning { break }
            if await PersonaVoice.ready() {
                try Task.checkCancellation()
                started = true
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw Failure("Persona Voice couldn’t start. Free some memory and try again.")
    }
}

struct PersonaInstallRow: View {
    var usesCloud = false
    var chooseCloud: (() -> Void)? = nil
    private let installer = PersonaInstaller.shared
    var body: some View {
        if installer.enoughMemory {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Call model · Gemma 4 Persona Voice").font(.headline)
                    Text(installer.status.isEmpty
                         ? (installer.installed || installer.hasCache
                            ? "31B · Already downloaded. Start local calls without changing your main model."
                            : "Download 18.7 GB to enable local calls. Your main model stays the same.")
                         : installer.status)
                        .foregroundStyle(.secondary).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if installer.busy {
                    ProgressView().controlSize(.small)
                    if installer.status.hasPrefix("Downloading") {
                        Button("Pause") { installer.pause() }
                    }
                } else if !installer.ready {
                    MynahButton(installer.installed || installer.hasCache ? "Start for calls" : "Download for calls", kind: .secondary) {
                        installer.start(enableCalls: true)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                let compact = ProcessInfo.processInfo.physicalMemory >= LocalBrainModelCatalog.comfortableMemoryBytes
                Text(usesCloud ? "Live calls use your cloud model" : compact ? "Try desktop calls with Qwen" : "Live calls need a cloud model on this Mac")
                    .font(.headline)
                Text(usesCloud
                     ? "Use the phone button beside the chat box. Audio stays on this Mac. Your provider receives the transcript and relevant context. No Persona download needed."
                     : compact
                        ? "Select Qwen as your main model and click the phone beside the chat box for experimental local calls. Signal and WhatsApp calls still need a cloud model on this Mac."
                        : "Qwen handles messages and voice notes. Choosing Cloud sends messages and call transcripts to your provider.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !usesCloud {
                    if let chooseCloud {
                        MynahButton("Choose cloud model", kind: .secondary, action: chooseCloud)
                    } else {
                        Text("After setup, go to Settings → Models → Main model → Change → Cloud.")
                            .font(.callout)
                    }
                }
            }
        }
    }
}
