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

    public init(main: BrainBackend, mcp: ToolProviding) {
        var callConfiguration = ToolLoop.Configuration.forStyle(.spoken)
        callConfiguration.allowedToolNames = BrainPrompts.callToolAllowlist
        func spoken(_ backend: BrainBackend) -> ToolLoop {
            let loop = ToolLoop(backend: backend, mcp: mcp, configuration: callConfiguration)
            loop.setSystemPrompt(BrainPrompts.onACall(base: loop.basePrompt))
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
