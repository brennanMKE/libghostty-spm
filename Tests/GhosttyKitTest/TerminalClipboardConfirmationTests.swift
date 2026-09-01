import Foundation
import GhosttyKit
@testable import GhosttyTerminal
import Testing

/// Covers the sharpest correctness hazard in the clipboard-confirmation
/// port: "exactly one of complete/deny must fire for every request." A
/// prompt dismissed by a Pane closing, a Session closing, or a Window
/// tearing down must still resolve to a deny, or the requesting program
/// hangs forever — see `TerminalSurfaceCoordinator.tearDownSurface` and
/// `TerminalCallbackBridge.denyAllPendingClipboardRequests()`.
@MainActor
struct TerminalClipboardConfirmationTests {
    private final class RecordingClipboardDelegate: TerminalSurfaceClipboardConfirmDelegate {
        var lastRequest: TerminalClipboardConfirmRequest?
        var lastDecide: ((TerminalClipboardReadDecision) -> Void)?

        func terminalDidRequestClipboardReadConfirmation(
            _ request: TerminalClipboardConfirmRequest,
            decide: @escaping (TerminalClipboardReadDecision) -> Void
        ) {
            lastRequest = request
            lastDecide = decide
        }
    }

    private func withConfirmRequest<R>(
        name: String?,
        canRemember: Bool,
        _ body: (UnsafePointer<ghostty_clipboard_confirm_s>) -> R
    ) -> R {
        let namePtr: UnsafePointer<CChar>? = name.flatMap { value in
            strdup(value).map { UnsafePointer($0) }
        }
        defer { namePtr.map { free(UnsafeMutableRawPointer(mutating: $0)) } }

        var confirm = ghostty_clipboard_confirm_s(
            contents: nil,
            contents_len: 0,
            available: nil,
            available_len: 0,
            name: namePtr,
            can_remember: canRemember
        )
        return withUnsafePointer(to: &confirm) { body($0) }
    }

    @Test
    func unresolvedConfirmationDeniesExactlyOnceAtTeardown() {
        let bridge = TerminalCallbackBridge()
        let delegate = RecordingClipboardDelegate()
        bridge.delegate = delegate

        var resolutions: [(ptr: UnsafeMutableRawPointer, allowed: Bool)] = []
        bridge.debugClipboardResolutionHook = { ptr, decision in
            switch decision {
            case .deny: resolutions.append((ptr, false))
            case .allow: resolutions.append((ptr, true))
            }
        }

        let statePtr = UnsafeMutableRawPointer(bitPattern: 0xdead_beef)!
        withConfirmRequest(name: "curl", canRemember: true) { confirmPtr in
            terminalControllerConfirmReadClipboardCallback(
                userdata: Unmanaged.passUnretained(bridge).toOpaque(),
                confirm: confirmPtr,
                statePtr: statePtr,
                request: GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ
            )
        }

        // The delegate was asked, but hasn't answered yet — the dialog is
        // still "open" from the host's point of view.
        #expect(delegate.lastRequest?.name == "curl")
        #expect(delegate.lastRequest?.canRemember == true)
        #expect(bridge.pendingClipboardRequestCount == 1)
        #expect(resolutions.isEmpty)

        // The owning Pane/Session/Window tears down before the user answers.
        bridge.denyAllPendingClipboardRequests()

        #expect(bridge.pendingClipboardRequestCount == 0)
        #expect(resolutions.count == 1)
        #expect(resolutions.first?.ptr == statePtr)
        #expect(resolutions.first?.allowed == false)

        // The dialog answers late, after teardown already denied. This must
        // be a no-op, not a second resolution of the same request.
        delegate.lastDecide?(.allow(remember: true))

        #expect(resolutions.count == 1)
    }

    @Test
    func confirmationWithNoDelegateInstalledDeniesImmediately() {
        let bridge = TerminalCallbackBridge()
        // No delegate installed — the host has no way to ask the user.

        var resolutions: [TerminalClipboardReadDecision] = []
        bridge.debugClipboardResolutionHook = { _, decision in resolutions.append(decision) }

        let statePtr = UnsafeMutableRawPointer(bitPattern: 0xfeed_face)!
        withConfirmRequest(name: nil, canRemember: false) { confirmPtr in
            terminalControllerConfirmReadClipboardCallback(
                userdata: Unmanaged.passUnretained(bridge).toOpaque(),
                confirm: confirmPtr,
                statePtr: statePtr,
                request: GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ
            )
        }

        guard case .deny = resolutions.first else {
            Issue.record("expected an immediate deny with no delegate installed, got \(resolutions)")
            return
        }
        #expect(resolutions.count == 1)
        #expect(bridge.pendingClipboardRequestCount == 0)
    }

    @Test
    func resolvingThroughTheDelegateAnswersOnceAndClearsThePendingSet() {
        let bridge = TerminalCallbackBridge()
        let delegate = RecordingClipboardDelegate()
        bridge.delegate = delegate

        var resolutions: [TerminalClipboardReadDecision] = []
        bridge.debugClipboardResolutionHook = { _, decision in resolutions.append(decision) }

        let statePtr = UnsafeMutableRawPointer(bitPattern: 0xc0ffee)!
        withConfirmRequest(name: "ssh", canRemember: true) { confirmPtr in
            terminalControllerConfirmReadClipboardCallback(
                userdata: Unmanaged.passUnretained(bridge).toOpaque(),
                confirm: confirmPtr,
                statePtr: statePtr,
                request: GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ
            )
        }

        #expect(bridge.pendingClipboardRequestCount == 1)
        delegate.lastDecide?(.allow(remember: true))

        #expect(bridge.pendingClipboardRequestCount == 0)
        guard case let .allow(remember) = resolutions.first else {
            Issue.record("expected an allow decision, got \(resolutions)")
            return
        }
        #expect(remember == true)
        #expect(resolutions.count == 1)

        // A duplicate answer from a misbehaving caller must not resolve
        // again — same guarantee as the teardown/late-answer race above.
        delegate.lastDecide?(.deny)
        #expect(resolutions.count == 1)
    }
}
