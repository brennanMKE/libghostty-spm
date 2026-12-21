import Foundation
@testable import GhosttyTerminal
import Testing

/// The bells and notifications in the part of a replay the viewer never
/// saw, found by following escape and string state from the replay's start.
struct InMemoryTerminalAlertScannerTests {
    private func scan(_ text: String, from start: Int) -> [InMemoryTerminalUnseenAlerts.Alert] {
        InMemoryTerminalAlertScanner.alerts(in: Data(text.utf8), from: start).alerts
    }

    @Test
    func `a BEL past the boundary is a bell`() {
        #expect(scan("old new\u{07}", from: 4) == [.bell])
    }

    @Test
    func `a BEL before the boundary is not reported`() {
        #expect(scan("old\u{07} new", from: 4).isEmpty)
    }

    @Test
    func `a BEL that ends an OSC is not a bell`() {
        #expect(scan("\u{1B}]0;title\u{07}", from: 0).isEmpty)
    }

    @Test
    func `OSC 9 with BEL and with ST terminators is a notification`() {
        #expect(scan("\u{1B}]9;one\u{07}", from: 0) == [.notification(title: "", body: "one")])
        #expect(scan("\u{1B}]9;two\u{1B}\\", from: 0) == [.notification(title: "", body: "two")])
    }

    @Test
    func `OSC 9 progress and other ConEmu sub-commands are not notifications`() {
        #expect(scan("\u{1B}]9;4;1;50\u{07}", from: 0).isEmpty)
        #expect(scan("\u{1B}]9;1;100\u{07}", from: 0).isEmpty)
        #expect(scan("\u{1B}]9;4\u{07}", from: 0).isEmpty)
    }

    @Test
    func `OSC 777 notify carries its title and body`() {
        #expect(scan("\u{1B}]777;notify;Claude;waiting; for input\u{07}", from: 0)
            == [.notification(title: "Claude", body: "waiting; for input")])
    }

    @Test
    func `an OSC begun before the boundary and ended after it counts`() {
        let text = "\u{1B}]9;split\u{07}"
        #expect(scan(text, from: 4) == [.notification(title: "", body: "split")])
        #expect(scan("\u{1B}]9;done\u{07}tail", from: 10).isEmpty)
    }

    @Test
    func `a BEL inside a DCS or APC payload is not a bell`() {
        #expect(scan("\u{1B}Pq\u{07}data\u{1B}\\", from: 0).isEmpty)
        #expect(scan("\u{1B}_G\u{07}a=T\u{1B}\\", from: 0).isEmpty)
        #expect(scan("\u{1B}_G\u{1B}\\\u{07}", from: 0) == [.bell])
    }

    @Test
    func `CAN aborts an OSC and the payload is not a notification`() {
        #expect(scan("\u{1B}]9;gone\u{18}\u{07}", from: 0) == [.bell])
    }

    @Test
    func `an OSC longer than the cap is ignored`() {
        let long = String(repeating: "x", count: InMemoryTerminalAlertScanner.payloadLimit + 10)
        #expect(scan("\u{1B}]9;\(long)\u{07}", from: 0).isEmpty)
        #expect(scan("\u{1B}]9;\(long)\u{07}\u{1B}]9;short\u{07}", from: 0)
            == [.notification(title: "", body: "short")])
    }

    @Test
    func `merge keeps one bell and the last notification in order`() {
        var alerts = InMemoryTerminalUnseenAlerts([.bell, .notification(title: "", body: "a")])
        alerts.merge(InMemoryTerminalUnseenAlerts([.notification(title: "", body: "b"), .bell]))
        #expect(alerts.alerts == [.notification(title: "", body: "b"), .bell])
        #expect(scan("\u{07}\u{1B}]9;a\u{07}\u{07}\u{1B}]9;b\u{07}", from: 0)
            == [.bell, .notification(title: "", body: "b")])
    }
}
