import Foundation
import GhosttyKit
@testable import GhosttyTerminal
import Testing

/// `receiveReplay` feeds bytes the terminal has seen before. They are parsed
/// like any output, in their place among the live writes, through the entry
/// that drops the replies their queries would trigger.
struct InMemoryTerminalSessionReplayTests {
    @Test
    func `a replay keeps its place among live writes and takes the replay entry`() {
        let events = LockedValues<String>()
        let session = makeSession(events)
        session.setSurface(testSurface(0x110))

        session.receive("before")
        session.receiveReplay(Data("history".utf8))
        session.receive("after")
        session.finish(exitCode: 0, runtimeMilliseconds: 0)
        #expect(session.waitForPendingOutput())

        #expect(events.values == ["write:before", "replay:history", "write:after", "exit:0"])
    }

    @Test
    func `an empty replay queues nothing`() {
        let events = LockedValues<String>()
        let session = makeSession(events)
        session.setSurface(testSurface(0x120))

        session.receiveReplay(Data())
        #expect(session.pendingOutputByteCount == 0)
        #expect(session.waitForPendingOutput())
        #expect(events.values.isEmpty)
    }

    /// With no surface the live output is capped at 1 MiB, oldest bytes
    /// first. A replay waiting there is neither cut nor counted against the
    /// cap, and the live bytes on either side of it stay separate writes.
    @Test
    func `a replay received with no surface waits whole for the next one`() {
        let events = LockedValues<String>()
        let sizes = LockedValues<Int>()
        let session = InMemoryTerminalSession(
            write: { _ in },
            resize: { _ in },
            surfaceWrite: { _, data in
                events.append("write")
                sizes.append(data.count)
            },
            surfaceReplay: { _, data in
                events.append("replay")
                sizes.append(data.count)
            },
        )
        let replay = Data(repeating: 0x72, count: 3 << 20)

        session.receive(Data(repeating: 0x61, count: 512))
        session.receiveReplay(replay)
        session.receive(Data(repeating: 0x62, count: 512))
        #expect(session.pendingOutputByteCount == replay.count + 1024)

        session.setSurface(testSurface(0x130))
        #expect(session.waitForPendingOutput())

        #expect(events.values == ["write", "replay", "write"])
        #expect(sizes.values == [512, replay.count, 512])
        #expect(session.pendingOutputByteCount == 0)
    }

    /// A host pausing its transport on the backlog handler has to hear about
    /// a replay too: it is as many bytes ahead of the parser as live output.
    @Test
    func `a queued replay counts towards the backlog`() {
        let gate = DispatchSemaphore(value: 0)
        let backlog = LockedValues<Bool>()
        let session = InMemoryTerminalSession(
            write: { _ in },
            resize: { _ in },
            surfaceWrite: { _, _ in gate.wait() },
        )
        session.setOutputBacklogHandler(highWater: 4096, lowWater: 1024) { backlog.append($0) }
        session.setSurface(testSurface(0x140))

        session.receive("x")
        session.receiveReplay(Data(repeating: 0x72, count: 8192))
        #expect(backlog.values == [true])
        #expect(session.pendingOutputByteCount >= 8192)

        gate.signal()
        gate.signal()
        #expect(session.waitForPendingOutput())
        #expect(backlog.values == [true, false])
    }
}

/// `discardPendingOutput` is for a host about to replace the screen: what
/// the surface has not started parsing is dropped, not parsed and then
/// overwritten.
struct InMemoryTerminalSessionDiscardTests {
    @Test
    func `discarding drops what is queued and spares the write in flight and the exit`() {
        let writeStarted = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let events = LockedValues<String>()
        let session = InMemoryTerminalSession(
            write: { _ in },
            resize: { _ in },
            surfaceWrite: { _, data in
                let text = String(decoding: data, as: UTF8.self)
                events.append("write:" + text)
                if text == "in flight" {
                    writeStarted.signal()
                    gate.wait()
                }
            },
            surfaceReplay: { _, data in
                events.append("replay:" + String(decoding: data, as: UTF8.self))
            },
            processExit: { _, exitCode, _ in
                events.append("exit:\(exitCode)")
            },
        )
        session.setSurface(testSurface(0x150))

        session.receive("in flight")
        #expect(writeStarted.wait(timeout: .now() + 10) == .success)
        session.receive("queued")
        session.receiveReplay(Data("stale".utf8))
        session.finish(exitCode: 4, runtimeMilliseconds: 0)

        #expect(session.discardPendingOutput() == 11)
        #expect(session.pendingOutputByteCount == 0)

        session.receiveReplay(Data("fresh".utf8))
        gate.signal()
        #expect(session.waitForPendingOutput())

        #expect(events.values == ["write:in flight", "exit:4", "replay:fresh"])
    }

    @Test
    func `discarding output that waits for a surface leaves nothing for the next one`() {
        let events = LockedValues<String>()
        let session = makeSession(events)

        session.receive(Data(repeating: 0x61, count: 3 << 20))
        session.receiveReplay(Data("stale".utf8))
        #expect(session.discardPendingOutput() == (1 << 20) + 5)
        #expect(session.discardPendingOutput() == 0)

        session.receive("live")
        session.setSurface(testSurface(0x160))
        #expect(session.waitForPendingOutput())

        #expect(events.values == ["write:live"])
    }

    /// A host that paused its transport on the backlog handler resumes it
    /// when the backlog is thrown away, not only when it is parsed.
    @Test
    func `discarding a backlog reports low water`() {
        let backlog = LockedValues<Bool>()
        let session = InMemoryTerminalSession(
            write: { _ in },
            resize: { _ in },
            surfaceWrite: { _, _ in },
        )
        session.setOutputBacklogHandler(highWater: 4096, lowWater: 1024) { backlog.append($0) }

        session.receive(Data(repeating: 0x61, count: 8192))
        #expect(backlog.values == [true])
        session.discardPendingOutput()
        #expect(backlog.values == [true, false])
    }
}

/// The same bytes through both entries of a real surface: the queries are
/// answered when they arrive live and not when they are replayed, and the
/// text between them reaches the screen either way.
@MainActor
struct InMemoryTerminalSessionReplaySurfaceTests {
    /// Cursor position, colour and status queries. Device attributes are
    /// left out: `drain` asks for those itself to mark the end of the
    /// outbound bytes.
    private static let history = "replayed\u{1B}[6n\u{1B}]11;?\u{07}\u{1B}[5n"

    @Test(.timeLimit(.minutes(1)))
    func `queries received live are answered`() async {
        let harness = await GhosttySurfaceHarness.make()
        defer { harness.tearDown() }

        _ = await harness.takeOutbound()
        harness.session.receive(Data(Self.history.utf8))
        harness.session.waitForPendingOutput()
        let outbound = await harness.drain()

        #expect(outbound.count(of: "\u{1B}[1;9R") == 1)
        #expect(outbound.count(of: "\u{1B}[0n") == 1)
        #expect(firstLine(of: harness).hasPrefix("replayed"))
    }

    @Test(.timeLimit(.minutes(1)))
    func `queries in a replay are parsed and not answered`() async {
        let harness = await GhosttySurfaceHarness.make()
        defer { harness.tearDown() }

        _ = await harness.takeOutbound()
        harness.session.receiveReplay(Data(Self.history.utf8))
        harness.session.waitForPendingOutput()
        let outbound = await harness.drain()

        #expect(outbound.isEmpty)
        #expect(firstLine(of: harness).hasPrefix("replayed"))
    }

    private func firstLine(of harness: GhosttySurfaceHarness) -> String {
        harness.session.readViewportText()?
            .components(separatedBy: "\n").first ?? ""
    }
}

private func makeSession(_ events: LockedValues<String>) -> InMemoryTerminalSession {
    InMemoryTerminalSession(
        write: { _ in },
        resize: { _ in },
        surfaceWrite: { _, data in
            events.append("write:" + String(decoding: data, as: UTF8.self))
        },
        surfaceReplay: { _, data in
            events.append("replay:" + String(decoding: data, as: UTF8.self))
        },
        processExit: { _, exitCode, _ in
            events.append("exit:\(exitCode)")
        },
    )
}

private func testSurface(_ address: Int) -> ghostty_surface_t {
    UnsafeMutableRawPointer(bitPattern: address)!
}

private final class LockedValues<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}

/// Bells and desktop notifications in a replay rang when the output was
/// live. The gate that drops them is raised before a replay is parsed and
/// lowered after the tick that delivers what it raised, each on the main
/// thread right after a tick, so live output on either side is never gated.
@MainActor
struct InMemoryTerminalSessionReplayAlertTests {
    @Test
    func `a replay is parsed with alerts suppressed and the writes around it are not`() {
        let (session, events) = makeAlertSession()
        session.setSurface(testSurface(0x210))

        session.receive("before")
        session.receiveReplay(Data("history".utf8))
        session.receive("after")
        #expect(session.waitForPendingOutput())

        let values = events.values
        #expect(values.filter { !$0.hasPrefix("tick") } == [
            "write:before(false)", "replay:history(true)", "write:after(false)",
        ])
        let replay = values.firstIndex(of: "replay:history(true)") ?? 0
        let after = values.firstIndex(of: "write:after(false)") ?? 0
        #expect(values[..<replay].contains("tick(false)"))
        #expect(values[replay ..< after].contains("tick(true)"))
        #expect(!session.suppressesReplayedAlerts)
    }

    @Test
    func `back-to-back replays share one suppression`() {
        let (session, events) = makeAlertSession()
        session.setSurface(testSurface(0x220))

        session.receiveReplay(Data("one".utf8))
        session.receiveReplay(Data("two".utf8))
        session.receive("live")
        #expect(session.waitForPendingOutput())

        let values = events.values
        #expect(values.filter { !$0.hasPrefix("tick") } == [
            "replay:one(true)", "replay:two(true)", "write:live(false)",
        ])
        let one = values.firstIndex(of: "replay:one(true)") ?? 0
        let two = values.firstIndex(of: "replay:two(true)") ?? 0
        #expect(!values[one ..< two].contains("tick(false)"))
        #expect(!session.suppressesReplayedAlerts)
    }

    @Test
    func `alerts are released when the replay is the last thing queued`() {
        let (session, events) = makeAlertSession()
        session.setSurface(testSurface(0x230))

        session.receiveReplay(Data("history".utf8))
        #expect(session.waitForPendingOutput())

        #expect(events.values.filter { !$0.hasPrefix("tick") } == ["replay:history(true)"])
        #expect(events.values.last == "tick(true)")
        #expect(!session.suppressesReplayedAlerts)
    }

    @Test
    func `a replay discarded before it is parsed leaves alerts on`() {
        let writeStarted = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let (session, events) = makeAlertSession { text in
            if text == "in flight" {
                writeStarted.signal()
                gate.wait()
            }
        }
        session.setSurface(testSurface(0x240))

        session.receive("in flight")
        #expect(writeStarted.wait(timeout: .now() + 10) == .success)
        session.receiveReplay(Data("stale".utf8))
        session.discardPendingOutput()
        gate.signal()
        #expect(session.waitForPendingOutput())

        #expect(!events.values.contains { $0.hasPrefix("replay") })
        #expect(!session.suppressesReplayedAlerts)
    }

    @Test
    func `a replay waiting for a surface is suppressed once a surface parses it`() {
        let (session, events) = makeAlertSession()

        session.receiveReplay(Data("history".utf8))
        #expect(!session.waitForPendingOutput())
        #expect(events.values.isEmpty)
        #expect(!session.suppressesReplayedAlerts)

        session.setSurface(testSurface(0x250))
        #expect(session.waitForPendingOutput())

        #expect(events.values.contains("replay:history(true)"))
        #expect(!session.suppressesReplayedAlerts)
    }

    @Test
    func `unseen alerts are delivered at the release hop, after the replay's tick and before later writes`() {
        let (session, events) = makeAlertSession()
        recordUnseen(session, events)
        session.setSurface(testSurface(0x260))

        session.receiveReplay(Data("old\u{07}new\u{07}".utf8), unseenFrom: 4)
        session.receive("after")
        #expect(session.waitForPendingOutput())

        let values = events.values
        let replay = values.firstIndex(of: "replay:old\u{07}new\u{07}(true)")
        let unseen = values.firstIndex(of: "unseen:bell")
        let after = values.firstIndex(of: "write:after(false)")
        #expect(replay != nil && unseen != nil && after != nil)
        if let replay, let unseen, let after {
            #expect(replay < unseen && unseen < after)
            #expect(values[replay ..< unseen].contains("tick(true)"))
        }
        #expect(values.filter { $0.hasPrefix("unseen") } == ["unseen:bell"])
    }

    @Test
    func `a replay with no unseen part delivers nothing`() {
        let (session, events) = makeAlertSession()
        recordUnseen(session, events)
        session.setSurface(testSurface(0x270))

        session.receiveReplay(Data("old\u{07}".utf8))
        session.receiveReplay(Data("seen\u{07}".utf8), unseenFrom: 5)
        #expect(session.waitForPendingOutput())

        #expect(!events.values.contains { $0.hasPrefix("unseen") })
    }

    @Test
    func `back-to-back unseen replays deliver one merged set`() {
        let (session, events) = makeAlertSession()
        recordUnseen(session, events)
        session.setSurface(testSurface(0x280))

        session.receiveReplay(Data("\u{07}\u{1B}]9;one\u{07}".utf8), unseenFrom: 0)
        session.receiveReplay(Data("\u{1B}]9;two\u{07}\u{07}".utf8), unseenFrom: 0)
        #expect(session.waitForPendingOutput())

        #expect(events.values.filter { $0.hasPrefix("unseen") } == ["unseen:notification(two),bell"])
    }

    @Test
    func `a discarded unseen replay delivers nothing`() {
        let writeStarted = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let (session, events) = makeAlertSession { text in
            if text == "in flight" {
                writeStarted.signal()
                gate.wait()
            }
        }
        recordUnseen(session, events)
        session.setSurface(testSurface(0x290))

        session.receive("in flight")
        #expect(writeStarted.wait(timeout: .now() + 10) == .success)
        session.receiveReplay(Data("new\u{07}".utf8), unseenFrom: 0)
        session.discardPendingOutput()
        gate.signal()
        #expect(session.waitForPendingOutput())

        #expect(!events.values.contains { $0.hasPrefix("unseen") })
    }

    @Test
    func `an unseen offset past a skipped string payload is shifted`() {
        let (session, events) = makeAlertSession()
        recordUnseen(session, events)
        session.setSurface(testSurface(0x2A0))
        session.receive("\u{1B}]1337;File=inline=1:QUJD")
        #expect(session.waitForPendingOutput())

        session.setSurface(testSurface(0x2B0))
        // "REVG\u{07}" ends the old payload and is dropped; the bell at
        // index 6 is before the boundary, the notification after it.
        session.receiveReplay(Data("REVG\u{07}a\u{07}b\u{1B}]9;new\u{07}".utf8), unseenFrom: 8)
        #expect(session.waitForPendingOutput())

        #expect(events.values.filter { $0.hasPrefix("unseen") } == ["unseen:notification(new)"])
    }

    private func recordUnseen(_ session: InMemoryTerminalSession, _ events: LockedValues<String>) {
        session.unseenAlertHandler = { alerts in
            let names = alerts.alerts.map { alert in
                switch alert {
                case .bell: "bell"
                case let .notification(_, body): "notification(\(body))"
                }
            }
            events.append("unseen:\(names.joined(separator: ","))")
        }
    }

    private func makeAlertSession(
        onWrite: @escaping @Sendable (String) -> Void = { _ in },
    ) -> (InMemoryTerminalSession, LockedValues<String>) {
        let events = LockedValues<String>()
        let box = SessionBox()
        let session = InMemoryTerminalSession(
            write: { _ in },
            resize: { _ in },
            surfaceWrite: { _, data in
                let text = String(decoding: data, as: UTF8.self)
                events.append("write:\(text)(\(box.suppressed))")
                onWrite(text)
            },
            surfaceReplay: { _, data in
                events.append("replay:\(String(decoding: data, as: UTF8.self))(\(box.suppressed))")
            },
            tick: { _ in
                events.append("tick(\(box.suppressed))")
            },
        )
        box.session = session
        return (session, events)
    }
}

private final class SessionBox: @unchecked Sendable {
    weak var session: InMemoryTerminalSession?

    var suppressed: Bool {
        session?.suppressesReplayedAlerts ?? false
    }
}
