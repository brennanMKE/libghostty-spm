import Foundation
import GhosttyKit
@testable import GhosttyTerminal
import Testing

/// When `waitForPendingOutput` ends. Every test runs on the main thread, so
/// the injected tick runs inside the wait and decides what the output queue
/// does meanwhile.
@MainActor
struct InMemoryTerminalSessionWaitTests {
    enum Output: CaseIterable {
        case live
        case liveBehindReplay
        case replays
    }

    /// The last write is handed to the surface by a drain that starts behind
    /// the wait's barrier, and is held there: it has left the queue, but the
    /// wait may not end before its parse does.
    @Test(.timeLimit(.minutes(1)), arguments: Output.allCases)
    func `the wait lasts until the last write is parsed`(_ output: Output) {
        let log = Locked<[String]>([])
        let phase = Locked(0)
        let firstStarted = Locked(false)
        let lastStarted = DispatchSemaphore(value: 0)
        let firstGate = DispatchSemaphore(value: 0)
        let lastGate = DispatchSemaphore(value: 0)
        let session = makeSession { text in
            if text == "first" {
                firstStarted.set(true)
                _ = firstGate.wait(timeout: .now() + 10)
            } else if text == "last" {
                lastStarted.signal()
                _ = lastGate.wait(timeout: .now() + 10)
            }
            log.update { $0.append(text) }
        } tick: {
            if phase.value == 0, firstStarted.value {
                // The barrier is queued by now. Let the first batch finish and
                // come back only when the next one is parsing the last write.
                phase.set(1)
                firstGate.signal()
                _ = lastStarted.wait(timeout: .now() + 10)
            } else if phase.value == 1 {
                phase.set(2)
                lastGate.signal()
            }
        }
        session.setSurface(testSurface)

        if output == .liveBehindReplay {
            session.receiveReplay(Data("history".utf8))
        }
        // One more than a drain batch.
        for index in 0 ..< 65 {
            let text = index == 0 ? "first" : index == 64 ? "last" : "\(index)"
            if output == .replays {
                session.receiveReplay(Data(text.utf8))
            } else {
                session.receive(text)
            }
        }
        let done = session.waitForPendingOutput()
        let last = log.value.last
        let suppressed = session.suppressesReplayedAlerts
        lastGate.signal()

        #expect(done)
        #expect(last == "last")
        #expect(!suppressed)
        #expect(session.waitForPendingOutput())
    }

    /// The host closes the surface from a tick inside the wait, while a write
    /// is parsing.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func `a surface closed during the wait ends it`(_ hasMore: Bool) {
        let log = Locked<[String]>([])
        let phase = Locked(0)
        let started = Locked(false)
        let gate = DispatchSemaphore(value: 0)
        let box = Locked<InMemoryTerminalSession?>(nil)
        let session = makeSession { text in
            if text == "first" {
                started.set(true)
                _ = gate.wait(timeout: .now() + 10)
            }
            log.update { $0.append(text) }
        } tick: {
            if phase.value == 0, started.value {
                phase.set(1)
                box.value?.clearSurface(ifMatches: testSurface)
            } else if phase.value == 1 {
                phase.set(2)
                gate.signal()
            }
        }
        box.set(session)
        defer { box.set(nil) }
        session.setSurface(testSurface)

        session.receive("first")
        if hasMore { session.receive("second") }

        #expect(session.waitForPendingOutput() == !hasMore)
        #expect(log.value == ["first"])
        #expect(session.currentSurface == nil)

        session.setSurface(testSurface)
        #expect(session.waitForPendingOutput())
        #expect(log.value == (hasMore ? ["first", "second"] : ["first"]))
    }

    /// Each parse queues more, so the queue is never empty: the wait covers
    /// only what was queued when it began.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func `output that keeps coming does not hold the wait`(_ replays: Bool, _ onMainThread: Bool) async {
        let log = Locked<[String]>([])
        let stopped = Locked(false)
        let box = Locked<InMemoryTerminalSession?>(nil)
        let session = makeSession { text in
            log.update { $0.append(text) }
            guard !stopped.value, let session = box.value else { return }
            if replays, text != "more replay" {
                session.receiveReplay(Data("more replay".utf8))
            } else {
                session.receive("more")
            }
        }
        box.set(session)
        session.setSurface(testSurface)

        if replays {
            session.receiveReplay(Data("first".utf8))
        } else {
            session.receive("first")
        }
        let done: Bool = if onMainThread {
            session.waitForPendingOutput()
        } else {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: session.waitForPendingOutput()) }
            }
        }

        #expect(done)
        #expect(log.value.first == "first")
        stopped.set(true)
        box.set(nil)
        #expect(session.waitForPendingOutput())
    }

    private func makeSession(
        parse: @escaping @Sendable (String) -> Void,
        tick: @escaping @Sendable () -> Void = {},
    ) -> InMemoryTerminalSession {
        InMemoryTerminalSession(
            write: { _ in },
            resize: { _ in },
            surfaceWrite: { _, data in parse(String(decoding: data, as: UTF8.self)) },
            tick: { _ in tick() },
        )
    }
}

private nonisolated var testSurface: ghostty_surface_t {
    UnsafeMutableRawPointer(bitPattern: 0x300)!
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        lock.withLock { storage }
    }

    func set(_ value: Value) {
        lock.withLock { storage = value }
    }

    func update(_ body: (inout Value) -> Void) {
        lock.withLock { body(&storage) }
    }
}
