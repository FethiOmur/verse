@preconcurrency import AVFoundation
import Foundation
import os
import Speech
@testable import VerseSpeech
import XCTest

/// Review H8 (a recognizer failure mid-call), H5 wiring (capture events reach `issues`) and S1 (engines released when `start()` fails).
/// No speech model and no audio hardware: fake engines and in-memory sources.
final class RecoveryTests: XCTestCase {

    final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock()
        private var items_: [T] = []
        var items: [T] { lock.withLockUnchecked { items_ } }
        func add(_ x: T) { lock.withLockUnchecked { items_.append(x) } }
    }

    /// Feeds on its own timeline; says `text` at `sayAt` seconds of fed audio; at `failAt` reports a failure and stops reading
    /// (what NemotronEngine.run does when `process` throws).
    final class FakeEngine: TranscriptionEngine, @unchecked Sendable {
        let lang = "en"
        let engineName: String
        let rate: Double
        let sayAt: Double?, text: String
        let failAt: Double?
        let cancelled = Box<Bool>()
        let rates = Box<Double>()
        private let lock = OSAllocatedUnfairLock()
        private var handler: (@Sendable (String) -> Void)?
        private var task: Task<Void, Never>?

        init(_ name: String, rate: Double = 16000, sayAt: Double? = nil, text: String = "", failAt: Double? = nil) {
            engineName = name; self.rate = rate; self.sayAt = sayAt; self.text = text; self.failAt = failAt
        }
        func setFailureHandler(_ h: @escaping @Sendable (String) -> Void) { lock.withLockUnchecked { handler = h } }
        func prepare() async throws -> AVAudioFormat {
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false)!
        }
        func start(input: AsyncStream<AnalyzerInput>, onResult: @escaping @Sendable (EngineResult) -> Void) async throws {
            let h = lock.withLockUnchecked { handler }
            let (sayAt, failAt, text, rates) = (self.sayAt, self.failAt, self.text, self.rates)
            task = Task.detached {
                var fed = 0.0, said = false
                for await item in input {
                    rates.add(item.buffer.format.sampleRate)
                    fed += Double(item.buffer.frameLength) / item.buffer.format.sampleRate
                    if let s = sayAt, fed >= s, !said { said = true; onResult(EngineResult(text: text, isFinal: true, start: s - 0.2, end: s)) }
                    if let f = failAt, fed >= f { h?("decode failed (test)"); return }
                }
            }
        }
        func finish() async throws { await task?.value }
        func cancel() async { cancelled.add(true); task?.cancel() }
    }

    struct NoFallback: Error {}

    static func buffer(seconds: Double, rate: Double = 16000) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(seconds * rate))!
        b.frameLength = b.frameCapacity
        return b
    }

    /// Feeds `seconds` of audio in 0.1 s buffers, a little slower than the fakes read, then ends the input and flushes.
    private func run(_ engine: RecoveringEngine, seconds: Double) async throws -> [EngineResult] {
        let results = Box<EngineResult>()
        _ = try await engine.prepare()
        let (input, cont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        try await engine.start(input: input) { results.add($0) }
        for _ in 0..<Int(seconds * 10) {
            cont.yield(AnalyzerInput(buffer: Self.buffer(seconds: 0.1)))
            try? await Task.sleep(for: .milliseconds(3))
        }
        cont.finish()
        try await engine.finish()
        return results.items
    }

    /// The local engine dies at 1 s: the Apple-kind fallback takes over from that point, its words land at the right time,
    /// the session hears `speechRecovered`, the failed engine is released.
    func testFailedEngineIsReplacedAndItsTimelineContinues() async throws {
        let primary = FakeEngine("nemotron-fake", sayAt: 0.5, text: "before", failAt: 1.0)
        let fallback = FakeEngine("apple-fake", sayAt: 0.5, text: "after")
        let issues = Box<ListenError>(), statuses = Box<ListenStatus>()
        let e = RecoveringEngine(primary: primary, channel: .remote, makeFallback: { fallback }, report: { issues.add($0) })
        e.attach(channel: .remote, status: { statuses.add($0) })
        let results = try await run(e, seconds: 3)

        XCTAssertEqual(results.map(\.text), ["before", "after"])
        let sw = try XCTUnwrap(statuses.items.first { $0.state == "engine_fallback" })
        let at = try XCTUnwrap(sw.switchAtSec)
        XCTAssertGreaterThanOrEqual(at, 1.0, "the fallback starts where the failed engine stopped, never earlier")
        XCTAssertEqual(results[1].end, at + 0.5, accuracy: 1e-6, "the fallback's results are shifted onto the channel's timeline")
        XCTAssertEqual(sw.from, "nemotron-fake")
        XCTAssertEqual(e.engineName, "apple-fake")
        guard case .speechRecovered(.remote, let why)? = issues.items.first, issues.items.count == 1 else { return XCTFail("\(issues.items)") }
        XCTAssertTrue(why.contains("decode failed"), why)
        XCTAssertEqual(primary.cancelled.items.count, 1, "the failed engine (and its model lease) is released")
        XCTAssertFalse(e.gaveUp)
    }

    /// No fallback can be built: the channel says so (`speechFailed`), the input is drained and `finish()` returns.
    func testNoFallbackReportsSpeechFailed() async throws {
        let primary = FakeEngine("nemotron-fake", failAt: 0.5)
        let issues = Box<ListenError>()
        let e = RecoveringEngine(primary: primary, channel: .me, makeFallback: { throw NoFallback() }, report: { issues.add($0) })
        _ = try await run(e, seconds: 2)
        guard case .speechFailed(.me, _)? = issues.items.first, issues.items.count == 1 else { return XCTFail("\(issues.items)") }
        XCTAssertTrue(e.gaveUp)
        XCTAssertEqual(ListenError.speechFailed(.me, "x").code, "speech_failed")
    }

    /// A fallback that fails too is replaced until `maxRecoveries`, then the channel gives up with one `speechFailed`.
    func testGivesUpAfterMaxRecoveries() async throws {
        let issues = Box<ListenError>()
        let e = RecoveringEngine(primary: FakeEngine("a", failAt: 0.3), channel: .remote, maxRecoveries: 2,
                                 makeFallback: { FakeEngine("b", failAt: 0.3) }, report: { issues.add($0) })
        _ = try await run(e, seconds: 3)
        XCTAssertEqual(issues.items.map(\.code), ["speech_recovered", "speech_recovered", "speech_failed"])
        XCTAssertEqual(e.recoveries, 2)
        XCTAssertTrue(e.gaveUp)
    }

    /// A fallback that wants another format gets converted buffers.
    func testFallbackInAnotherFormatGetsConvertedAudio() async throws {
        let fallback = FakeEngine("apple-48k", rate: 48000)
        let e = RecoveringEngine(primary: FakeEngine("p", failAt: 0.3), channel: .remote, makeFallback: { fallback }, report: { _ in })
        _ = try await run(e, seconds: 1.5)
        XCTAssertFalse(fallback.rates.items.isEmpty)
        XCTAssertEqual(Set(fallback.rates.items), [48000])
    }

    /// A healthy engine is untouched: no issue, its own finish, no fallback built.
    func testHealthyEngineIsPassedThrough() async throws {
        let primary = FakeEngine("ok", sayAt: 0.5, text: "hello")
        let made = Box<Bool>(), issues = Box<ListenError>()
        let e = RecoveringEngine(primary: primary, channel: .remote, makeFallback: { made.add(true); return FakeEngine("x") },
                                 report: { issues.add($0) })
        let results = try await run(e, seconds: 1)
        XCTAssertEqual(results.map(\.text), ["hello"])
        XCTAssertEqual(results.first?.end, 0.5)
        XCTAssertTrue(made.items.isEmpty)
        XCTAssertTrue(issues.items.isEmpty)
    }

    // MARK: SwitchingEngine passes the active engine's failure up

    /// After the switch the local engine's failure goes up; Apple's late error (it was closed on purpose) does not.
    func testSwitchingEngineForwardsTheActiveEnginesFailure() async throws {
        final class FailableApple: TranscriptionEngine, @unchecked Sendable {
            let lang = "en", engineName = "apple-fake"
            var handler: (@Sendable (String) -> Void)?
            func setFailureHandler(_ h: @escaping @Sendable (String) -> Void) { handler = h }
            func prepare() async throws -> AVAudioFormat { AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)! }
            func start(input: AsyncStream<AnalyzerInput>, onResult: @escaping @Sendable (EngineResult) -> Void) async throws {
                Task.detached { for await _ in input {} }
            }
            func finish() async throws {}
            func cancel() async {}
        }
        let apple = FailableApple()
        let local = FakeEngine("local-fake", failAt: 0.5)
        let failures = Box<String>()
        let sw = SwitchingEngine(lang: "en", apple: apple, makeLocal: { local })
        sw.setFailureHandler { failures.add($0) }
        _ = try await sw.prepare()
        try await Task.sleep(for: .milliseconds(50))     // the local "load" lands
        let (input, cont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        try await sw.start(input: input) { _ in }
        for _ in 0..<30 {                                 // silence: the first turn boundary switches at 0.6 s
            cont.yield(AnalyzerInput(buffer: Self.buffer(seconds: 0.1)))
            try? await Task.sleep(for: .milliseconds(3))
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(sw.hasSwitched)
        apple.handler?("late apple error")
        cont.finish()
        try await sw.finish()
        XCTAssertEqual(failures.items, ["decode failed (test)"])
    }

    // MARK: through ListenSession

    final class EventSource: AudioCaptureSource, @unchecked Sendable {
        let inner: MemorySource
        let event: CaptureEvent?
        let failStart: Bool
        private let lock = OSAllocatedUnfairLock()
        private var handler: (@Sendable (CaptureEvent) -> Void)?
        init(seconds: Double, event: CaptureEvent? = nil, failStart: Bool = false) {
            inner = MemorySource(clip: PCMClip(samples: GateDoubleTalkTests.voice(seconds: seconds, seed: 5), sampleRate: GateDoubleTalkTests.sr),
                                 tailSeconds: 0.2, name: "event memory")
            self.event = event
            self.failStart = failStart
        }
        var routeDescription: String { inner.routeDescription }
        func targetIsProducingOutput() -> Bool? { nil }
        func setEventHandler(_ h: @escaping @Sendable (CaptureEvent) -> Void) { lock.withLockUnchecked { handler = h } }
        func start(clock: SessionClock, onChunk: @escaping @Sendable (AudioChunk) -> Void, onEnd: @escaping @Sendable () -> Void) throws {
            if failStart { throw ListenError.micFailed("no input device (test)") }
            try inner.start(clock: clock, onChunk: onChunk, onEnd: onEnd)
            if let event, let h = lock.withLockUnchecked({ handler }) { h(event) }
        }
        func stop() { inner.stop() }
    }

    private func collect(_ s: ListenSession, _ stream: AsyncStream<TranscriptEvent>) async -> ([TranscriptEvent], [ListenError]) {
        var events: [TranscriptEvent] = []
        for await e in stream { events.append(e) }
        await s.waitUntilFinished()
        var issues: [ListenError] = []
        for await i in s.issues { issues.append(i) }
        return (events, issues)
    }

    /// The session's engine fails mid-call: the issue reaches `session.issues` (what VerseRunner turns into an `issue` line for
    /// the overlay) and the Apple-kind engine the session asks for keeps the channel transcribing.
    func testSessionReportsAndRecoversAnEngineFailure() async throws {
        let env = ListenEnvironment(permissions: FixedPermissions(),
                                    makeRemoteSource: { _ in EventSource(seconds: 2) },
                                    makeMicSource: { _ in nil },
                                    makeEngine: { cfg in
                                        cfg.engineKind == .speechTranscriber
                                            ? FakeEngine("apple-fake", sayAt: 0.3, text: "still here")
                                            : FakeEngine("nemotron-fake", failAt: 0.5)
                                    })
        var cfg = ListenConfig(lang: "en", micEnabled: false, source: .live)
        cfg.statusSink = nil
        let s = ListenSession(config: cfg, environment: env)
        let (events, issues) = await collect(s, try await s.start())
        XCTAssertEqual(events.map(\.text), ["still here"])
        XCTAssertEqual(issues.map(\.code), ["speech_recovered"])
        let names = await s.engineNames()
        XCTAssertEqual(names[.remote], "apple-fake")
    }

    /// A capture event from the source reaches `session.issues` with its channel.
    func testCaptureEventsReachTheSessionIssues() async throws {
        let env = ListenEnvironment(permissions: FixedPermissions(),
                                    makeRemoteSource: { _ in EventSource(seconds: 0.5) },
                                    makeMicSource: { _ in EventSource(seconds: 0.5, event: .failed("no input device after AirPods left")) },
                                    makeEngine: { _ in FakeEngine("ok") })
        var cfg = ListenConfig(lang: "en", source: .live)
        cfg.statusSink = nil
        let s = ListenSession(config: cfg, environment: env)
        let (_, issues) = await collect(s, try await s.start())
        XCTAssertEqual(issues.filter { $0.code != "dead_stream" }, [.captureFailed(.me, "no input device after AirPods left")])
    }

    /// Review S1: when a source fails to start, every recognizer the session built is released (the started one included).
    func testFailedStartReleasesEveryEngine() async throws {
        let engines = Box<FakeEngine>()
        let env = ListenEnvironment(permissions: FixedPermissions(),
                                    makeRemoteSource: { _ in EventSource(seconds: 1) },
                                    makeMicSource: { _ in EventSource(seconds: 1, failStart: true) },
                                    makeEngine: { _ in let e = FakeEngine("ok"); engines.add(e); return e })
        var cfg = ListenConfig(lang: "en", source: .live)
        cfg.statusSink = nil
        let s = ListenSession(config: cfg, environment: env)
        do {
            _ = try await s.start()
            XCTFail("start should throw")
        } catch let e as ListenError {
            XCTAssertEqual(e.code, "mic_failed")
        }
        XCTAssertEqual(engines.items.count, 2)
        XCTAssertEqual(engines.items.map { $0.cancelled.items.count }, [1, 1])
    }

    // MARK: too far behind

    /// A recognizer that fell behind and then failed is replaced once: the restart asked for was about the one that is gone.
    func testAFailureAnswersTheRestartThatWasWaitingToo() async throws {
        let fallback = FakeEngine("apple", sayAt: 0.5, text: "after")
        let states = Box<ListenStatus>(), results = Box<EngineResult>()
        let e = RecoveringEngine(primary: FakeEngine("local", failAt: 0.3), channel: .remote, makeFallback: { fallback },
                                 makePrimary: { FakeEngine("local again") }, report: { _ in })
        e.attach(channel: .remote) { states.add($0) }
        _ = try await e.prepare()
        let (input, cont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        try await e.start(input: input) { results.add($0) }
        for _ in 0..<3 { cont.yield(AnalyzerInput(buffer: Self.buffer(seconds: 0.1))) }
        try await Task.sleep(for: .milliseconds(200))       // the failure is known, no buffer has come since
        e.restartAtLivePosition()
        for _ in 0..<10 { cont.yield(AnalyzerInput(buffer: Self.buffer(seconds: 0.1))) }
        cont.finish()
        try await e.finish()
        XCTAssertEqual(states.items.map(\.state), ["engine_fallback"])
        XCTAssertEqual(e.engineName, "apple")
        XCTAssertEqual(results.items.map(\.text), ["after"])
    }

    /// A recognizer that works through its audio only up to `stuckAt` (as one starved by a busy Mac does).
    final class StuckEngine: TranscriptionEngine, @unchecked Sendable {
        let lang = "en"
        let engineName: String
        let stuckAt: Double
        let cancelled = Box<Bool>()
        private let lock = OSAllocatedUnfairLock()
        private var done = 0.0
        private var say: (@Sendable (EngineResult) -> Void)?
        private var task: Task<Void, Never>?
        init(_ name: String, stuckAt: Double) { engineName = name; self.stuckAt = stuckAt }
        var processedSeconds: TimeInterval? { lock.withLockUnchecked { done } }
        /// A result the engine only now gets to.
        func sayLate(_ text: String) {
            lock.withLockUnchecked { say }?(EngineResult(text: text, isFinal: true, start: 0.1, end: 0.4))
        }
        func prepare() async throws -> AVAudioFormat {
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: false)!
        }
        func start(input: AsyncStream<AnalyzerInput>, onResult: @escaping @Sendable (EngineResult) -> Void) async throws {
            lock.withLockUnchecked { say = onResult }
            task = Task.detached { [weak self] in
                for await item in input {
                    guard let self else { return }
                    self.lock.withLockUnchecked {
                        self.done = min(self.stuckAt, self.done + Double(item.buffer.frameLength) / item.buffer.format.sampleRate)
                    }
                }
            }
        }
        func finish() async throws { await task?.value }
        func cancel() async { cancelled.add(true); task?.cancel() }
    }

    /// The channel goes on at the live position: the words of the new engine are at the right time, the audio in between is
    /// named, and what the old one still says about the past is not heard.
    func testARecognizerTooFarBehindStartsAgainAtTheLivePosition() async throws {
        let old = StuckEngine("local", stuckAt: 0.5)
        let fresh = FakeEngine("local again", sayAt: 0.5, text: "here and now")
        let fallback = FakeEngine("apple")
        let states = Box<ListenStatus>(), issues = Box<ListenError>(), results = Box<EngineResult>()
        let e = RecoveringEngine(primary: old, channel: .remote, makeFallback: { fallback }, makePrimary: { fresh }, report: { issues.add($0) })
        e.attach(channel: .remote) { states.add($0) }
        _ = try await e.prepare()
        let (input, cont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        try await e.start(input: input) { results.add($0) }
        func feed(_ n: Int) async {
            for _ in 0..<n {
                cont.yield(AnalyzerInput(buffer: Self.buffer(seconds: 0.1)))
                try? await Task.sleep(for: .milliseconds(3))
            }
        }
        await feed(30)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try XCTUnwrap(e.processedSeconds), 0.5, accuracy: 0.01)
        e.restartAtLivePosition()
        await feed(10)
        old.sayLate("long ago")
        cont.finish()
        try await e.finish()

        XCTAssertEqual(results.items.map(\.text), ["here and now"])
        XCTAssertEqual(try XCTUnwrap(results.items.first).end, 3.5, accuracy: 0.11)
        XCTAssertEqual(old.cancelled.items.count, 1, "its model is given back")
        let s = try XCTUnwrap(states.items.first { $0.state == "engine_restart" })
        XCTAssertEqual(try XCTUnwrap(s.skippedSec), 2.5, accuracy: 0.11)
        XCTAssertEqual(issues.items.map(\.code), ["speech_recovered"])
        XCTAssertEqual(e.recoveries, 0, "not a failure: it uses up none of the replacements for one")
    }

    /// The second time the same kind of engine would only fall behind again: the fallback takes the rest of the call.
    func testTheSecondRestartIsOnTheFallback() async throws {
        let made = Box<String>()
        let e = RecoveringEngine(primary: StuckEngine("local", stuckAt: 0), channel: .remote,
                                 makeFallback: { made.add("fallback"); return StuckEngine("apple", stuckAt: 0) },
                                 makePrimary: { made.add("primary"); return StuckEngine("local", stuckAt: 0) }, report: { _ in })
        _ = try await e.prepare()
        let (input, cont) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        try await e.start(input: input) { _ in }
        for _ in 0..<2 {
            e.restartAtLivePosition()
            cont.yield(AnalyzerInput(buffer: Self.buffer(seconds: 0.1)))
            try await Task.sleep(for: .milliseconds(80))
        }
        XCTAssertEqual(made.items, ["primary", "fallback"])
        XCTAssertEqual(e.engineName, "apple")
        cont.finish()
        try await e.finish()
    }

    /// A channel that stands still says so after 5 s, starts again at the live position after 10 s, and is current again.
    func testASessionSaysItIsBehindAndCatchesUp() async throws {
        let engines = Box<String>(), states = Box<ListenStatus>()
        let clip = PCMClip(samples: [Float](repeating: 0.01, count: 16000 * 14), sampleRate: 16000)
        var cfg = ListenConfig(lang: "en", micEnabled: false, source: .memory(remote: clip, me: nil))
        cfg.clipTailSeconds = 0.1
        cfg.restartWhenBehind = true
        cfg.statusSink = { states.add($0) }
        var env = ListenEnvironment.system
        env.permissions = FixedPermissions()
        env.makeEngine = { _ in
            engines.add("engine")
            return StuckEngine("e\(engines.items.count)", stuckAt: engines.items.count == 1 ? 0.5 : .infinity)
        }
        let s = ListenSession(config: cfg, environment: env)
        for await _ in try await s.start() {}
        XCTAssertEqual(states.items.map(\.state), ["transcription_behind", "engine_restart", "transcription_current"])
        XCTAssertEqual(try XCTUnwrap(states.items.first?.lagSec), 5, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(states.items.dropFirst().first?.skippedSec), 10, accuracy: 1)
        XCTAssertEqual(engines.items.count, 2)
    }

    /// The rule alone, on a made-up clock.
    func testLagWatch() {
        func run(_ lag: (Double) -> Double?, until end: Double) -> [String] {
            var w = LagWatch()
            return stride(from: 0, through: end, by: 0.25).flatMap { t in w.check(lag: lag(t), now: t).map { "\($0)@\(t)" } }
        }
        XCTAssertEqual(run({ _ in 1.2 }, until: 20), [], "the usual delay")
        XCTAssertEqual(run({ $0 < 1.5 ? 6 : 1 }, until: 20), [], "a hiccup")
        XCTAssertEqual(run({ _ in nil }, until: 20), [], "silence")
        XCTAssertEqual(run({ $0 < 5 ? 6 : 1 }, until: 20), ["behind@2.0", "current@5.0"])
        XCTAssertEqual(run({ $0 < 5 ? 6 : nil }, until: 20), ["behind@2.0", "current@9.75"], "no news for a while: not behind any more")
        XCTAssertEqual(run({ _ in 12 }, until: 40), ["behind@2.0", "tooFar@2.0", "tooFar@32.0"])
    }

    /// An engine that does not say how far it is: only a stream of late results counts, not one, and not their absence.
    func testLateResultsCountOnlyWhileTheyKeepComing() {
        func result(at t: Double, lag: Double) -> TranscriptEvent {
            TranscriptEvent(channel: .remote, text: "word", isFinal: false, audioStart: 0, audioEnd: t - lag, emittedAt: t, lang: "en")
        }
        let last = LastResult()
        XCTAssertNil(last.lag(now: 1))
        last.note(result(at: 10, lag: 7))
        XCTAssertEqual(try XCTUnwrap(last.lag(now: 11)), 7, accuracy: 0.001)
        XCTAssertNil(last.lag(now: 12))
        XCTAssertLessThan(LastResult.fresh, LagWatch.hold)
    }
}
