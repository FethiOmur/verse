import Darwin
@preconcurrency import FluidAudio
import Foundation
import os
import VerseAudio
import XCTest
@testable import VerseSpeech

/// Memory and concurrency of the local engine. FluidAudio keeps a stream's state inside the manager, so two
/// channels need two managers (two copies of the 590 MB int8 encoder). These tests measure what that costs.
/// Run each in its own process for clean numbers (`--filter NemotronMemoryTests/testOneChannelFootprint`).
final class NemotronMemoryTests: XCTestCase {
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    static func peakRssMB() -> Double {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        return Double(ru.ru_maxrss) / 1_048_576          // bytes on macOS
    }

    private func run(channels: Int) async throws {
        try XCTSkipUnless(NemotronModel.isInstalled(), "Nemotron model not installed")
        let remote = try SayFixture.clip(voice: "Samantha", text: "What is the main risk in the current release plan?")
        let me = try SayFixture.clip(voice: "Alex", text: "I think the migration is the biggest risk for us.")
        let pad = PCMClip(samples: [Float](repeating: 0, count: Int(0.3 * me.sampleRate)) + me.samples, sampleRate: me.sampleRate)
        let before = Self.footprintMB()

        var config = ListenConfig(lang: "en", micEnabled: channels == 2,
                                  source: .memory(remote: remote, me: channels == 2 ? pad : nil))
        config.engineKind = .nemotron
        config.statusSink = nil
        let session = ListenSession(config: config)
        let t0 = Date()
        let stream = try await session.start()
        let loadSec = Date().timeIntervalSince(t0)
        let afterLoad = Self.footprintMB()
        var events: [TranscriptEvent] = []
        for await e in stream { events.append(e) }
        let afterRun = Self.footprintMB()
        let remoteText = events.filter { $0.channel == .remote && $0.isFinal }.map(\.text).joined(separator: " ")
        let meText = events.filter { $0.channel == .me && $0.isFinal }.map(\.text).joined(separator: " ")
        print(String(format: "[NemotronMemory] channels=%d load %.1f s; footprint before %.0f MB, after load %.0f MB, after run %.0f MB; peak RSS %.0f MB; remote: '%@'; me: '%@'",
                     channels, loadSec, before, afterLoad, afterRun, Self.peakRssMB(), remoteText, meText))
        XCTAssertTrue(words(remoteText).contains("plan"), "remote text: \(remoteText)")
        if channels == 2 {
            // The two clips overlap in time on purpose (both decoders busy at once), so the bleed gate may drop
            // some `.me` events as echo; the channel must have produced text or have been gated, never be dead.
            XCTAssertTrue(!meText.isEmpty || session.droppedEchoEvents > 0, "me channel produced nothing: \(meText)")
        }
    }

    func testOneChannelFootprint() async throws { try await run(channels: 1) }
    func testTwoChannelsFootprint() async throws { try await run(channels: 2) }

    // MARK: the pool, with a loader that loads nothing

    private final class Loader: Sendable {
        struct Broken: Error {}
        private let state = OSAllocatedUnfairLock(initialState: (loads: 0, priorities: [TaskPriority]()))
        var loads: Int { state.withLock { $0.loads } }
        var priorities: [TaskPriority] { state.withLock { $0.priorities } }
        func load(fail: Bool = false) async throws -> StreamingNemotronAsrManager {
            state.withLock { $0.loads += 1; $0.priorities.append(Task.basePriority ?? .background) }
            try await Task.sleep(for: .milliseconds(30))
            if fail { throw Broken() }
            return StreamingNemotronAsrManager(requestedChunkSize: .ms560)
        }
    }
    private let dir = URL(fileURLWithPath: "/nonexistent/nemotron-test")

    /// A route switch while both channels hold a model: the new pipeline gets the old one's, a third is never loaded.
    func testAThirdModelIsNeverLoaded() async throws {
        let loader = Loader(), dir = self.dir
        let pool = NemotronModelPool(load: { _ in try await loader.load() })
        let first = await pool.acquire(dir: dir), second = await pool.acquire(dir: dir)
        let next = Task { await pool.acquire(dir: dir) }, afterNext = Task { await pool.acquire(dir: dir) }
        try await Task.sleep(for: .milliseconds(100))
        let whileWaiting = await pool.count
        XCTAssertEqual(whileWaiting, 2)
        await pool.release(try XCTUnwrap(first))
        await pool.release(try XCTUnwrap(second))
        let handed = [await next.value?.id, await afterNext.value?.id].compactMap { $0 }
        XCTAssertEqual(Set(handed), Set([first?.id, second?.id].compactMap { $0 }), "the models given back are handed on")
        XCTAssertEqual(loader.loads, 2)
    }

    func testGivingUpWhileWaitingForAModelLeavesNoTrace() async throws {
        let loader = Loader(), dir = self.dir
        let pool = NemotronModelPool(load: { _ in try await loader.load() })
        let first = await pool.acquire(dir: dir)
        _ = await pool.acquire(dir: dir)
        let waiting = Task { await pool.acquire(dir: dir) }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        let got = await waiting.value
        XCTAssertNil(got)
        await pool.release(try XCTUnwrap(first))
        await pool.unloadIdle()
        let left = await pool.count
        XCTAssertEqual(left, 1, "the model given back went to nobody and was free to drop")
    }

    func testAModelLoadsAtUserInitiatedPriority() async throws {
        let loader = Loader()
        let pool = NemotronModelPool(load: { _ in try await loader.load() })
        _ = try await pool.acquire(dir: dir)?.task.value
        await pool.preload(dir: dir, count: 2)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(loader.priorities, [.userInitiated, .userInitiated], "a busy Mac starves anything lower")
    }

    /// Meeting detected, then Start: the call's channels adopt the models that were loaded ahead.
    func testPreloadedModelsAreAdopted() async throws {
        let loader = Loader()
        let pool = NemotronModelPool(load: { _ in try await loader.load() })
        await pool.preload(dir: dir, count: 2)
        await pool.preload(dir: dir, count: 2)
        await pool.preload(dir: dir, count: 5)
        let a = await pool.acquire(dir: dir), b = await pool.acquire(dir: dir)
        _ = try await a?.task.value
        _ = try await b?.task.value
        XCTAssertNotEqual(a?.id, b?.id)
        XCTAssertEqual(loader.loads, 2)
    }

    func testAFailedPreloadHoldsNoPlace() async throws {
        let loader = Loader()
        let pool = NemotronModelPool(load: { _ in try await loader.load(fail: true) })
        await pool.preload(dir: dir, count: 2)
        try await Task.sleep(for: .milliseconds(150))
        let count = await pool.count
        XCTAssertEqual(count, 0)
    }

    /// Kept between two calls, dropped when nobody came back; a model in use is never dropped.
    func testAnIdleModelGoesAfterItsTimeAndOneInUseStays() async throws {
        let loader = Loader()
        let pool = NemotronModelPool(keepIdle: .milliseconds(250), load: { _ in try await loader.load() })
        let used = await pool.acquire(dir: dir)
        let idle = await pool.acquire(dir: dir)
        _ = try await used?.task.value
        await pool.release(try XCTUnwrap(idle))
        try await Task.sleep(for: .milliseconds(120))
        let soon = await pool.count
        XCTAssertEqual(soon, 2, "still there for the next call")
        try await Task.sleep(for: .milliseconds(400))
        let later = await pool.count
        XCTAssertEqual(later, 1)
        XCTAssertEqual(NemotronModelPool.keepIdle, .seconds(900))
    }
}
