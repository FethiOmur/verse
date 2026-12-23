@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os
import Speech
import VerseAudio

/// One recognizer result. Times are seconds from the first sample fed to the engine.
public struct EngineResult: Sendable {
    public var text: String
    public var isFinal: Bool
    public var start: TimeInterval
    public var end: TimeInterval
    /// Mean per-word confidence (0...1) where the engine reports one (the Apple engines do); nil otherwise.
    public var confidence: Double?
    /// Set when this is the final of the same range once more, completed: what was added to its end ("?", or the rest of a word that had
    /// been cut). It is no new speech.
    public var added: String?

    public init(text: String, isFinal: Bool, start: TimeInterval, end: TimeInterval, confidence: Double? = nil, added: String? = nil) {
        self.text = text
        self.isFinal = isFinal
        self.start = start
        self.end = end
        self.confidence = confidence
        self.added = added
    }
}

/// A streaming speech recognizer. One instance per channel and session.
public protocol TranscriptionEngine: AnyObject, Sendable {
    var lang: String { get }
    var engineName: String { get }
    /// Loads (and if needed installs) the model and returns the audio format to feed.
    func prepare() async throws -> AVAudioFormat
    /// Starts analysis of `input`; results are delivered to `onResult` as they arrive.
    func start(input: AsyncStream<AnalyzerInput>, onResult: @escaping @Sendable (EngineResult) -> Void) async throws
    /// Call after finishing the input stream: flushes the last results and waits for them.
    func finish() async throws
    /// Stops at once, dropping pending results.
    func cancel() async
    /// Audio seconds (from the first sample fed) the engine is done with; nil when it does not say. The Apple engines cannot: the
    /// analyzer's volatile range ends at the audio it was given, also while its results are still far behind (measured).
    var processedSeconds: TimeInterval? { get }
    /// Called once by the session before `prepare()`: where this engine reports status lines (`ListenStatus`)
    /// for the given channel. Engines with nothing to report ignore it.
    func attach(channel: Channel, status: @escaping @Sendable (ListenStatus) -> Void)
    /// Called by the owner before `start()`: where the engine reports that it stopped producing results because of an error
    /// while its input was still running (review H8). Not called for errors during `finish()`/`cancel()`. Engines that cannot
    /// fail that way ignore it.
    func setFailureHandler(_ handler: @escaping @Sendable (String) -> Void)
}

public extension TranscriptionEngine {
    func attach(channel: Channel, status: @escaping @Sendable (ListenStatus) -> Void) {}
    func setFailureHandler(_ handler: @escaping @Sendable (String) -> Void) {}
    var processedSeconds: TimeInterval? { nil }
}

public enum EngineKind: String, Sendable, Codable {
    /// `SpeechTranscriber` with `.fastResults` (en, it).
    case speechTranscriber
    /// `DictationTranscriber` with `.frequentFinalization` (tr; SpeechTranscriber has no tr_TR on this Mac).
    case dictationTranscriber
    /// Slot for a later WhisperKit engine (not on disk; see bench/whisper/RESULTS_whisper.md).
    case whisperKit
    /// NVIDIA Nemotron Speech Streaming 0.6B (CoreML, FluidAudio), English only. Fails if the model folder is
    /// missing. Prefer `.auto`, which falls back to Apple.
    case nemotron
    /// English: Apple `SpeechTranscriber` right away, Nemotron once its model is loaded, per channel at the next
    /// turn boundary; plain Apple if the model folder does not exist or fails to load. Other languages: the
    /// `defaultKind` engine.
    case auto
}

public enum EngineFactory {
    public static func locale(for lang: String) -> Locale {
        switch lang {
        case "en": return Locale(identifier: "en_US")
        case "it": return Locale(identifier: "it_IT")
        case "tr": return Locale(identifier: "tr_TR")
        default: return Locale(identifier: lang)
        }
    }

    /// Apple routing (plan P1-3): en/it -> SpeechTranscriber+fastResults, tr -> DictationTranscriber+frequentFinalization.
    /// This is the Apple engine used for each language, also as the fallback of `.auto`.
    public static func defaultKind(for lang: String) -> EngineKind {
        lang == "tr" ? .dictationTranscriber : .speechTranscriber
    }

    /// What a session uses when `ListenConfig.engineKind` is nil: `.auto` for English, `defaultKind` otherwise.
    public static func sessionDefaultKind(for lang: String) -> EngineKind {
        lang == "en" ? .auto : defaultKind(for: lang)
    }

    public static func make(lang: String, kind: EngineKind? = nil,
                            nemotronModelDir: URL = NemotronModel.defaultDirectory,
                            contextualStrings: [String] = []) throws -> TranscriptionEngine {
        switch kind ?? sessionDefaultKind(for: lang) {
        case .speechTranscriber: return AppleSpeechEngine(lang: lang, kind: .speech, contextualStrings: contextualStrings)
        case .dictationTranscriber: return AppleSpeechEngine(lang: lang, kind: .dictation, contextualStrings: contextualStrings)
        case .whisperKit: throw ListenError.speechUnavailable(lang: lang, reason: "WhisperKit engine not built yet (model not on disk)")
        case .nemotron:
            guard lang == "en" else {
                throw ListenError.speechUnavailable(lang: lang, reason: "the Nemotron model is English only")
            }
            if let reason = NemotronEngine.unavailableReason(nemotronModelDir) {
                throw ListenError.speechUnavailable(lang: lang, reason: reason)
            }
            return NemotronEngine(modelDir: nemotronModelDir)
        case .auto:
            let apple = AppleSpeechEngine(lang: lang, kind: defaultKind(for: lang) == .dictationTranscriber ? .dictation : .speech,
                                          contextualStrings: contextualStrings)
            guard lang == "en" else { return apple }
            return SwitchingEngine.auto(lang: lang, apple: apple, modelDir: nemotronModelDir)
        }
    }

    public static func make(config: ListenConfig) throws -> TranscriptionEngine {
        try make(lang: config.lang, kind: config.engineKind, nemotronModelDir: config.nemotronModelDir,
                 contextualStrings: config.contextualStrings)
    }
}

/// SpeechAnalyzer with one module (SpeechTranscriber or DictationTranscriber), configured as measured in P0-B.
final class AppleSpeechEngine: TranscriptionEngine, @unchecked Sendable {
    enum Kind { case speech, dictation }

    let lang: String
    let kind: Kind
    /// Given to the analyzer as `AnalysisContext.contextualStrings[.general]` (see `ListenConfig.contextualStrings`).
    let contextualStrings: [String]
    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Error>?
    private var startResults: ((@escaping @Sendable (EngineResult) -> Void, @escaping @Sendable (Error) -> Void) -> Task<Void, Error>)?
    private let failureLock = OSAllocatedUnfairLock()
    private var failureHandler: (@Sendable (String) -> Void)?
    /// `finish()` or `cancel()` was called: a results error from here on is part of the shutdown, not a mid-call failure.
    private var ending = false

    func setFailureHandler(_ handler: @escaping @Sendable (String) -> Void) {
        failureLock.withLockUnchecked { failureHandler = handler }
    }

    private func resultsFailed(_ error: Error) {
        let h = failureLock.withLockUnchecked { ending ? nil : failureHandler }
        h?("\(engineName) results failed: \(error)")
    }

    init(lang: String, kind: Kind, contextualStrings: [String] = []) {
        self.lang = lang
        self.kind = kind
        self.contextualStrings = contextualStrings
    }

    /// The analysis context this engine sets before it starts: nil without contextual strings (the analyzer's default).
    static func context(for strings: [String]) -> AnalysisContext? {
        let s = strings.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !s.isEmpty else { return nil }
        let ctx = AnalysisContext()
        ctx.contextualStrings[.general] = s
        return ctx
    }

    var engineName: String {
        kind == .speech ? "SpeechTranscriber+fastResults" : "DictationTranscriber+frequentFinalization"
    }

    func prepare() async throws -> AVAudioFormat {
        let locale = EngineFactory.locale(for: lang)
        let module: any SpeechModule
        switch kind {
        case .speech:
            let supported = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
            guard supported.contains(locale.identifier(.bcp47)) else {
                throw ListenError.speechUnavailable(lang: lang, reason: "SpeechTranscriber does not support \(locale.identifier)")
            }
            let m = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                      reportingOptions: [.volatileResults, .fastResults],
                                      attributeOptions: [.audioTimeRange, .transcriptionConfidence])
            module = m
            startResults = { onResult, onError in
                Task {
                    do { for try await r in m.results { onResult(Self.map(r.text, r.range, r.isFinal)) } } catch {
                        if !Task.isCancelled { onError(error) }
                        throw error
                    }
                }
            }
        case .dictation:
            let supported = await DictationTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
            guard supported.contains(locale.identifier(.bcp47)) else {
                throw ListenError.speechUnavailable(lang: lang, reason: "DictationTranscriber does not support \(locale.identifier)")
            }
            let m = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                         reportingOptions: [.volatileResults, .frequentFinalization],
                                         attributeOptions: [.audioTimeRange, .transcriptionConfidence])
            module = m
            startResults = { onResult, onError in
                Task {
                    do { for try await r in m.results { onResult(Self.map(r.text, r.range, r.isFinal)) } } catch {
                        if !Task.isCancelled { onError(error) }
                        throw error
                    }
                }
            }
        }
        // Installs the model if it is missing (a background download, no UI). en_US, it_IT and the tr_TR
        // dictation model are already installed on the owner's Mac (P0-B).
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw ListenError.speechUnavailable(lang: lang, reason: "bestAvailableAudioFormat returned nil")
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        // Vocabulary: a failure here must not cost the call its transcript, so it is dropped (the text is the same as without).
        if let ctx = Self.context(for: contextualStrings) { try? await analyzer.setContext(ctx) }
        try await analyzer.prepareToAnalyze(in: format)
        self.analyzer = analyzer
        return format
    }

    private static func map(_ text: AttributedString, _ range: CMTimeRange, _ isFinal: Bool) -> EngineResult {
        var sum = 0.0, n = 0
        for run in text.runs {
            if let c = run[AttributeScopes.SpeechAttributes.ConfidenceAttribute.self] { sum += c; n += 1 }
        }
        return EngineResult(text: String(text.characters), isFinal: isFinal,
                            start: range.start.seconds.isFinite ? range.start.seconds : 0,
                            end: range.end.seconds.isFinite ? range.end.seconds : 0,
                            confidence: n > 0 ? sum / Double(n) : nil)
    }

    func start(input: AsyncStream<AnalyzerInput>, onResult: @escaping @Sendable (EngineResult) -> Void) async throws {
        guard let analyzer, let startResults else {
            throw ListenError.speechUnavailable(lang: lang, reason: "engine not prepared")
        }
        resultsTask = startResults(onResult, { [weak self] e in self?.resultsFailed(e) })
        try await analyzer.start(inputSequence: input)
    }

    func finish() async throws {
        failureLock.withLockUnchecked { ending = true }
        try await analyzer?.finalizeAndFinishThroughEndOfInput()
        _ = try await resultsTask?.value
    }

    func cancel() async {
        failureLock.withLockUnchecked { ending = true }
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
    }
}
