import Foundation
import GhosttyKit
@testable import GhosttyTerminal
import Testing

/// A surface built after another one stopped inside a control string starts
/// its parser in ground state; the rest of that payload must not reach it as
/// text.
struct InMemoryTerminalSessionStringTrackerTests {
    @Test
    func `a new surface skips the rest of an APC payload the old one stopped in`() {
        let events = LockedValues<String>()
        let session = makeSession(events)
        session.setSurface(testSurface(0x210))
        session.receive("\u{1B}_Ga=T,m=1;QUJD")
        #expect(session.waitForPendingOutput())

        session.setSurface(testSurface(0x220))
        session.receive("REVG\u{1B}\\\u{1B}_Gm=0;R0hJ\u{1B}\\prompt$ ")
        #expect(session.waitForPendingOutput())

        #expect(events.values == [
            "write@210:\u{1B}_Ga=T,m=1;QUJD",
            "write@220:\u{1B}\\\u{1B}_Gm=0;R0hJ\u{1B}\\prompt$ ",
        ])
    }

    @Test
    func `the skip carries across writes until the payload ends`() {
        let events = LockedValues<String>()
        let session = makeSession(events)
        session.setSurface(testSurface(0x230))
        session.receive("\u{1B}]1337;File=inline=1:QUJD")
        #expect(session.waitForPendingOutput())

        session.setSurface(nil)
        session.receive("REVG")
        session.receiveReplay(Data("R0hJ\u{07}prompt$ ".utf8))
        session.setSurface(testSurface(0x240))
        #expect(session.waitForPendingOutput())

        #expect(events.values == [
            "write@230:\u{1B}]1337;File=inline=1:QUJD",
            "replay@240:prompt$ ",
        ])
    }

    /// BEL ends an OSC only; inside an APC it is payload.
    @Test
    func `BEL does not end an APC payload`() {
        let events = LockedValues<String>()
        let session = makeSession(events)
        session.setSurface(testSurface(0x250))
        session.receive("\u{1B}_Gm=1;QUJD")
        #expect(session.waitForPendingOutput())

        session.setSurface(testSurface(0x260))
        session.receive("RE\u{07}VG\u{1B}\\ok")
        #expect(session.waitForPendingOutput())

        #expect(events.values == [
            "write@250:\u{1B}_Gm=1;QUJD",
            "write@260:\u{1B}\\ok",
        ])
    }

    /// The unchanged path: a surface that stopped in ground state, and a
    /// payload that ended before the rebuild, hand everything over.
    @Test
    func `a rebuild outside a string drops nothing`() {
        let events = LockedValues<String>()
        let session = makeSession(events)
        session.setSurface(testSurface(0x270))
        session.receive("\u{1B}_Gm=0;QUJD\u{1B}\\half")
        #expect(session.waitForPendingOutput())

        session.setSurface(testSurface(0x280))
        session.receive("line\u{1B}[0m")
        #expect(session.waitForPendingOutput())

        #expect(events.values == [
            "write@270:\u{1B}_Gm=0;QUJD\u{1B}\\half",
            "write@280:line\u{1B}[0m",
        ])
    }

    /// 0x9C is a UTF-8 continuation byte here, never an 8-bit ST.
    @Test
    func `0x9C does not end a payload`() {
        let events = LockedValues<String>()
        let session = makeSession(events)
        session.setSurface(testSurface(0x290))
        session.receive("\u{1B}]2;")
        #expect(session.waitForPendingOutput())

        session.setSurface(testSurface(0x2A0))
        session.receive("\u{271C}title\u{07}after")
        #expect(session.waitForPendingOutput())

        #expect(events.values == [
            "write@290:\u{1B}]2;",
            "write@2a0:after",
        ])
    }
}

private func makeSession(_ events: LockedValues<String>) -> InMemoryTerminalSession {
    InMemoryTerminalSession(
        write: { _ in },
        resize: { _ in },
        surfaceWrite: { surface, data in
            events.append("write@\(String(Int(bitPattern: surface), radix: 16)):" + String(decoding: data, as: UTF8.self))
        },
        surfaceReplay: { surface, data in
            events.append("replay@\(String(Int(bitPattern: surface), radix: 16)):" + String(decoding: data, as: UTF8.self))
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
