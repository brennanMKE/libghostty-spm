import Foundation
import GhosttyKit

/// Serializes host output while keeping the raw surface alive for each C call.
final class InMemoryTerminalSurfaceAccess: @unchecked Sendable {
    typealias Write = @Sendable (ghostty_surface_t, Data) -> Void
    typealias ProcessExit = @Sendable (ghostty_surface_t, UInt32, UInt64) -> Void
    typealias Tick = @Sendable (ghostty_surface_t) -> Void

    private let condition = NSCondition()
    private let outputQueue = DispatchQueue(
        label: "com.lakr233.libghostty-spm.in-memory-output",
        qos: .userInitiated,
    )
    private let write: Write
    /// The write that parses without answering
    /// (`ghostty_surface_write_buffer_replay`).
    private let replay: Write
    private let processExit: ProcessExit
    private let tick: Tick

    private var surface: ghostty_surface_t?
    /// Prevents the caller from freeing a surface while a C operation uses it.
    private var activeOperations = 0
    /// Host output in arrival order, not yet handed to a surface. Each entry
    /// is consumed by whichever surface is attached when the output queue
    /// reaches it, so output queued behind a slow parse survives a surface
    /// rebuild, and output received while no surface is attached waits for
    /// the next one. The host's transport does not pause while a view
    /// (re)builds its surface — a reattach replay that lands in that gap used
    /// to be dropped, leaving the restored session showing only whatever the
    /// shell printed afterwards.
    private var operations = InMemoryTerminalPendingOperations()
    /// Set while a surface parses an operation: `retiredSequence` from before
    /// that operation was taken off the queue. Off the queue is not parsed.
    private var finishedBeforeParse: Int?
    /// Everything appended up to this one was parsed or dropped, and then the
    /// alert gate moved: the alerts it raised are ticked out.
    private var settledSequence = 0
    /// Bound on the bytes kept while no surface is attached: oldest bytes go
    /// first, matching what a terminal scrollback would have forgotten anyway.
    /// The next surface sees exactly this many; meanwhile up to twice as many
    /// are held, so a flood trims once per limit's worth of bytes instead of
    /// moving the whole buffer for every chunk.
    private static let pendingWriteByteLimit = 1 << 20
    /// Set when detached output went past the limit and the trim to exactly
    /// the limit is still owed to the next surface.
    private var pendingTrimOwed = false
    /// Parsing on the output queue pushes titles, pwd and command marks into
    /// ghostty's 64-slot app mailbox, which only `ghostty_app_tick` drains,
    /// and this package ticks on the main thread alone. A main-thread caller
    /// that blocks on the queue outright therefore waits forever on a write
    /// that is itself waiting for the tick, so the main thread waits in
    /// slices and ticks between them.
    private static let mainThreadPollInterval: TimeInterval = 0.01
    /// A drain block is in the output queue. One block works through the
    /// backlog instead of one block per `receive`: a flood of small writes
    /// queued a block per write, and the blocks outlived the bytes.
    private var isDrainScheduled = false
    /// Operations one drain block hands over before it yields the queue, so
    /// a `waitForPendingOutput` barrier is not starved by a live flood.
    private static let drainBatchLimit = 64
    private var backlogObserver: BacklogObserver?
    private var isBacklogged = false
    /// Where the bytes handed to a surface so far left its parser.
    private var stringTracker = InMemoryTerminalStringTracker()
    /// A new surface replaced one that stopped inside a control string:
    /// the rest of that payload is dropped instead of printed.
    private var skipsStringPayload = false
    /// Bells and desktop notifications are dropped while this is set: the
    /// output queue parses replayed history only with it raised. It moves
    /// only on the main thread right after a tick, with the queue paused, so
    /// every alert a parse pushed into ghostty's mailbox is delivered under
    /// the gate that parse ran with.
    private var suppressesAlerts = false
    /// The queue is paused until the main thread ticks and moves the gate.
    private var owedHop: AlertHop?
    /// Alerts scanned from the unseen part of replays parsed under the
    /// current gate, delivered at its release.
    private var pendingUnseenAlerts = InMemoryTerminalUnseenAlerts()
    /// Receives the alerts of a replay's unseen part on the main thread,
    /// after the replay's own alerts were ticked out and dropped and before
    /// any live output queued behind it is parsed. Set and read on the main
    /// thread only. With no handler at delivery time the alerts are dropped.
    @MainActor var unseenAlertHandler: (@MainActor (InMemoryTerminalUnseenAlerts) -> Void)?

    private enum AlertHop {
        case suppress
        case release
    }

    struct BacklogObserver {
        let highWater: Int
        let lowWater: Int
        let handler: @Sendable (Bool) -> Void
    }

    init(
        write: @escaping Write,
        replay: @escaping Write,
        processExit: @escaping ProcessExit,
        tick: @escaping Tick,
    ) {
        self.write = write
        self.replay = replay
        self.processExit = processExit
        self.tick = tick
    }

    func setSurface(_ surface: ghostty_surface_t?) {
        condition.lock()
        let previous = self.surface
        self.surface = nil
        waitForActiveOperations(ticking: previous)
        self.surface = surface
        if surface != nil, surface != previous, stringTracker.isInsideString {
            skipsStringPayload = true
        }
        // Drains scheduled while detached ran without consuming anything, so
        // give every waiting operation a drain of its own.
        if surface != nil {
            if pendingTrimOwed {
                pendingTrimOwed = false
                operations.trimWrites(toLimit: Self.pendingWriteByteLimit)
            }
            scheduleDrain()
        }
        let backlogChange = takeBacklogChange()
        condition.unlock()
        backlogChange?()
    }

    @discardableResult
    func clearSurface(ifMatches expectedSurface: ghostty_surface_t?) -> Bool {
        condition.lock()
        guard surface == expectedSurface else {
            condition.unlock()
            return false
        }

        surface = nil
        waitForActiveOperations(ticking: expectedSurface)
        condition.unlock()
        return true
    }

    /// True while replayed bytes may be parsed or their alerts delivered.
    var alertsSuppressed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return suppressesAlerts
    }

    var currentSurface: ghostty_surface_t? {
        condition.lock()
        defer { condition.unlock() }
        return surface
    }

    func enqueueWrite(_ data: Data) {
        condition.lock()
        if surface == nil {
            operations.appendCoalescing(data)
            if operations.writeByteCount > Self.pendingWriteByteLimit {
                pendingTrimOwed = true
                if operations.writeByteCount > 2 * Self.pendingWriteByteLimit {
                    operations.trimWrites(toLimit: Self.pendingWriteByteLimit)
                }
            }
        } else {
            operations.append(.write(data))
            scheduleDrain()
        }
        let backlogChange = takeBacklogChange()
        condition.unlock()
        backlogChange?()
    }

    /// Queues reconstructed history behind everything received so far, so it
    /// keeps its place among the live writes. Never coalesced into a write
    /// and never trimmed: with no surface attached it waits whole for the
    /// next one.
    /// Bytes from `unseenFrom` on are output the viewer never saw: their
    /// bells and notifications are scanned and delivered at the release.
    func enqueueReplay(_ data: Data, unseenFrom: Int? = nil) {
        condition.lock()
        operations.append(.replay(data, unseenFrom: unseenFrom))
        if surface != nil {
            scheduleDrain()
        }
        let backlogChange = takeBacklogChange()
        condition.unlock()
        backlogChange?()
    }

    /// Drops the output still queued, attached or not, and returns its byte
    /// count. A write a surface is already parsing runs to its end.
    @discardableResult
    func discardPendingOutput() -> Int {
        condition.lock()
        let dropped = operations.removeAllOutput()
        pendingTrimOwed = false
        let backlogChange = takeBacklogChange()
        condition.unlock()
        backlogChange?()
        return dropped
    }

    /// Bytes received and not yet handed to a surface, live and replayed.
    var pendingByteCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return operations.writeByteCount + operations.replayByteCount
    }

    func setBacklogObserver(_ observer: BacklogObserver?) {
        condition.lock()
        backlogObserver = observer
        isBacklogged = false
        let backlogChange = takeBacklogChange()
        condition.unlock()
        backlogChange?()
    }

    func enqueueProcessExit(
        exitCode: UInt32,
        runtimeMilliseconds: UInt64,
    ) {
        condition.lock()
        defer { condition.unlock() }
        operations.append(.processExit(
            exitCode: exitCode,
            runtimeMilliseconds: runtimeMilliseconds,
        ))
        if surface != nil {
            scheduleDrain()
        }
    }

    func withCurrentSurface<Result>(
        _ operation: (ghostty_surface_t) -> Result,
    ) -> Result? {
        condition.lock()
        guard let surface else {
            condition.unlock()
            return nil
        }
        activeOperations += 1
        condition.unlock()

        defer { finishOperation() }
        return operation(surface)
    }

    /// Returns false when output is still waiting for a surface to attach:
    /// that output is parsed only once the next surface attaches.
    ///
    /// The barrier alone proves nothing: a drain can start behind it, after
    /// a full batch or after an alert hop, and be parsing the last operation
    /// when this looks. So an operation counts only once its parse call has
    /// returned, and the wait goes round until everything appended before it
    /// counts. Output appended later doesn't hold it, but for replays directly
    /// behind one it covers: they share its alert suppression.
    @discardableResult
    func waitForPendingOutput() -> Bool {
        condition.lock()
        let target = operations.appendedSequence
        condition.unlock()
        while true {
            waitForOutputQueueBarrier()
            if Thread.isMainThread {
                performOwedHop()
            }
            condition.lock()
            if !Thread.isMainThread {
                while owedHop != nil, settledSequence < target {
                    condition.wait()
                }
            }
            let attached = surface != nil
            let isParsing = finishedBeforeParse != nil
            let done = (finishedBeforeParse ?? operations.retiredSequence) >= target
            let settled = settledSequence >= target || (owedHop == nil && !suppressesAlerts)
            condition.unlock()
            if done, settled || !attached {
                return true
            }
            // A surface being detached is still finishing its parse.
            if !attached, !isParsing {
                return false
            }
        }
    }

    private func waitForOutputQueueBarrier() {
        if Thread.isMainThread {
            let drained = DispatchSemaphore(value: 0)
            outputQueue.async { drained.signal() }
            while drained.wait(timeout: .now() + Self.mainThreadPollInterval) == .timedOut {
                tickCurrentSurface()
                performOwedHop()
            }
        } else {
            outputQueue.sync {}
        }
    }

    /// Ticks outside the lock and without counting an operation: the tick can
    /// deliver a close, and a host that tears the surface down from that
    /// callback re-enters `clearSurface` on this thread. Teardown is
    /// main-actor work, so the pointer stays valid across a main-thread tick.
    private func tickCurrentSurface() {
        condition.lock()
        let current = surface
        condition.unlock()
        if let current {
            tick(current)
        }
    }

    /// Called with the lock held. Each operation goes to the surface
    /// attached when the drain reaches it; a drain that finds no surface
    /// stops, and `setSurface` schedules the next one.
    private func scheduleDrain() {
        guard !isDrainScheduled else { return }
        isDrainScheduled = true
        outputQueue.async { [self] in drain() }
    }

    private func drain() {
        for _ in 0 ..< Self.drainBatchLimit {
            guard drainOne() else { return }
        }
        condition.lock()
        isDrainScheduled = false
        if surface != nil, owedHop == nil, !operations.isEmpty || suppressesAlerts {
            scheduleDrain()
        }
        condition.unlock()
    }

    /// False once nothing is left to hand over, with the drain unscheduled.
    private func drainOne() -> Bool {
        condition.lock()
        guard let surface, owedHop == nil else {
            isDrainScheduled = false
            condition.unlock()
            return false
        }
        let wantsSuppressed: Bool = if case .replay = operations.first { true } else { false }
        if operations.isEmpty, !suppressesAlerts {
            isDrainScheduled = false
            condition.unlock()
            return false
        }
        if wantsSuppressed != suppressesAlerts {
            oweHop(wantsSuppressed ? .suppress : .release)
            isDrainScheduled = false
            condition.unlock()
            return false
        }
        let finished = operations.retiredSequence
        guard let operation = operations.popFirst() else {
            isDrainScheduled = false
            condition.unlock()
            return false
        }
        finishedBeforeParse = finished
        activeOperations += 1
        var unseenStart: Int?
        let output: Data? = switch operation {
        case let .write(data): parserBound(data)
        case let .replay(data, unseenFrom):
            {
                let bound = parserBound(data)
                if let unseenFrom {
                    unseenStart = max(0, unseenFrom - (data.count - bound.count))
                }
                return bound
            }()
        case .processExit: nil
        }
        condition.unlock()

        defer { finishOperation(isParse: true) }
        switch operation {
        case .write:
            if let output, !output.isEmpty { write(surface, output) }
        case .replay:
            if let output, !output.isEmpty {
                replay(surface, output)
                if let unseenStart {
                    let found = InMemoryTerminalAlertScanner.alerts(in: output, from: unseenStart)
                    if !found.isEmpty {
                        condition.lock()
                        pendingUnseenAlerts.merge(found)
                        condition.unlock()
                    }
                }
            }
        case let .processExit(exitCode, runtimeMilliseconds):
            processExit(surface, exitCode, runtimeMilliseconds)
        }
        return true
    }

    /// Called with the lock held. The queue stays paused until the main
    /// thread has ticked: the tick hands over every alert parsed so far
    /// under the current gate, and only then does the gate move.
    private func oweHop(_ hop: AlertHop) {
        owedHop = hop
        DispatchQueue.main.async { [self] in performOwedHop() }
    }

    /// Main thread only. Runs at most once per owed hop: both the queued
    /// main-thread block and a main-thread `waitForPendingOutput` call it.
    private func performOwedHop() {
        condition.lock()
        guard let hop = owedHop else {
            condition.unlock()
            return
        }
        condition.unlock()
        tickCurrentSurface()
        condition.lock()
        guard owedHop == hop else {
            condition.unlock()
            return
        }
        suppressesAlerts = hop == .suppress
        var unseen = InMemoryTerminalUnseenAlerts()
        if hop == .release {
            swap(&unseen, &pendingUnseenAlerts)
        }
        if !unseen.isEmpty {
            // Delivered while the queue is still paused, so they come ahead
            // of anything parsed from the output queued behind the replay.
            condition.unlock()
            deliverUnseenAlerts(unseen)
            condition.lock()
            guard owedHop == hop else {
                condition.unlock()
                return
            }
        }
        owedHop = nil
        // No parse is in flight while a hop is owed.
        settledSequence = operations.retiredSequence
        condition.broadcast()
        if surface != nil {
            scheduleDrain()
        }
        condition.unlock()
    }

    private func deliverUnseenAlerts(_ alerts: InMemoryTerminalUnseenAlerts) {
        MainActor.assumeIsolated {
            guard let unseenAlertHandler else {
                TerminalDebugLog.log(.actions, "unseen replay alerts dropped: no handler")
                return
            }
            unseenAlertHandler(alerts)
        }
    }

    /// Called with the lock held: what of `data` goes to the surface, with
    /// the string tracker moved past it.
    private func parserBound(_ data: Data) -> Data {
        var output = data
        if skipsStringPayload {
            let skipped = stringTracker.skipPayload(in: data)
            if !stringTracker.isInsideString { skipsStringPayload = false }
            output = Data(data.dropFirst(skipped))
        }
        stringTracker.consume(output)
        return output
    }

    /// Called with the lock held; the caller runs the result after unlocking,
    /// so a handler may call back into the session.
    private func takeBacklogChange() -> (() -> Void)? {
        guard let backlogObserver else { return nil }
        let bytes = operations.writeByteCount + operations.replayByteCount
        let backlogged: Bool = if isBacklogged {
            bytes > backlogObserver.lowWater
        } else {
            bytes >= backlogObserver.highWater
        }
        guard backlogged != isBacklogged else { return nil }
        isBacklogged = backlogged
        let handler = backlogObserver.handler
        return { handler(backlogged) }
    }

    private func finishOperation(isParse: Bool = false) {
        condition.lock()
        if isParse { finishedBeforeParse = nil }
        activeOperations -= 1
        if activeOperations == 0 {
            condition.broadcast()
        }
        let backlogChange = takeBacklogChange()
        condition.unlock()
        backlogChange?()
    }

    /// Called with the lock held. `previous` is the surface the in-flight
    /// operations use; the caller frees it only after this returns.
    private func waitForActiveOperations(ticking previous: ghostty_surface_t?) {
        while activeOperations > 0 {
            guard Thread.isMainThread, let previous else {
                condition.wait()
                continue
            }
            _ = condition.wait(until: Date(timeIntervalSinceNow: Self.mainThreadPollInterval))
            guard activeOperations > 0 else { return }
            condition.unlock()
            tick(previous)
            condition.lock()
        }
    }
}
