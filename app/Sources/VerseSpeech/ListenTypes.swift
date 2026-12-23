import Foundation
@_exported import VerseAudio

/// One transcript update. Volatile events (`isFinal == false`) replace the earlier volatile text of the same
/// audio range; final events are settled text.
/// Times are session seconds (since `ListenSession.start()`): `audioStart`/`audioEnd` locate the words in the audio,
/// `emittedAt` is when the event left the recognizer.
public struct TranscriptEvent: Sendable, Codable, Equatable {
    public var channel: Channel
    public var text: String
    public var isFinal: Bool
    public var audioStart: TimeInterval
    public var audioEnd: TimeInterval
    public var emittedAt: TimeInterval
    public var lang: String
    /// The engine's mean confidence for a final result, where it reports one.
    public var confidence: Double?
    /// The engine that made the result.
    public var engine: String?
    /// `EngineResult.added`: this completes a final that was already delivered. Only with `ListenConfig.completedFinals`.
    public var added: String?

    public init(channel: Channel, text: String, isFinal: Bool, audioStart: TimeInterval, audioEnd: TimeInterval,
                emittedAt: TimeInterval, lang: String, confidence: Double? = nil, engine: String? = nil, added: String? = nil) {
        self.channel = channel
        self.text = text
        self.isFinal = isFinal
        self.audioStart = audioStart
        self.audioEnd = audioEnd
        self.emittedAt = emittedAt
        self.lang = lang
        self.confidence = confidence
        self.engine = engine
        self.added = added
    }
}

public struct ListenConfig: Sendable {
    public enum Source: Sendable {
        /// Process tap on the meeting app + the default microphone.
        case live
        /// Tests and the replay harness only: the file plays as the remote channel at real-time pace.
        case file(URL)
        /// Tests and the replay harness only: in-memory clips for either channel, played at real-time pace.
        case memory(remote: PCMClip?, me: PCMClip?)
    }

    /// "en", "it" or "tr".
    public var lang: String
    public var remoteBundleIDs: [String]
    public var micEnabled: Bool
    public var source: Source
    /// With a `.file` source: also open the real microphone, so the file is the remote channel and the owner's voice
    /// stays "me" (the app's "Play test file as remote"). Without it a file run is remote-only, as before. The file is
    /// fed straight to the recognizer and not played aloud, so the microphone never hears it.
    public var micWithFile: Bool = false
    /// Room route (anytime calls): the microphone is the only audio and feeds the `.remote` pipeline, so the turn logic
    /// sees one other voice and there is no `.me` channel (and no bleed gate: nothing plays on the Mac to bleed). With a
    /// `.memory` source the `me` clip (else the `remote` one) plays as that microphone. Phase D replaces this with real
    /// separation of the owner's voice from the others.
    public var micAsRemote: Bool = false
    /// Bundle-ID tap first, PID-list tap as the fallback.
    public var tapRoute: TapRoutePreference = .auto
    /// A channel more than `LagWatch.tooFar` seconds behind starts its recognizer again at the live position and skips what it
    /// had not reached (a call: an old answer is worth less than a current one). Off: every word counts, however late (a dictation).
    public var restartWhenBehind: Bool = false
    /// Also deliver a final once more when its last word or its question mark comes late (`TranscriptEvent.added`). Off: for a reader that
    /// takes every final for new words.
    public var completedFinals: Bool = false
    /// Off: voice processing ducks the meeting audio (>= 8 dB even at the minimum level, measured).
    public var voiceProcessing: Bool = false
    /// Silence appended after a file or memory clip so the recognizer settles, as it would in a live call.
    public var clipTailSeconds: TimeInterval = 2.0
    public var bleedGate = BleedGate()
    /// Engine override. Default (nil): `EngineFactory.sessionDefaultKind(for: lang)`, i.e. `.auto` for English
    /// (Nemotron once loaded, Apple until then and as the fallback), the Apple engine for it/tr.
    public var engineKind: EngineKind? = nil
    /// The session's names (glossary terms, name facts, names in the bank: `SessionTerms.vocabulary`), given to the Apple
    /// engines as the analyzer's contextual strings. Measured 2026-11-12 on macOS 26.6: `DictationTranscriber` (the Turkish
    /// engine) uses them ("Holden" -> "Halden", "route optimizer" -> "route optimiser" in English), `SpeechTranscriber` (English
    /// and Italian) ignores them, and Nemotron has no such input; for those the turn engine corrects near misses of the
    /// session's names afterwards (`TermCorrector`).
    public var contextualStrings: [String] = []
    /// Folder with the Nemotron model files (never downloaded; see `NemotronModel`).
    public var nemotronModelDir: URL = NemotronModel.defaultDirectory
    /// Where engine status lines go (`engine_ready`, `engine_switch`, `engine_fallback`). Default: stderr as JSON
    /// lines, the same channel `verse-listen` uses for its own status lines. nil: dropped.
    public var statusSink: (@Sendable (ListenStatus) -> Void)? = ListenStatus.writeToStderr

    public init(lang: String, remoteBundleIDs: [String] = defaultRemoteBundleIDs, micEnabled: Bool = true,
                source: Source = .live) {
        self.lang = lang
        self.remoteBundleIDs = remoteBundleIDs
        self.micEnabled = micEnabled
        self.source = source
    }

    var isLive: Bool { if case .live = source { return true } else { return false } }

    /// The real microphone is in use (a live session, or a file played as the remote channel with the mic kept open):
    /// its permission is checked at start.
    var usesRealMic: Bool { isLive || micWithFile }

    /// The remote channel is a process tap (and so needs the system-audio permission) and not the microphone.
    var remoteIsTap: Bool { isLive && !micAsRemote }
}

/// What a session is built from. `system` is the real thing; tests swap parts (permissions, sources).
public struct ListenEnvironment: Sendable {
    public var permissions: any PermissionChecking
    public var makeRemoteSource: @Sendable (ListenConfig) throws -> (any AudioCaptureSource)?
    public var makeMicSource: @Sendable (ListenConfig) throws -> (any AudioCaptureSource)?
    public var makeEngine: @Sendable (ListenConfig) throws -> any TranscriptionEngine

    public init(permissions: any PermissionChecking,
                makeRemoteSource: @escaping @Sendable (ListenConfig) throws -> (any AudioCaptureSource)?,
                makeMicSource: @escaping @Sendable (ListenConfig) throws -> (any AudioCaptureSource)?,
                makeEngine: @escaping @Sendable (ListenConfig) throws -> any TranscriptionEngine) {
        self.permissions = permissions
        self.makeRemoteSource = makeRemoteSource
        self.makeMicSource = makeMicSource
        self.makeEngine = makeEngine
    }

    public static let system = ListenEnvironment(
        permissions: SystemPermissions(),
        makeRemoteSource: { cfg in
            switch cfg.source {
            case .live:
                if cfg.micAsRemote { return cfg.micEnabled ? MicSource(voiceProcessing: cfg.voiceProcessing) : nil }
                return ProcessTapSource(bundleIDs: cfg.remoteBundleIDs, preference: cfg.tapRoute)
            case .file(let url):
                return MemorySource(clip: try PCMClip.read(url), tailSeconds: cfg.clipTailSeconds, name: "file \(url.lastPathComponent)")
            case .memory(let remote, let me):
                if cfg.micAsRemote { return (me ?? remote).map { MemorySource(clip: $0, tailSeconds: cfg.clipTailSeconds, name: "memory mic as room") } }
                return remote.map { MemorySource(clip: $0, tailSeconds: cfg.clipTailSeconds, name: "memory remote") }
            }
        },
        makeMicSource: { cfg in
            // The room route has no second channel: its one microphone is the remote source above.
            if cfg.micAsRemote { return nil }
            switch cfg.source {
            case .live:
                return cfg.micEnabled ? MicSource(voiceProcessing: cfg.voiceProcessing) : nil
            case .file:
                return cfg.micEnabled && cfg.micWithFile ? MicSource(voiceProcessing: cfg.voiceProcessing) : nil
            case .memory(_, let me):
                return me.map { MemorySource(clip: $0, tailSeconds: cfg.clipTailSeconds, name: "memory mic") }
            }
        },
        makeEngine: { cfg in try EngineFactory.make(config: cfg) })
}
