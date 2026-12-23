import Foundation
import VerseAudio
@testable import VerseUI
import XCTest

/// The Groq Whisper engine: the request (multipart body, headers), the prompt, the in-memory audio (16 kHz conversion, WAV,
/// duration cap), every fallback to the on-device text, cancel during the upload, the engine choice, and the Apple path left
/// as it was. No network: the client is stubbed (an injected `GroqTranscribing`, or `URLProtocol` for the URLSession client),
/// and no test reads the Keychain.
extension DictationTests {

    /// A key-shaped string that is obviously not a real key.
    nonisolated static let groqTestKey = "gsk_TEST_ONLY_not_a_real_key_0123456789"

    final class StubGroqClient: GroqTranscribing, @unchecked Sendable {
        enum Reply { case text(String), fail(GroqTranscriptionError), hang }
        private let lock = NSLock()
        /// One reply per request in order; the last one repeats.
        private let replies: [Reply]
        private var requests_: [GroqTranscriptionRequest] = []
        private var keys_: [String] = []
        private var timeouts_: [TimeInterval] = []
        private var sawCancel_ = false
        /// Runs before every answer (it takes a while).
        private let delay: (@Sendable () async throws -> Void)?
        init(_ reply: Reply) { self.replies = [reply]; delay = nil }
        init(replies: [Reply], delay: (@Sendable () async throws -> Void)? = nil) { self.replies = replies; self.delay = delay }
        var requests: [GroqTranscriptionRequest] { lock.withLock { requests_ } }
        var keys: [String] { lock.withLock { keys_ } }
        var timeouts: [TimeInterval] { lock.withLock { timeouts_ } }
        var sawCancel: Bool { lock.withLock { sawCancel_ } }
        func transcribe(_ request: GroqTranscriptionRequest, apiKey: String, timeout: TimeInterval) async throws -> String {
            let reply: Reply = lock.withLock {
                requests_.append(request)
                keys_.append(apiKey)
                timeouts_.append(timeout)
                return replies[min(requests_.count, replies.count) - 1]
            }
            try await delay?()
            switch reply {
            case .text(let s): return s
            case .fail(let e): throw e
            case .hang:
                do { try await Task.sleep(for: .seconds(3600)) } catch {
                    lock.withLock { sawCancel_ = true }
                    throw CancellationError()
                }
                return ""
            }
        }
    }

    /// Time that passes only when a test says so: `sleep` returns once `advance` has reached its end.
    final class HeldTime: @unchecked Sendable {
        private let lock = NSLock()
        private var now_: TimeInterval = 0
        private var reads_ = 0
        private var sleepers: [UUID: (until: TimeInterval, wake: CheckedContinuation<Void, any Error>)] = [:]
        var now: TimeInterval { lock.withLock { reads_ += 1; return now_ } }
        /// How often `now` was read since the last `advance`: the code under test has seen the new time.
        var reads: Int { lock.withLock { reads_ } }
        /// How long each sleep still has to go, shortest first, in milliseconds.
        var pending: [Int] { lock.withLock { sleepers.values.map { Int((($0.until - now_) * 1000).rounded()) }.sorted() } }

        func sleep(_ d: Duration) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                    lock.withLock {
                        if Task.isCancelled { c.resume(throwing: CancellationError()) } else { sleepers[id] = (now_ + d / .seconds(1), c) }
                    }
                }
            } onCancel: {
                lock.withLock { sleepers.removeValue(forKey: id)?.wake.resume(throwing: CancellationError()) }
            }
        }

        func advance(ms: Int) {
            lock.withLock {
                now_ += Double(ms) / 1000
                reads_ = 0
                for (id, s) in sleepers where s.until <= now_ + 1e-6 {
                    sleepers[id] = nil
                    s.wake.resume()
                }
            }
        }
    }

    private func groqWait(_ what: String, _ cond: () -> Bool) async {
        for _ in 0..<20_000 {
            if cond() { return }
            await Task.yield()
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// One second of a quiet tone at 16 kHz.
    private func oneSecond(_ rec: DictationAudioRecorder, seconds: Double = 1) {
        rec.record([Float](repeating: 0.1, count: Int(16_000 * seconds)), sampleRate: 16_000)
    }

    private struct GroqRig {
        let transcriber: GroqDictationTranscriber
        let inner: FakeTranscriber
        let audio: DictationAudioRecorder
        let client: StubGroqClient
        let logs: Box<[String]>
    }

    private func groqRig(_ reply: StubGroqClient.Reply, apple: String = "cloud kod", key: String? = DictationTests.groqTestKey,
                         seconds: Double = 1, maxSeconds: TimeInterval = DictationAudioRecorder.maxSeconds,
                         sleep: GroqDictationTranscriber.Sleep? = nil, replies: [StubGroqClient.Reply]? = nil,
                         samples: [Float]? = nil) -> GroqRig {
        let inner = FakeTranscriber()
        inner.finishText = apple
        let audio = DictationAudioRecorder(maxSeconds: maxSeconds)
        if let samples { audio.record(samples, sampleRate: 16_000) } else if seconds > 0 { oneSecond(audio, seconds: seconds) }
        let client = replies.map { StubGroqClient(replies: $0) } ?? StubGroqClient(reply)
        let logs = Box<[String]>([])
        let t = GroqDictationTranscriber(inner: inner, audio: audio, apiKey: { key }, client: client,
                                         sleep: sleep ?? { try await Task.sleep(for: $0) }, inputDevice: { "Test Mic" },
                                         log: { logs.value.append($0) })
        return GroqRig(transcriber: t, inner: inner, audio: audio, client: client, logs: logs)
    }

    private func run(_ g: GroqRig, lang: String = "tr", vocabulary: [String] = ["Claude Code"]) async throws -> String {
        try await g.transcriber.begin(lang: lang, vocabulary: vocabulary, onFailure: { _ in })
        return try await g.transcriber.finish(onCaptureClosed: {})
    }

    private func assertNoSecretsOrText(_ logs: [String], texts: [String], file: StaticString = #filePath, line: UInt = #line) {
        for l in logs {
            XCTAssertFalse(l.contains(Self.groqTestKey), "key in log: \(l)", file: file, line: line)
            for t in texts where !t.isEmpty {
                XCTAssertFalse(l.contains(t), "transcript in log: \(l)", file: file, line: line)
            }
        }
    }

    // MARK: request

    func testGroqMultipartBodyAndHeaders() throws {
        let audio = DictationWAV.encode([1, -1, 300])
        let r = GroqTranscriptionRequest(audio: audio, language: "tr", prompt: "Claude Code, Groq.", model: "whisper-large-v3")
        let req = GroqMultipart.urlRequest(r, apiKey: Self.groqTestKey, boundary: "B0UNDARY", timeout: 8)
        XCTAssertEqual(req.url?.absoluteString, "https://api.groq.com/openai/v1/audio/transcriptions")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer \(Self.groqTestKey)")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=B0UNDARY")
        XCTAssertEqual(req.timeoutInterval, 8)
        let body = try XCTUnwrap(req.httpBody)
        let expectedHead = """
        --B0UNDARY\r\nContent-Disposition: form-data; name="model"\r\n\r\nwhisper-large-v3\r\n\
        --B0UNDARY\r\nContent-Disposition: form-data; name="language"\r\n\r\ntr\r\n\
        --B0UNDARY\r\nContent-Disposition: form-data; name="prompt"\r\n\r\nClaude Code, Groq.\r\n\
        --B0UNDARY\r\nContent-Disposition: form-data; name="temperature"\r\n\r\n0\r\n\
        --B0UNDARY\r\nContent-Disposition: form-data; name="response_format"\r\n\r\njson\r\n\
        --B0UNDARY\r\nContent-Disposition: form-data; name="file"; filename="dictation.wav"\r\nContent-Type: audio/wav\r\n\r\n
        """
        var expected = Data(expectedHead.utf8)
        expected.append(audio)
        expected.append(Data("\r\n--B0UNDARY--\r\n".utf8))
        XCTAssertEqual(body, expected)
        XCTAssertNil(body.range(of: Data(Self.groqTestKey.utf8)), "the key is only in the header")
    }

    func testGroqMultipartLeavesOutAnEmptyPrompt() {
        let r = GroqTranscriptionRequest(audio: Data([0, 0]), language: "en", prompt: nil)
        let body = String(decoding: GroqMultipart.body(r, boundary: "X"), as: UTF8.self)
        XCTAssertFalse(body.contains("name=\"prompt\""))
        XCTAssertTrue(body.contains("name=\"model\"\r\n\r\n\(GroqWhisper.model)\r\n"))
        XCTAssertEqual(GroqWhisper.model, "whisper-large-v3", "the accurate model unless the turbo constant is flipped")
        XCTAssertEqual(GroqWhisper.turboModel, "whisper-large-v3-turbo")
    }

    func testGroqAnswerJSON() throws {
        XCTAssertEqual(try GroqMultipart.text(fromJSON: Data(#"{"text":" Claude Code","x_groq":{"id":"r"}}"#.utf8)), " Claude Code")
        XCTAssertThrowsError(try GroqMultipart.text(fromJSON: Data("<html>".utf8))) {
            XCTAssertEqual($0 as? GroqTranscriptionError, .badResponse)
        }
    }

    // MARK: prompt

    func testGroqPromptIsANaturalListOfTheTerms() {
        XCTAssertEqual(GroqWhisper.prompt(terms: ["Claude Code", " Groq ", "", "Whisper"]).text, "Claude Code, Groq, Whisper.")
        XCTAssertNil(GroqWhisper.prompt(terms: []).text)
        XCTAssertNil(GroqWhisper.prompt(terms: ["  "]).text)
        XCTAssertEqual(GroqWhisper.prompt(terms: ["  "]).total, 0)
    }

    func testGroqPromptPutsNamesFirstAndKeepsTheOrderOtherwise() {
        XCTAssertEqual(GroqWhisper.prompt(terms: ["worktree", "Lantern", "branch", "iPhone", "şube", "Çınar", "mp3", "deploy"]).terms,
                       ["Lantern", "iPhone", "Çınar", "mp3", "worktree", "branch", "şube", "deploy"])
    }

    func testGroqPromptSkipsATermThatDoesNotFitAndGoesOn() {
        // 5 estimated tokens are 15 bytes; "Alpha, Bravo." is 13.
        let p = GroqWhisper.prompt(terms: ["Alpha", "Charlemagne", "Bravo"], budget: 5)
        XCTAssertEqual(p.text, "Alpha, Bravo.")
        XCTAssertEqual(p.leftOut, ["Charlemagne"])
        XCTAssertEqual(p.total, 3)
        let none = GroqWhisper.prompt(terms: [String(repeating: "x", count: 50)], budget: 5)
        XCTAssertNil(none.text, "a term is never cut in half")
        XCTAssertEqual(none.leftOut.count, 1)
    }

    func testGroqPromptFillsTheBudgetAndNeverPassesIt() throws {
        XCTAssertEqual(GroqWhisper.estimatedTokens("abc"), 1)
        XCTAssertEqual(GroqWhisper.estimatedTokens("abcd"), 2, "rounded up")
        XCTAssertEqual(GroqWhisper.estimatedTokens("ışık"), 3, "UTF-8 bytes, not letters")
        XCTAssertLessThan(GroqWhisper.promptTokenBudget, GroqWhisper.promptTokenLimit)
        // The everyday terms come first in the field, as a long list typed over time does: every name is still sent.
        let words = (0..<50).map { "terim çğışöü" + String(repeating: "a", count: $0 % 7) }
        let names = (10..<50).map { "Name \($0)" }
        let p = GroqWhisper.prompt(terms: words + names)
        XCTAssertEqual(Array(p.terms.prefix(names.count)), names)
        XCTAssertFalse(p.leftOut.isEmpty)
        XCTAssertEqual(p.total, words.count + names.count, "every term is either sent or named as left out")
        let tokens = GroqWhisper.estimatedTokens(try XCTUnwrap(p.text))
        XCTAssertLessThanOrEqual(tokens, GroqWhisper.promptTokenBudget)
        let shortest = try XCTUnwrap(p.leftOut.map(\.utf8.count).min())
        XCTAssertGreaterThan(GroqWhisper.estimatedTokens(p.text! + String(repeating: "x", count: shortest + 2)),
                             GroqWhisper.promptTokenBudget, "no left-out term would still fit")
    }

    func testGroqVocabularySettingTextsSayWhatIsSent() {
        let groq = SettingsDictationSection.vocabularyDetail(lang: "en", engine: .groq)
        XCTAssertTrue(groq.contains("every language"), groq)
        XCTAssertFalse(groq.contains("Only Turkish"), groq)
        XCTAssertEqual(groq, SettingsDictationSection.vocabularyDetail(lang: "tr", engine: .groq))
        XCTAssertNil(SettingsDictationSection.vocabularyFit(GroqPrompt(terms: [], leftOut: [])))
        XCTAssertEqual(SettingsDictationSection.vocabularyFit(GroqPrompt(terms: ["Lantern", "Harbor"], leftOut: [])), "2 of 2 terms fit.")
        XCTAssertEqual(SettingsDictationSection.vocabularyFit(GroqPrompt(terms: ["Lantern"], leftOut: ["deploy", "branch"])),
                       "1 of 3 terms fit. Left out: deploy, branch.")
    }

    // MARK: audio

    func testGroqWAVHeaderAndLength() {
        let samples: [Int16] = [0, 1, -1, 32767, -32768]
        let d = DictationWAV.encode(samples)
        XCTAssertEqual(d.count, 44 + 2 * samples.count)
        let b = [UInt8](d)
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
        func u16(_ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
        XCTAssertEqual(String(decoding: b[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(u32(4), UInt32(36 + 2 * samples.count))
        XCTAssertEqual(String(decoding: b[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: b[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(u32(16), 16)
        XCTAssertEqual(u16(20), 1, "PCM")
        XCTAssertEqual(u16(22), 1, "mono")
        XCTAssertEqual(u32(24), 16_000)
        XCTAssertEqual(u32(28), 32_000)
        XCTAssertEqual(u16(32), 2)
        XCTAssertEqual(u16(34), 16)
        XCTAssertEqual(String(decoding: b[36..<40], as: UTF8.self), "data")
        XCTAssertEqual(u32(40), UInt32(2 * samples.count))
        XCTAssertEqual(Int16(bitPattern: u16(44 + 2 * 3)), 32767)
        XCTAssertEqual(Int16(bitPattern: u16(44 + 2 * 4)), -32768)
    }

    func testGroqResamplesTo16kHzWithoutSeamsAcrossChunks() {
        let input = (0..<4800).map { Float(sin(Double($0) * 0.01)) * 0.5 }
        var whole = DictationResampler(), split = DictationResampler()
        var a: [Int16] = [], b: [Int16] = []
        whole.convert(input, sampleRate: 48_000, into: &a)
        var i = 0
        for size in [7, 480, 1, 333, 1024, 2955] {
            split.convert(Array(input[i..<i + size]), sampleRate: 48_000, into: &b)
            i += size
        }
        XCTAssertEqual(i, input.count)
        XCTAssertEqual(a.count, 1600, "0.1 s at 16 kHz")
        XCTAssertEqual(a, b, "chunk boundaries change nothing")
        var c: [Int16] = [], same = DictationResampler()
        same.convert([0.5, -0.5, 1.5], sampleRate: 16_000, into: &c)
        XCTAssertEqual(c, [16384, -16384, 32767], "16 kHz passes through, clipped at full scale")
        var d: [Int16] = [], odd = DictationResampler()
        odd.convert([Float](repeating: 0, count: 4410), sampleRate: 44_100, into: &d)
        XCTAssertEqual(d.count, 1600)
    }

    func testGroqDurationCapKeepsTheUploadWellUnderGroqsLimit() {
        let rec = DictationAudioRecorder(maxSeconds: 1)
        oneSecond(rec, seconds: 0.75)
        XCTAssertFalse(rec.snapshot.overflowed)
        oneSecond(rec, seconds: 0.75)
        let s = rec.snapshot
        XCTAssertTrue(s.overflowed)
        XCTAssertEqual(s.samples.count, 16_000)
        oneSecond(rec)
        XCTAssertEqual(rec.snapshot.samples.count, 16_000, "nothing more after the cap")
        let largest = 44 + Int(DictationAudioRecorder.maxSeconds * 16_000) * 2
        XCTAssertLessThan(largest, 25 * 1024 * 1024 / 2, "the longest upload is under half of the 25 MB free-tier limit")
    }

    // MARK: transcriber

    func testGroqTextBecomesTheTranscript() async throws {
        let g = groqRig(.text(" Claude Code çalışıyor "))
        let text = try await run(g, lang: "tr", vocabulary: ["Claude Code", "Groq"])
        XCTAssertEqual(text, "Claude Code çalışıyor")
        XCTAssertNil(g.transcriber.finishNotice)
        XCTAssertEqual(g.transcriber.outcome, .ok)
        let req = try XCTUnwrap(g.client.requests.first)
        XCTAssertEqual(req.language, "tr")
        XCTAssertEqual(req.prompt, "Claude Code, Groq.")
        XCTAssertEqual(req.model, GroqWhisper.model)
        XCTAssertEqual(req.audio.count, 44 + 16_000 * 2, "one second of 16 kHz 16-bit mono")
        XCTAssertEqual(g.client.keys, [Self.groqTestKey])
        XCTAssertEqual(g.client.timeouts, [GroqWhisper.timeout(audioSeconds: 1)])
        XCTAssertEqual(g.inner.finishCalls, 1, "the Apple engine is closed as always")
        XCTAssertTrue(g.logs.value.contains { $0.hasPrefix("dictation: groq outcome=ok audio_ms=1000 ms=") }, "\(g.logs.value)")
        assertNoSecretsOrText(g.logs.value, texts: ["Claude Code", "cloud kod"])
    }

    func testGroqTimeoutGrowsALittleWithTheAudio() {
        XCTAssertEqual(GroqWhisper.timeout(audioSeconds: 2), 8.1, accuracy: 1e-9)
        XCTAssertEqual(GroqWhisper.timeout(audioSeconds: 60), 11, accuracy: 1e-9)
        XCTAssertEqual(GroqWhisper.timeout(audioSeconds: 600), 20)
    }

    func testGroqWithoutAKeyUsesTheAppleTextAndSaysSo() async throws {
        let g = groqRig(.text("never"), key: nil)
        let text = try await run(g)
        XCTAssertEqual(text, "cloud kod")
        XCTAssertEqual(g.transcriber.finishNotice, .cloudNoKey)
        XCTAssertEqual(g.transcriber.outcome, .noKey)
        XCTAssertTrue(g.client.requests.isEmpty, "nothing leaves the Mac without a key")
    }

    func testGroqFallbacksUseTheAppleText() async throws {
        let cases: [(StubGroqClient.Reply, GroqDictationOutcome)] = [
            (.fail(.http(401)), .http), (.fail(.http(500)), .http), (.fail(.network), .network),
            (.fail(.badResponse), .badResponse), (.fail(.timeout), .timeout), (.text("  \n"), .empty),
        ]
        for (reply, outcome) in cases {
            let g = groqRig(reply)
            let text = try await run(g)
            XCTAssertEqual(text, "cloud kod", "\(outcome)")
            XCTAssertEqual(g.transcriber.outcome, outcome)
            XCTAssertEqual(g.transcriber.finishNotice, .cloudUnavailable, "\(outcome)")
            XCTAssertEqual(g.client.requests.count, 1)
            assertNoSecretsOrText(g.logs.value, texts: ["cloud kod"])
        }
        let g = groqRig(.fail(.http(429)))
        _ = try await run(g)
        XCTAssertTrue(g.logs.value.contains { $0.contains("outcome=http") && $0.hasSuffix("status=429") }, "\(g.logs.value)")
    }

    func testGroqARefusedPromptCostsTheVocabularyNotTheTake() async throws {
        let g = groqRig(.text("never"), replies: [.fail(.http(400)), .text("Claude Code çalışıyor")])
        let text = try await run(g, vocabulary: ["Claude Code"])
        XCTAssertEqual(text, "Claude Code çalışıyor")
        XCTAssertNil(g.transcriber.finishNotice)
        XCTAssertEqual(g.client.requests.map(\.prompt), ["Claude Code.", nil])
        let line = g.logs.value.joined()
        XCTAssertTrue(line.contains("outcome=ok") && line.contains("prompt_terms=1/1 prompt_rejected"), line)

        // Without a prompt a 400 means something else, and a second 400 ends it: the Apple text, as for any other error.
        for (vocabulary, count) in [([String](), 1), (["Claude Code"], 2)] {
            let f = groqRig(.fail(.http(400)))
            let fallback = try await run(f, vocabulary: vocabulary)
            XCTAssertEqual(fallback, "cloud kod")
            XCTAssertEqual(f.client.requests.count, count)
            XCTAssertEqual(f.transcriber.finishNotice, .cloudUnavailable)
            XCTAssertTrue(f.logs.value.joined().hasSuffix("status=400"), "\(f.logs.value)")
        }
    }

    func testGroqLogSaysHowManyTermsWereSent() async throws {
        let g = groqRig(.text("Claude Code çalışıyor"))
        _ = try await run(g, vocabulary: ["Claude Code", String(repeating: "x", count: 700), "deploy"])
        XCTAssertTrue(g.logs.value.joined().contains(" prompt_terms=2/3 "), "\(g.logs.value)")
        XCTAssertFalse(g.logs.value.joined().contains("deploy"), "numbers only")
    }

    func testGroqNoAnswerInTimeFallsBackAndCancelsTheRequest() async throws {
        let g = groqRig(.hang, sleep: { _ in })    // the deadline passes at once
        let text = try await run(g)
        XCTAssertEqual(text, "cloud kod")
        XCTAssertEqual(g.transcriber.outcome, .timeout)
        XCTAssertEqual(g.transcriber.finishNotice, .cloudUnavailable)
        await groqWait("request cancelled") { g.client.sawCancel }
    }

    func testGroqTooLongARecordingIsNotSent() async throws {
        let g = groqRig(.text("never"), seconds: 2, maxSeconds: 1)
        let text = try await run(g)
        XCTAssertEqual(text, "cloud kod")
        XCTAssertEqual(g.transcriber.outcome, .tooLong)
        XCTAssertEqual(g.transcriber.finishNotice, .cloudUnavailable)
        XCTAssertTrue(g.client.requests.isEmpty, "never half a dictation")
    }

    func testGroqNoAudioIsNotSentAndShowsNoNotice() async throws {
        let g = groqRig(.text("never"), apple: "", seconds: 0)
        let text = try await run(g)
        XCTAssertEqual(text, "")
        XCTAssertEqual(g.transcriber.outcome, .tooShort)
        XCTAssertNil(g.transcriber.finishNotice)
        XCTAssertTrue(g.client.requests.isEmpty)
    }

    func testGroqForwardsTheLivePreviewToTheAppleEngine() async throws {
        let g = groqRig(.text("x"))
        g.inner.liveText = "canlı"
        g.inner.meterLevel = 0.2
        XCTAssertEqual(g.transcriber.liveText, "canlı")
        XCTAssertEqual(g.transcriber.takeMeterLevel(), 0.2)
        try await g.transcriber.begin(lang: "it", vocabulary: ["Verse"], onFailure: { _ in })
        XCTAssertEqual(g.inner.began, ["it"])
        XCTAssertEqual(g.inner.vocabularies, [["Verse"]])
    }

    func testGroqAStuckKeychainReadFallsBackInsteadOfHanging() async throws {
        let release = DispatchSemaphore(value: 0)
        let inner = FakeTranscriber()
        inner.finishText = "cloud kod"
        let audio = DictationAudioRecorder()
        oneSecond(audio)
        let client = StubGroqClient(.text("never"))
        let logs = Box<[String]>([])
        // The read returns only after 2 s (or when released): a `security` call waiting on a keychain prompt.
        let t = GroqDictationTranscriber(inner: inner, audio: audio,
                                         apiKey: { _ = release.wait(timeout: .now() + 2); return DictationTests.groqTestKey },
                                         client: client, keySleep: { _ in }, log: { logs.value.append($0) })
        try await t.begin(lang: "tr", vocabulary: [], onFailure: { _ in })
        let text = try await t.finish(onCaptureClosed: {})
        release.signal()
        XCTAssertEqual(text, "cloud kod")
        XCTAssertEqual(t.outcome, .keyTimeout)
        XCTAssertEqual(t.finishNotice, .cloudUnavailable)
        XCTAssertTrue(client.requests.isEmpty, "nothing is sent once the key wait has given up")
        XCTAssertTrue(logs.value.contains { $0.hasPrefix("dictation: groq outcome=key_timeout") }, "\(logs.value)")
    }

    func testGroqCancelPendingStopsTheUploadBeforeItStarts() async throws {
        let g = groqRig(.text("never"))
        try await g.transcriber.begin(lang: "tr", vocabulary: [], onFailure: { _ in })
        g.transcriber.cancelPending()    // synchronous: what the controller calls at Esc, before `cancel`'s task runs
        let text = try await g.transcriber.finish(onCaptureClosed: {})
        XCTAssertEqual(text, "cloud kod")
        XCTAssertTrue(g.client.requests.isEmpty, "no audio leaves the Mac after Esc")
        XCTAssertNil(g.transcriber.finishNotice)
    }

    func testGroqClientsShareOneSession() {
        XCTAssertTrue(URLSessionGroqClient().session === URLSessionGroqClient().session,
                      "one session for the app, not one per dictation")
    }

    func testGroqRecorderReservesTheWholeCapUpFront() {
        let rec = DictationAudioRecorder(maxSeconds: 10)
        XCTAssertGreaterThanOrEqual(rec.capacity, 11 * 16_000, "no reallocation under the lock on the capture thread")
        oneSecond(rec, seconds: 10.5)
        XCTAssertEqual(rec.snapshot.samples.count, 10 * 16_000)
        XCTAssertTrue(rec.snapshot.overflowed)
    }

    // MARK: short answers

    /// Speech-level audio: a 220 Hz sine at 0.1 of full scale (-23 dBFS RMS).
    private func voice(_ seconds: Double) -> [Float] {
        (0..<Int(16_000 * seconds)).map { Float(sin(Double($0) * 2 * .pi * 220 / 16_000)) * 0.1 }
    }

    /// A quiet room: alternating +-0.0003 (-70 dBFS), under the voiced floor.
    private func hush(_ seconds: Double) -> [Float] {
        (0..<Int(16_000 * seconds)).map { $0 % 2 == 0 ? 0.0003 : -0.0003 }
    }

    private var longAnswer: String { "Yarın sabah toplantıdan önce raporun son halini gözden geçirip ekibe kısa bir özet göndermeyi planlıyorum, sonra da bütçe tablosunu güncelleyeceğim." }
    private var longApple: String { "Kütüphaneye uğrayıp iade tarihini uzatmayı ve yeni gelen dergilere bakmayı unutma, akşam da annemi ara." }

    func testGroqTakeStatsMeasureLevelAndVoicedTime() {
        let empty = DictationTakeStats.measure([])
        XCTAssertEqual(empty.voicedShare, 0)
        XCTAssertEqual(empty.voicedSeconds, 0)
        func int16(_ f: [Float]) -> [Int16] { f.map { DictationResampler.int16($0) } }
        let silent = DictationTakeStats.measure(int16(hush(5)))
        XCTAssertEqual(silent.voicedFrames, 0, "a quiet room is not voice")
        XCTAssertEqual(silent.seconds, 5, accuracy: 1e-9)
        let spoken = DictationTakeStats.measure(int16(voice(5)))
        XCTAssertEqual(spoken.voicedShare, 1, accuracy: 1e-9, "a take without a pause is all voiced")
        XCTAssertEqual(spoken.peak, 0.1, accuracy: 0.001)
        XCTAssertEqual(DictationTakeStats.dBFS(spoken.rms), -23, accuracy: 0.2)
        let paused = DictationTakeStats.measure(int16(voice(6) + hush(10) + voice(2)))
        XCTAssertEqual(paused.voicedSeconds, 8, accuracy: 0.05)
        XCTAssertEqual(DictationTakeStats.dBFS(0), -120)
        // A weak microphone: speech at -50 dBFS over a -70 dBFS room still counts as voiced.
        let weak = DictationTakeStats.measure(int16(voice(4).map { $0 * 0.05 } + hush(4)))
        XCTAssertEqual(weak.voicedSeconds, 4, accuracy: 0.05)
    }

    func testGroqShortAnswerThresholds() {
        XCTAssertFalse(GroqShortAnswer.isSuspicious(chars: 0, voicedSeconds: 3.9), "too little voice to judge")
        XCTAssertTrue(GroqShortAnswer.isSuspicious(chars: 30, voicedSeconds: 21.6), "the 21.6 s take with 30 characters")
        XCTAssertTrue(GroqShortAnswer.isSuspicious(chars: 7, voicedSeconds: 18.8))
        XCTAssertFalse(GroqShortAnswer.isSuspicious(chars: 7 * 10, voicedSeconds: 10), "the slowest normal rate")
        XCTAssertTrue(GroqShortAnswer.clearlyLonger(1, than: 0))
        XCTAssertTrue(GroqShortAnswer.clearlyLonger(25, than: 12))
        XCTAssertFalse(GroqShortAnswer.clearlyLonger(19, than: 12), "fewer than 8 more")
        XCTAssertFalse(GroqShortAnswer.clearlyLonger(110, than: 100), "less than a quarter more")
    }

    func testGroqNormalLongTakeSendsOneRequest() async throws {
        let g = groqRig(.text(longAnswer), samples: voice(10))
        let text = try await run(g)
        XCTAssertEqual(text, longAnswer)
        XCTAssertEqual(g.client.requests.count, 1, "a normal take is never retried")
        XCTAssertEqual(g.transcriber.outcome, .ok)
        let line = try XCTUnwrap(g.logs.value.first { $0.hasPrefix("dictation: groq outcome=ok audio_ms=10000 ms=") }, "\(g.logs.value)")
        XCTAssertEqual(g.logs.value.count, 1, "one line per take")
        for part in ["device=\"Test Mic\"", "samples=160000", "peak_db=-20.0", "rms_db=-23.0", "voiced=1.00",
                     "voiced_ms=10000", "chars=148", "apple_chars=9", "path=first"] {
            XCTAssertTrue(line.contains(part), "\(part) missing: \(line)")
        }
        XCTAssertFalse(line.contains("retry"), line)
        assertNoSecretsOrText(g.logs.value, texts: [longAnswer, "cloud kod"])
    }

    func testGroqShortAnswerOnAVoicedTakeIsRetriedWithoutThePrompt() async throws {
        let g = groqRig(.text("never"), replies: [.text("Yarın sabah."), .text(longAnswer)], samples: voice(20))
        let text = try await run(g, vocabulary: ["Claude Code"])
        XCTAssertEqual(text, longAnswer, "the clearly longer retry is the transcript")
        XCTAssertEqual(g.transcriber.outcome, .retried)
        XCTAssertNil(g.transcriber.finishNotice)
        let reqs = g.client.requests
        XCTAssertEqual(reqs.count, 2)
        guard reqs.count == 2 else { return }
        XCTAssertEqual(reqs[0].prompt, "Claude Code.")
        XCTAssertNil(reqs[1].prompt, "the retry leaves the vocabulary prompt out")
        XCTAssertEqual(reqs[1].audio, reqs[0].audio, "the same audio")
        XCTAssertEqual(reqs[1].language, "tr")
        let timeouts = g.client.timeouts
        XCTAssertLessThanOrEqual(timeouts[1], timeouts[0], "the retry only gets what is left of the same timeout")
        XCTAssertEqual(g.logs.value.count, 1, "\(g.logs.value)")
        let line = g.logs.value[0]
        for part in ["outcome=retried", "chars=12", "retry=ok", "retry_chars=148", "retry_ms=", "apple_chars=9", "path=retry"] {
            XCTAssertTrue(line.contains(part), "\(part) missing: \(line)")
        }
        assertNoSecretsOrText(g.logs.value, texts: [longAnswer, "Yarın sabah", "cloud kod"])
    }

    func testGroqBothAnswersShortReturnsTheLongerGroqAnswerAndLogsTheAppleLength() async throws {
        let g = groqRig(.text("never"), apple: longApple, replies: [.text("Yarın sabah."), .text("Yarın sabah toplantı var.")],
                        samples: voice(20))
        let text = try await run(g)
        XCTAssertEqual(text, "Yarın sabah toplantı var.", "the longer Groq answer, never the Apple text")
        XCTAssertEqual(g.client.requests.count, 2)
        XCTAssertEqual(g.transcriber.outcome, .retried)
        XCTAssertNil(g.transcriber.finishNotice)
        let line = g.logs.value.joined()
        for part in ["chars=12", "retry_chars=25", "apple_chars=103", "path=retry"] {
            XCTAssertTrue(line.contains(part), "\(part) missing: \(line)")
        }
        assertNoSecretsOrText(g.logs.value, texts: ["Yarın sabah", longApple])

        // A retry no longer than the first keeps the first answer.
        let k = groqRig(.text("never"), apple: longApple, replies: [.text("Yarın sabah."), .text("Yarın sabah!")],
                        samples: voice(20))
        let kept = try await run(k)
        XCTAssertEqual(kept, "Yarın sabah.")
        XCTAssertEqual(k.transcriber.outcome, .shortKept)
        XCTAssertTrue(k.logs.value.joined().contains("path=first"), "\(k.logs.value)")
    }

    func testGroqMostlySilentTakeWithAShortAnswerIsNotRetried() async throws {
        let g = groqRig(.text("Evet, tamam."), samples: voice(2) + hush(18))
        let text = try await run(g)
        XCTAssertEqual(text, "Evet, tamam.")
        XCTAssertEqual(g.client.requests.count, 1, "a take that is mostly silence is allowed a short answer")
        XCTAssertEqual(g.transcriber.outcome, .ok)
        XCTAssertTrue(g.logs.value.joined().contains("voiced=0.10"), "\(g.logs.value)")
    }

    func testGroqLongThinkingPauseIsJudgedOnTheVoicedTime() async throws {
        // 18 s of audio, 8 s of it voiced: 58 characters is 3.2 a second of raw time but 7.3 a second of voiced time.
        let answer = "Bunu yarın konuşalım, şimdilik taslağı kenara bırakıyorum."
        let g = groqRig(.text(answer), samples: voice(6) + hush(10) + voice(2))
        let text = try await run(g)
        XCTAssertEqual(text, answer)
        XCTAssertEqual(g.client.requests.count, 1)
        XCTAssertEqual(g.transcriber.outcome, .ok)
    }

    func testGroqShortAnswerWithoutAPromptIsNotSentAgain() async throws {
        let g = groqRig(.text("Yarın sabah."), samples: voice(20))
        let text = try await run(g, vocabulary: [])
        XCTAssertEqual(text, "Yarın sabah.")
        XCTAssertEqual(g.client.requests.count, 1, "the same request at temperature 0 would give the same answer")
        XCTAssertEqual(g.transcriber.outcome, .shortKept)
        XCTAssertTrue(g.logs.value.joined().contains("retry=no_prompt"), "\(g.logs.value)")
    }

    func testGroqCancelDuringTheRetryStopsIt() async throws {
        let g = groqRig(.text("never"), replies: [.text("Yarın sabah."), .hang], samples: voice(20))
        try await g.transcriber.begin(lang: "tr", vocabulary: ["Claude Code"], onFailure: { _ in })
        let finish = Task { try await g.transcriber.finish(onCaptureClosed: {}) }
        await groqWait("retry under way") { g.client.requests.count == 2 }
        g.transcriber.cancelPending()
        let text = try await finish.value
        XCTAssertEqual(text, "cloud kod", "the controller drops it anyway")
        XCTAssertEqual(g.transcriber.outcome, .cancelled)
        XCTAssertNil(g.transcriber.finishNotice)
        await groqWait("retry cancelled") { g.client.sawCancel }
        XCTAssertTrue(g.logs.value.joined().contains("outcome=cancelled"), "\(g.logs.value)")
        XCTAssertTrue(g.logs.value.joined().contains("path=none"), "\(g.logs.value)")
    }

    // MARK: the upload does not wait for the Apple engine

    /// A take whose Apple engine needs `appleMs` after the stop and whose Groq answers need `groqMs` each, on held time.
    private func slowAppleRig(appleMs: Int, groqMs: Int, apple: String = "cloud kod", replies: [StubGroqClient.Reply],
                              samples: [Float]) -> (GroqRig, HeldTime) {
        let time = HeldTime()
        let inner = FakeTranscriber()
        inner.finishText = apple
        inner.settle = { try? await time.sleep(.milliseconds(appleMs)) }
        let audio = DictationAudioRecorder()
        audio.record(samples, sampleRate: 16_000)
        let client = StubGroqClient(replies: replies, delay: { try await time.sleep(.milliseconds(groqMs)) })
        let logs = Box<[String]>([])
        let t = GroqDictationTranscriber(inner: inner, audio: audio, apiKey: { DictationTests.groqTestKey }, client: client,
                                         sleep: { try await time.sleep($0) }, now: { time.now }, inputDevice: { "Test Mic" },
                                         log: { logs.value.append($0) })
        return (GroqRig(transcriber: t, inner: inner, audio: audio, client: client, logs: logs), time)
    }

    func testGroqTextDoesNotWaitForASlowAppleEngine() async throws {
        let (g, time) = slowAppleRig(appleMs: 4000, groqMs: 600, replies: [.text(longAnswer)], samples: voice(10))
        let done = Box(false)
        let finish = Task { defer { done.value = true }; return try await self.run(g) }
        // The Apple engine, Groq's answer and its deadline: all three run from the stop.
        await groqWait("upload beside the Apple engine") { time.pending == [600, 4000, 8500] }
        time.advance(ms: 600)
        await groqWait("short wait for the Apple text") { time.pending == [300, 3400] }
        XCTAssertFalse(done.value)
        time.advance(ms: 300)
        await groqWait("text without the Apple engine") { done.value }
        guard done.value else { time.advance(ms: 60_000); return }
        let text = try await finish.value
        XCTAssertEqual(text, longAnswer)
        XCTAssertLessThan(time.now, 1, "seconds from the stop to the text")
        XCTAssertEqual(time.pending, [3100], "the Apple engine is still at it")
        XCTAssertEqual(g.transcriber.outcome, .ok)
        XCTAssertNil(g.transcriber.finishNotice)
        let line = g.logs.value.joined()
        XCTAssertTrue(line.contains(" ms=600 ") && line.contains(" apple_wait_ms=300 gapfill=skipped path=first"), line)
        XCTAssertFalse(line.contains("apple_chars"), line)
        time.advance(ms: 3100)
    }

    func testGroqAnswerUsesAnAppleTextThatSettlesWithinTheShortWait() async throws {
        let (g, time) = slowAppleRig(appleMs: 800, groqMs: 600, apple: gapDevice, replies: [.text(gapCloudHole)], samples: voice(20))
        let finish = Task { try await self.run(g, vocabulary: []) }
        await groqWait("upload") { time.pending == [600, 800, 9000] }
        time.advance(ms: 600)
        await groqWait("short wait") { time.pending == [200, 300] }
        time.advance(ms: 200)
        let text = try await finish.value
        XCTAssertEqual(text, gapFilled, "the missing passage is still found and filled")
        let line = g.logs.value.joined()
        XCTAssertTrue(line.contains(" apple_wait_ms=200 path=first+apple"), line)
    }

    func testGroqWaitsForTheAppleTextWhereItMayBeNeeded() async throws {
        let long = (0..<60).map { "kelime\($0)" }.joined(separator: " ")
        // The last number: how often the clock is read between Groq's answer and the wait.
        let cases: [(String, StubGroqClient.Reply, [Float], String, GroqDictationOutcome, Int)] = [
            ("failure", .fail(.network), voice(2), "cloud kod", .network, 3),
            ("empty answer", .text(""), voice(2), "cloud kod", .empty, 2),
            ("short answer", .text("Yarın sabah."), voice(20), "Yarın sabah.", .shortKept, 2),
            ("long take", .text(long), voice(8) + hush(33), long, .ok, 2),
        ]
        for (what, reply, samples, expected, outcome, reads) in cases {
            let (g, time) = slowAppleRig(appleMs: 4000, groqMs: 600, replies: [reply], samples: samples)
            let finish = Task { try await self.run(g, vocabulary: []) }
            await groqWait("\(what): upload") { time.pending.count == 3 }
            time.advance(ms: 600)
            await groqWait("\(what): only the Apple engine is waited for") { time.pending == [3400] && time.reads == reads }
            time.advance(ms: 3400)
            let text = try await finish.value
            XCTAssertEqual(text, expected, what)
            XCTAssertEqual(g.transcriber.outcome, outcome, what)
            let line = g.logs.value.joined()
            XCTAssertTrue(line.contains(" ms=600 ") && line.contains(" apple_chars=9 apple_wait_ms=3400 path="), "\(what): \(line)")
        }
    }

    func testGroqTheWaitForTheAppleTextDoesNotUseUpTheRetrysTime() async throws {
        let (g, time) = slowAppleRig(appleMs: 12_000, groqMs: 600, replies: [.text("Yarın sabah."), .text(longAnswer)], samples: voice(20))
        let finish = Task { try await self.run(g) }
        await groqWait("upload") { time.pending == [600, 9000, 12_000] }
        time.advance(ms: 600)
        await groqWait("wait for the Apple text") { time.pending == [11_400] && time.reads == 2 }
        time.advance(ms: 11_400)
        await groqWait("retry with what Groq left of its time") { time.pending == [600, 8400] }
        time.advance(ms: 600)
        let text = try await finish.value
        XCTAssertEqual(text, longAnswer)
    }

    func testGroqTextSurvivesAnAppleEngineThatFailsAtTheEnd() async throws {
        let g = groqRig(.text("Claude Code çalışıyor"))
        g.inner.finishError = Boom(description: "engine gone")
        let text = try await run(g)
        XCTAssertEqual(text, "Claude Code çalışıyor")
        let f = groqRig(.fail(.network))
        f.inner.finishError = Boom(description: "engine gone")
        do {
            _ = try await run(f)
            XCTFail("neither engine has a text")
        } catch { XCTAssertTrue(error is Boom) }
    }

    func testGroqEscBeforeTheAppleEngineHasSettledCancelsBoth() async throws {
        let client = StubGroqClient(.hang)
        let r = rig(lang: "tr", prepare: { $0.holdFinish = true }, wrap: { fake in
            let audio = DictationAudioRecorder()
            audio.record([Float](repeating: 0.1, count: 16_000), sampleRate: 16_000)
            return GroqDictationTranscriber(inner: fake, audio: audio, apiKey: { DictationTests.groqTestKey }, client: client, log: { _ in })
        })
        await r.controller.press()
        let stop = Task { await r.controller.press() }
        await groqWait("both under way") { client.requests.count == 1 && r.last?.finishHeld == true }
        XCTAssertEqual(r.sounds.played, [.start, .stop], "the stop cue does not wait for Groq or the engine")
        r.controller.cancelByKey()
        await r.controller.pendingRelease?.value
        await groqWait("request cancelled") { client.sawCancel }
        XCTAssertEqual(r.last?.cancelCalls, 1)
        r.last?.releaseFinish()
        await stop.value
        XCTAssertTrue(r.inserter.calls.isEmpty)
        XCTAssertEqual(r.notifier.notices, [.cancelled])
    }

    // MARK: through the controller

    private func groqControllerRig(_ reply: StubGroqClient.Reply, apple: String = "cloud kod",
                                   key: String? = DictationTests.groqTestKey) -> (Rig, StubGroqClient, Box<[String]>) {
        let client = StubGroqClient(reply)
        let groqLogs = Box<[String]>([])
        let r = rig(lang: "tr", prepare: { $0.finishText = apple }, wrap: { fake in
            let audio = DictationAudioRecorder()
            audio.record([Float](repeating: 0.1, count: 16_000), sampleRate: 16_000)
            return GroqDictationTranscriber(inner: fake, audio: audio, apiKey: { key }, client: client,
                                            log: { groqLogs.value.append($0) })
        })
        return (r, client, groqLogs)
    }

    func testGroqTextGoesThroughCorrectionsInsertionAndHistory() async throws {
        let (r, client, groqLogs) = groqControllerRig(.text("Claude Code ile Groq denedim"))
        r.settings.vocabulary = "Claude Code"
        r.settings.corrections = "denedim -> denedik"
        await r.controller.press()
        await r.controller.press()
        XCTAssertEqual(r.inserter.calls.map(\.text), ["Claude Code ile Groq denedik"], "Groq's text, then the corrections")
        XCTAssertEqual(r.history.last?.text, "Claude Code ile Groq denedik")
        XCTAssertTrue(r.notifier.notices.isEmpty)
        XCTAssertEqual(client.requests.first?.language, "tr")
        XCTAssertEqual(client.requests.first?.prompt, "Claude Code.")
        XCTAssertEqual(r.controller.phase, .idle)
        assertNoSecretsOrText(r.logs.value + groqLogs.value, texts: ["Claude Code ile", "cloud kod"])
    }

    func testGroqFallbackInsertsTheAppleTextWithANotice() async throws {
        let (r, _, _) = groqControllerRig(.fail(.network))
        await r.controller.press()
        await r.controller.press()
        XCTAssertEqual(r.inserter.calls.map(\.text), ["cloud kod"], "the dictation is never lost")
        XCTAssertEqual(r.notifier.notices, [.cloudUnavailable])
    }

    func testGroqEscDuringTheUploadCancelsItAndInsertsNothing() async throws {
        let (r, client, _) = groqControllerRig(.hang)
        await r.controller.press()
        let stop = Task { await r.controller.press() }
        await groqWait("upload under way") { client.requests.count == 1 }
        XCTAssertEqual(r.controller.phase, .finalising, "the island shows finishing while Groq works")
        r.controller.cancelByKey()
        await r.controller.pendingRelease?.value
        await stop.value
        await groqWait("request cancelled") { client.sawCancel }
        XCTAssertTrue(r.inserter.calls.isEmpty)
        XCTAssertNil(r.history.last)
        XCTAssertEqual(r.notifier.notices, [.cancelled])
        XCTAssertEqual(r.controller.phase, .idle)
        XCTAssertEqual(r.last?.cancelCalls, 1, "the Apple engine is released too")
    }

    // MARK: engine choice and the Apple path

    func testGroqEngineSettingDefaultsToAppleAndPersists() {
        let d = defaults()
        let s = DictationSettings(defaults: d)
        XCTAssertEqual(s.engine, .apple)
        s.engine = .groq
        XCTAssertEqual(DictationSettings(defaults: d).engine, .groq)
        d.set("whisper-on-mars", forKey: "dictationEngine")
        XCTAssertEqual(DictationSettings(defaults: d).engine, .apple, "an unknown value is the default")
    }

    func testGroqEngineFactoryPicksTheTranscriber() throws {
        let client = StubGroqClient(.text("x"))
        let apple = DictationEngineFactory.make(.apple, client: client, apiKey: { nil }, log: { _ in })
        let a = try XCTUnwrap(apple as? AppleDictationTranscriber)
        XCTAssertNil(a.recorder, "the Apple engine keeps no audio")
        let groq = DictationEngineFactory.make(.groq, client: client, apiKey: { nil }, log: { _ in })
        XCTAssertTrue(groq is GroqDictationTranscriber)
        XCTAssertNil(groq.finishNotice)
        XCTAssertNil(apple.finishNotice)
    }

    func testGroqTheAppleCaptureIsUnchangedWithoutARecorder() throws {
        final class ChunkSource: AudioCaptureSource, @unchecked Sendable {
            var routeDescription: String { "test" }
            var onChunk: (@Sendable (AudioChunk) -> Void)?
            func start(clock: SessionClock, onChunk: @escaping @Sendable (AudioChunk) -> Void, onEnd: @escaping @Sendable () -> Void) throws {
                self.onChunk = onChunk
            }
            func stop() {}
            func targetIsProducingOutput() -> Bool? { nil }
            func setEventHandler(_ handler: @escaping @Sendable (CaptureEvent) -> Void) {}
        }
        final class Seen: @unchecked Sendable { var chunks: [AudioChunk] = [] }
        let samples: [Float] = (0..<480).map { Float($0) / 480 - 0.5 }
        for recorder in [nil, DictationAudioRecorder()] as [DictationAudioRecorder?] {
            let inner = ChunkSource(), meter = DictationInputMeter(), seen = Seen()
            let src = MeteredCaptureSource(inner: inner, meter: meter, recorder: recorder)
            try src.start(clock: SessionClock(), onChunk: { seen.chunks.append($0) }, onEnd: {})
            inner.onChunk?(AudioChunk(samples: samples, sampleRate: 48_000, startTime: 1.5))
            XCTAssertEqual(seen.chunks.count, 1)
            XCTAssertEqual(seen.chunks.first?.samples, samples, "the engine gets the same samples")
            XCTAssertEqual(seen.chunks.first?.sampleRate, 48_000)
            XCTAssertEqual(seen.chunks.first?.startTime, 1.5)
            XCTAssertEqual(meter.chunks, 1)
            if let recorder { XCTAssertEqual(recorder.snapshot.samples.count, 160, "10 ms at 16 kHz") }
        }
    }

    func testGroqTheAppleEngineShowsNoExtraNotice() async {
        let r = rig { $0.finishText = "hello" }
        await r.controller.press()
        await r.controller.press()
        XCTAssertEqual(r.inserter.calls.map(\.text), ["hello"])
        XCTAssertTrue(r.notifier.notices.isEmpty)
        XCTAssertFalse(r.logs.value.contains { $0.contains("groq") })
    }

    func testGroqNoticesAndSettingTexts() {
        XCTAssertEqual(DictationNotice.cloudUnavailable.text, "Groq unavailable: used the on-device text")
        XCTAssertEqual(DictationNotice.cloudNoKey.text, "No Groq key: used the on-device text")
        XCTAssertTrue(DictationNotice.cloudUnavailable.showsInIsland)
        XCTAssertFalse(DictationNotice.cloudUnavailable.isFailure)
        XCTAssertTrue(SettingsDictationSection.engineDetail(.apple).contains("never leaves the Mac"))
        XCTAssertTrue(SettingsDictationSection.engineDetail(.groq).contains("sent to Groq"))
        XCTAssertTrue(SettingsDictationSection.status(hotKeyRefused: false, fnSpaceActive: true, engine: .groq).contains("Groq"))
        XCTAssertFalse(SettingsDictationSection.status(hotKeyRefused: false, fnSpaceActive: true).contains("Groq"))
        XCTAssertTrue(SettingsDictationSection.groqKeyNote.contains("-s verse-groq"))
        XCTAssertFalse(GroqKey.terminalCommand.contains("gsk_"), "the command never carries a key")
        XCTAssertEqual(GroqKey.service, "verse-groq")
    }

    // MARK: a passage Whisper left out (DictationGapFill)

    private var gapDevice: String { "bugün ekiple toplantı yaptık ve yeni sürümün planını konuştuk sonra tasarım ekibinin hazırladığı ekranlara baktık ve birkaç yerde düzeltme istedik en sonunda da yayın tarihini gelecek cuma olarak belirledik" }
    private var gapCloudFull: String { "Bugün ekiple toplantı yaptık ve yeni sürümün planını konuştuk. Sonra tasarım ekibinin hazırladığı ekranlara baktık ve birkaç yerde düzeltme istedik. En sonunda da yayın tarihini gelecek cuma olarak belirledik." }
    private var gapCloudHole: String { "Bugün ekiple toplantı yaptık ve yeni sürümün planını konuştuk. En sonunda da yayın tarihini gelecek cuma olarak belirledik." }
    private var gapFilled: String { "Bugün ekiple toplantı yaptık ve yeni sürümün planını konuştuk. sonra tasarım ekibinin hazırladığı ekranlara baktık ve birkaç yerde düzeltme istedik En sonunda da yayın tarihini gelecek cuma olarak belirledik." }

    func testGapFillPutsADroppedPassageBackFromTheDeviceText() throws {
        let f = try XCTUnwrap(DictationGapFill.fill(cloud: gapCloudHole, from: gapDevice))
        XCTAssertEqual(f.text, gapFilled, "the cloud words stay as written; only the missing run comes from the device text")
        XCTAssertEqual(f.passages, 1)
        XCTAssertEqual(f.words, 11)
        XCTAssertEqual(DictationGapFill.droppedWords(cloud: gapCloudHole, device: gapDevice), 11)

        // The end of the take cut off.
        let cut = "Bugün ekiple toplantı yaptık ve yeni sürümün planını konuştuk. Sonra tasarım ekibinin hazırladığı ekranlara baktık ve birkaç yerde düzeltme istedik."
        let tail = try XCTUnwrap(DictationGapFill.fill(cloud: cut, from: gapDevice))
        XCTAssertTrue(tail.text.hasSuffix("istedik. en sonunda da yayın tarihini gelecek cuma olarak belirledik"), tail.text)
        XCTAssertEqual(tail.words, 9)
    }

    func testGapFillLeavesACompleteAnswerAlone() {
        XCTAssertNil(DictationGapFill.fill(cloud: gapCloudFull, from: gapDevice), "nothing is missing")
        XCTAssertEqual(DictationGapFill.droppedWords(cloud: gapCloudFull, device: gapDevice), 0)
        // The same speech worded a little differently by the two engines: about as many words on both sides.
        let device = "yarın sabah toplantıdan önce raporun son hali gözden geçirilip ekibe kısaca bir özet gönderme planım var sonra da bütçe tablosunu güncelleyeceğim"
        XCTAssertNil(DictationGapFill.fill(cloud: longAnswer, from: device))
        // Two unrelated texts are never mixed, however much longer the device text is.
        XCTAssertNil(DictationGapFill.fill(cloud: longAnswer, from: longApple + " " + gapDevice))
        XCTAssertNil(DictationGapFill.fill(cloud: "Yarın sabah.", from: gapDevice), "too few cloud words to line the texts up")
        XCTAssertNil(DictationGapFill.fill(cloud: gapCloudHole, from: ""))
        // A few extra device words (under the passage length) are not a dropped passage.
        XCTAssertNil(DictationGapFill.fill(cloud: gapCloudFull, from: gapDevice + " tamam bu kadar"))
    }

    func testGapFillComparesWordsAcrossSpellings() {
        XCTAssertEqual(String(DictationGapFill.key("Toplantıdan,")), "toplantidan")
        XCTAssertEqual(String(DictationGapFill.key("İSTANBUL'a")), "istanbula")
        XCTAssertTrue(DictationGapFill.key("—").isEmpty)
        func same(_ a: String, _ b: String) -> Bool { DictationGapFill.same(DictationGapFill.key(a), DictationGapFill.key(b)) }
        XCTAssertTrue(same("toplantıdan", "toplantıda"), "a different suffix")
        XCTAssertTrue(same("Groq", "Grok"), "one letter apart")
        XCTAssertFalse(same("ve", "ne"), "short words must be equal")
        XCTAssertFalse(same("sabah", "akşam"))
    }

    func testGroqAnswerWithAPassageMissingIsRetriedAndTheCompleteAnswerUsed() async throws {
        let g = groqRig(.text("never"), apple: gapDevice, replies: [.text(gapCloudHole), .text(gapCloudFull)], samples: voice(20))
        let text = try await run(g, vocabulary: ["Claude Code"])
        XCTAssertEqual(text, gapCloudFull, "the retry has the passage: it is the transcript, untouched")
        XCTAssertEqual(g.transcriber.outcome, .retried)
        XCTAssertNil(g.transcriber.finishNotice)
        XCTAssertEqual(g.client.requests.count, 2)
        XCTAssertNil(g.client.requests.last?.prompt, "the retry leaves the vocabulary prompt out")
        let line = g.logs.value.joined()
        for part in ["outcome=retried", "dropped_words=11", "retry=ok", "path=retry"] {
            XCTAssertTrue(line.contains(part), "\(part) missing: \(line)")
        }
        XCTAssertFalse(line.contains("filled_words"), line)
        assertNoSecretsOrText(g.logs.value, texts: [gapCloudFull, gapCloudHole, gapDevice, "tasarım"])
    }

    func testGroqPassageStillMissingAfterTheRetryIsFilledFromTheAppleText() async throws {
        let g = groqRig(.text(gapCloudHole), apple: gapDevice, samples: voice(20))
        let text = try await run(g, vocabulary: ["Claude Code"])
        XCTAssertEqual(text, gapFilled, "nothing he said is lost")
        XCTAssertEqual(g.transcriber.outcome, .filled)
        XCTAssertNil(g.transcriber.finishNotice, "still Groq's text: no fallback notice")
        XCTAssertEqual(g.client.requests.count, 2)
        let line = g.logs.value.joined()
        for part in ["outcome=filled", "dropped_words=11", "filled_words=11", "path=first+apple"] {
            XCTAssertTrue(line.contains(part), "\(part) missing: \(line)")
        }
        assertNoSecretsOrText(g.logs.value, texts: [gapFilled, gapCloudHole, gapDevice, "tasarım"])

        // Without a vocabulary prompt the same request would give the same answer: no retry, the passage is filled at once.
        let n = groqRig(.text(gapCloudHole), apple: gapDevice, samples: voice(20))
        let filled = try await run(n, vocabulary: [])
        XCTAssertEqual(filled, gapFilled)
        XCTAssertEqual(n.client.requests.count, 1)
        XCTAssertEqual(n.transcriber.outcome, .filled)
    }
}

/// The URLSession client against a stubbed `URLProtocol`: status codes and the answer are mapped; nothing reaches the network.
final class DictationGroqURLSessionTests: XCTestCase {
    final class StubProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var status = 200
        nonisolated(unsafe) static var body = Data()
        nonisolated(unsafe) static var lastAuthorization: String?
        nonisolated(unsafe) static var lastContentType: String?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lastAuthorization = request.value(forHTTPHeaderField: "Authorization")
            Self.lastContentType = request.value(forHTTPHeaderField: "Content-Type")
            let resp = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func client() -> URLSessionGroqClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        return URLSessionGroqClient(session: URLSession(configuration: cfg))
    }

    private let request = GroqTranscriptionRequest(audio: DictationWAV.encode([0, 1]), language: "en", prompt: nil)

    func testDictationGroqClientReadsTheText() async throws {
        StubProtocol.status = 200
        StubProtocol.body = Data(#"{"text":"hello"}"#.utf8)
        let text = try await client().transcribe(request, apiKey: DictationTests.groqTestKey, timeout: 8)
        XCTAssertEqual(text, "hello")
        XCTAssertEqual(StubProtocol.lastAuthorization, "Bearer \(DictationTests.groqTestKey)")
        XCTAssertTrue(StubProtocol.lastContentType?.hasPrefix("multipart/form-data; boundary=verse-") == true)
    }

    func testDictationGroqClientMapsErrors() async {
        StubProtocol.status = 401
        StubProtocol.body = Data(#"{"error":{"message":"Invalid API Key"}}"#.utf8)
        do {
            _ = try await client().transcribe(request, apiKey: DictationTests.groqTestKey, timeout: 8)
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? GroqTranscriptionError, .http(401)) }
        StubProtocol.status = 200
        StubProtocol.body = Data("not json".utf8)
        do {
            _ = try await client().transcribe(request, apiKey: DictationTests.groqTestKey, timeout: 8)
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? GroqTranscriptionError, .badResponse) }
    }

    func testTheSubtitleCreditHallucinationIsRemoved() {
        XCTAssertEqual(GroqWhisper.strippingArtifacts("Yarın toplantı var. Altyazı M.K."), "Yarın toplantı var.")
        XCTAssertEqual(GroqWhisper.strippingArtifacts("Yarın toplantı var Altyazı M.K"), "Yarın toplantı var")
        XCTAssertEqual(GroqWhisper.strippingArtifacts("altyazı m.k. Merhaba, nasılsın?"), "Merhaba, nasılsın?")
        XCTAssertEqual(GroqWhisper.strippingArtifacts("Bunu yap ALTYAZI MK. sonra bak."), "Bunu yap sonra bak.")
        XCTAssertEqual(GroqWhisper.strippingArtifacts("Altyazi M. K."), "")
        XCTAssertEqual(GroqWhisper.strippingArtifacts(" Altyazı M.K. "), "")
        XCTAssertEqual(GroqWhisper.strippingArtifacts("Altyazı ekle, MKV dosyasına."), "Altyazı ekle, MKV dosyasına.")
        XCTAssertEqual(GroqWhisper.strippingArtifacts("Filmin altyazısı yok."), "Filmin altyazısı yok.")
    }
}
