import Foundation
@preconcurrency import FluidAudio

/// Where the Nemotron Speech Streaming 0.6B (560 ms chunk, CoreML) files live, and a process-wide pool of loaded
/// model instances.
///
/// Nothing is ever downloaded: the folder must already exist (it was moved here from `bench/stt-models`).
public enum NemotronModel {
    /// `~/Library/Application Support/Verse/models/nemotron-en-0.6b-560ms/`
    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Verse/models/nemotron-en-0.6b-560ms", isDirectory: true)
    }

    /// Files FluidAudio's loader needs (the CoreML preprocessor is not used: the mel front-end is native Swift).
    static let requiredEntries = [
        "encoder/encoder_int8.mlmodelc", "decoder.mlmodelc", "joint.mlmodelc", "tokenizer.json", "metadata.json",
    ]

    public static func missingEntries(at dir: URL = defaultDirectory) -> [String] {
        requiredEntries.filter { !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    public static func isInstalled(at dir: URL = defaultDirectory) -> Bool { missingEntries(at: dir).isEmpty }

    /// Drops every idle pooled model (frees ~600 MB each). Models in use are left alone. Waits for leases given back just
    /// before (their reset, or a load still running) so a model released a moment ago is dropped too.
    ///
    /// Nothing calls it at the end of a call: the pool drops an idle model by itself after `NemotronModelPool.keepIdle`, and at
    /// once when macOS runs short of memory.
    public static func unloadIdle() async { await NemotronModelPool.shared.unloadIdle() }

    /// Loads up to `count` models ahead of a call that is about to start (a meeting was detected, Start was pressed), without
    /// waiting for them. The call's channels adopt them; unused ones go like any idle model. Does nothing without the model files.
    public static func preload(count: Int) {
        guard isInstalled() else { return }
        Task.detached(priority: .userInitiated) { await NemotronModelPool.shared.preload(dir: defaultDirectory, count: count) }
    }

    public static let engineName = "Nemotron-0.6B-560ms (FluidAudio CoreML)"
}

/// Loaded `StreamingNemotronAsrManager`s, reused across sessions so the 16-21 s load is paid once per process.
///
/// One manager carries one stream's state (encoder caches, decoder state, audio buffer), so two channels need two
/// managers; FluidAudio keeps those fields internal and offers no way to run two streams on one instance.
/// A load that nobody wants any more (the session ended first) finishes in the background and becomes an idle
/// pool entry that the next session adopts.
///
/// Never more than `maxModels`: a route switch used to ask for two models while the old pipeline still held two, and up to four
/// 600 MB loads ran at once. Who asks for a third waits for one to be given back (the new pipeline runs on the Apple engine until
/// then, `SwitchingEngine`).
actor NemotronModelPool {
    static let shared: NemotronModelPool = {
        let pool = NemotronModelPool()
        memoryPressure.setEventHandler { Task { await pool.unloadIdle() } }
        memoryPressure.activate()
        return pool
    }()
    private static let memoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))

    /// One per channel of a call.
    static let maxModels = 2
    /// How long a model nobody uses stays loaded: the next call of a back-to-back day starts on it.
    static let keepIdle: Duration = .seconds(15 * 60)

    struct Lease: Sendable {
        let id: Int
        let task: Task<StreamingNemotronAsrManager, Error>
    }

    private struct Entry {
        var dir: URL
        var task: Task<StreamingNemotronAsrManager, Error>
        var claimed: Bool
        /// Ends the entry `keepIdle` after it was last wanted; nil while it is claimed.
        var expiry: Task<Void, Never>?
    }

    private struct Waiter {
        var id: Int
        var dir: URL
        var continuation: CheckedContinuation<Lease?, Never>
    }

    private var entries: [Int: Entry] = [:]
    private var waiters: [Waiter] = []
    private var nextId = 0
    /// Releases still resetting (or waiting for their load), by lease id: `unloadIdle` waits for them.
    private var pendingReleases: [Int: Task<Void, Never>] = [:]
    private let keepIdle: Duration
    private let load: @Sendable (URL) async throws -> StreamingNemotronAsrManager

    init(keepIdle: Duration = NemotronModelPool.keepIdle,
         load: @escaping @Sendable (URL) async throws -> StreamingNemotronAsrManager = NemotronModelPool.loadFromDisk) {
        self.keepIdle = keepIdle
        self.load = load
    }

    static let loadFromDisk: @Sendable (URL) async throws -> StreamingNemotronAsrManager = { dir in
        let manager = StreamingNemotronAsrManager(requestedChunkSize: .ms560)
        try await manager.loadModels(from: dir)
        return manager
    }

    /// An idle model, else a new load, else (with `maxModels` in use) the next one given back. nil: the caller was cancelled
    /// while it waited.
    func acquire(dir: URL) async -> Lease? {
        if waiters.isEmpty, let lease = lease(dir: dir) { return lease }
        nextId += 1
        let id = nextId
        return await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                if Task.isCancelled { c.resume(returning: nil) } else { waiters.append(Waiter(id: id, dir: dir, continuation: c)) }
            }
        } onCancel: {
            Task { await self.stopWaiting(id) }
        }
    }

    private func stopWaiting(_ id: Int) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).continuation.resume(returning: nil)
    }

    private func serveWaiters() {
        while let w = waiters.first, let lease = lease(dir: w.dir) {
            waiters.removeFirst()
            w.continuation.resume(returning: lease)
        }
    }

    private func lease(dir: URL) -> Lease? {
        if let (id, e) = entries.first(where: { $0.value.dir == dir && !$0.value.claimed }) {
            e.expiry?.cancel()
            entries[id]?.expiry = nil
            entries[id]?.claimed = true
            return Lease(id: id, task: e.task)
        }
        if entries.count >= Self.maxModels, let other = entries.first(where: { !$0.value.claimed })?.key { drop(other) }
        guard entries.count < Self.maxModels else { return nil }
        let id = startLoad(dir: dir, claimed: true)
        return entries[id].map { Lease(id: id, task: $0.task) }
    }

    /// `.userInitiated`: at `.utility` a busy Mac starved the load, and the call stayed on the fallback engine for minutes.
    private func startLoad(dir: URL, claimed: Bool) -> Int {
        let load = self.load
        let task = Task.detached(priority: .userInitiated) { () throws -> StreamingNemotronAsrManager in
            try await load(dir)
        }
        nextId += 1
        entries[nextId] = Entry(dir: dir, task: task, claimed: claimed)
        return nextId
    }

    /// Has `count` models (at most `maxModels`) loaded or loading, the ones in use included.
    func preload(dir: URL, count: Int) {
        for (id, e) in entries where !e.claimed { keepIdleFromNow(id) }
        while entries.count < min(count, Self.maxModels) {
            let id = startLoad(dir: dir, claimed: false)
            keepIdleFromNow(id)
            guard let task = entries[id]?.task else { return }
            // A failed load nobody adopted must not hold a place (an adopted one is given back by its engine).
            Task { if case .failure = await task.result, entries[id]?.claimed == false { drop(id); serveWaiters() } }
        }
    }

    /// Gives a lease back. The manager is reset first; if its load is still running, the load carries on and the
    /// entry becomes available when it is done. A failed load is dropped.
    func release(_ lease: Lease) {
        guard pendingReleases[lease.id] == nil else { return }
        pendingReleases[lease.id] = Task {
            do {
                let m = try await lease.task.value
                await m.reset()
                self.entries[lease.id]?.claimed = false
                self.keepIdleFromNow(lease.id)
            } catch {
                self.entries[lease.id] = nil
            }
            self.pendingReleases[lease.id] = nil
            self.serveWaiters()
        }
    }

    private func keepIdleFromNow(_ id: Int) {
        entries[id]?.expiry?.cancel()
        let keepIdle = self.keepIdle
        entries[id]?.expiry = Task {
            guard (try? await Task.sleep(for: keepIdle)) != nil, !Task.isCancelled, entries[id]?.claimed == false else { return }
            drop(id)
        }
    }

    func unloadIdle() async {
        while let pending = pendingReleases.first?.value { await pending.value }
        // Taken out in one step (no suspension in between), so an `acquire` meanwhile never gets an entry being dropped.
        let cleanups = entries.filter { !$0.value.claimed }.keys.map { drop($0) }
        for c in cleanups { await c?.value }
    }

    /// Takes an entry out and frees its model (once its load is done).
    @discardableResult
    private func drop(_ id: Int) -> Task<Void, Never>? {
        guard let e = entries.removeValue(forKey: id) else { return nil }
        e.expiry?.cancel()
        return Task { if let m = try? await e.task.value { await m.cleanup() } }
    }

    var count: Int { entries.count }
}
