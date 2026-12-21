import Foundation
import GhosttyKit
@testable import GhosttyTerminal
import Testing

/// A real surface: the bells and desktop notifications in a replay reach no
/// delegate, and live ones queued right behind the replay still do.
///
/// Ghostty itself swallows a bell or a notification that follows another
/// of its kind within a short window, dropped here or not, so each test
/// raises at most one of each.
@MainActor
struct InMemoryTerminalSessionReplayAlertSurfaceTests {
    @Test(.timeLimit(.minutes(1)))
    func `a replayed bell and desktop notification reach no delegate`() async {
        let (harness, recorder) = await makeHarness()
        defer { harness.tearDown() }

        harness.session.receiveReplay(Data("\u{07}\u{1B}]9;replayed\u{07}".utf8))
        harness.session.waitForPendingOutput()
        harness.coordinator.controller?.tick()

        #expect(recorder.bells == 0)
        #expect(recorder.notifications.isEmpty)
        #expect(!harness.session.suppressesReplayedAlerts)
    }

    @Test(.timeLimit(.minutes(1)))
    func `a bell written right after a replay rings`() async {
        let (harness, recorder) = await makeHarness()
        defer { harness.tearDown() }

        harness.session.receiveReplay(Data("\u{1B}]9;old\u{07}".utf8))
        harness.session.receive(Data("\u{07}".utf8))
        harness.session.waitForPendingOutput()
        harness.coordinator.controller?.tick()

        #expect(recorder.bells == 1)
        #expect(recorder.notifications.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `a notification written right after a replay is shown`() async {
        let (harness, recorder) = await makeHarness()
        defer { harness.tearDown() }

        harness.session.receiveReplay(Data("\u{07}".utf8))
        harness.session.receive(Data("\u{1B}]9;live\u{07}".utf8))
        harness.session.waitForPendingOutput()
        harness.coordinator.controller?.tick()

        #expect(recorder.bells == 0)
        #expect(recorder.notifications == ["live"])
    }

    @Test(.timeLimit(.minutes(1)))
    func `unseen alerts ring after a seen alert in the same replay`() async {
        let (harness, recorder) = await makeHarness()
        defer { harness.tearDown() }

        let seen = "\u{07}\u{1B}]9;old\u{07}"
        let data = Data((seen + "\u{1B}]9;new\u{07}\u{07}").utf8)
        harness.session.receiveReplay(data, unseenFrom: seen.utf8.count)
        harness.session.waitForPendingOutput()
        harness.coordinator.controller?.tick()

        #expect(recorder.bells == 1)
        #expect(recorder.notifications == ["new"])
    }

    @Test(.timeLimit(.minutes(1)))
    func `a replay with nothing unseen stays quiet`() async {
        let (harness, recorder) = await makeHarness()
        defer { harness.tearDown() }

        let data = Data("\u{07}\u{1B}]9;old\u{07}\u{1B}]9;new\u{07}\u{07}".utf8)
        harness.session.receiveReplay(data, unseenFrom: data.count)
        harness.session.waitForPendingOutput()
        harness.coordinator.controller?.tick()

        #expect(recorder.bells == 0)
        #expect(recorder.notifications.isEmpty)
    }

    private func makeHarness() async -> (GhosttySurfaceHarness, AlertRecorder) {
        let harness = await GhosttySurfaceHarness.make()
        let recorder = AlertRecorder()
        harness.coordinator.delegate = recorder
        return (harness, recorder)
    }
}

@MainActor
private final class AlertRecorder: TerminalSurfaceBellDelegate, TerminalSurfaceDesktopNotificationDelegate {
    var bells = 0
    var notifications: [String] = []

    func terminalDidRingBell() {
        bells += 1
    }

    func terminalDidRequestDesktopNotification(title _: String, body: String) {
        notifications.append(body)
    }
}
