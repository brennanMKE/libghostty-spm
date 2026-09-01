//
//  TerminalSurfaceViewDelegate.swift
//  libghostty-spm
//
//  Created by Lakr233 on 2026/3/16.
//

import CoreGraphics
import Foundation
import GhosttyKit

@MainActor
public protocol TerminalSurfaceViewDelegate: AnyObject {}

@MainActor
public protocol TerminalSurfaceTitleDelegate: TerminalSurfaceViewDelegate {
    func terminalDidChangeTitle(_ title: String)
}

@MainActor
public protocol TerminalSurfaceGridResizeDelegate: TerminalSurfaceViewDelegate {
    func terminalDidResize(_ size: TerminalGridMetrics)
}

@MainActor
public protocol TerminalSurfaceResizeDelegate: TerminalSurfaceViewDelegate {
    func terminalDidResize(columns: Int, rows: Int)
}

@MainActor
public protocol TerminalSurfaceFocusDelegate: TerminalSurfaceViewDelegate {
    func terminalDidChangeFocus(_ focused: Bool)
}

@MainActor
public protocol TerminalSurfaceBellDelegate: TerminalSurfaceViewDelegate {
    func terminalDidRingBell()
}

@MainActor
public protocol TerminalSurfaceCloseDelegate: TerminalSurfaceViewDelegate {
    func terminalDidClose(processAlive: Bool)
}

// MARK: - Extended action delegates

/// State of an OSC 9;4 / DECSET progress report.
public enum TerminalProgressState: Sendable {
    case remove
    case set
    case error
    case indeterminate
    case pause

    init?(_ raw: ghostty_action_progress_report_state_e) {
        switch raw {
        case GHOSTTY_PROGRESS_STATE_REMOVE: self = .remove
        case GHOSTTY_PROGRESS_STATE_SET: self = .set
        case GHOSTTY_PROGRESS_STATE_ERROR: self = .error
        case GHOSTTY_PROGRESS_STATE_INDETERMINATE: self = .indeterminate
        case GHOSTTY_PROGRESS_STATE_PAUSE: self = .pause
        default: return nil
        }
    }
}

/// OSC 9;4 progress report (state + 0-100 percent, nil percent when the
/// emitter didn't provide one — e.g. INDETERMINATE / REMOVE).
@MainActor
public protocol TerminalSurfaceProgressReportDelegate: TerminalSurfaceViewDelegate {
    func terminalDidReportProgress(state: TerminalProgressState, percent: Int?)
}

/// Fires when a shell-integration-aware command exits. `exitCode` is nil
/// when not reported; `duration` is the wall clock in nanoseconds.
@MainActor
public protocol TerminalSurfaceCommandFinishedDelegate: TerminalSurfaceViewDelegate {
    func terminalDidFinishCommand(exitCode: Int?, durationNanos: UInt64)
}

/// OSC 9 (iTerm2) / OSC 777 (rxvt-unicode) desktop notification.
/// Empty title/body surface as empty strings rather than nil.
@MainActor
public protocol TerminalSurfaceDesktopNotificationDelegate: TerminalSurfaceViewDelegate {
    func terminalDidRequestDesktopNotification(title: String, body: String)
}

public enum TerminalOpenURLKind: Sendable {
    case unknown
    case text
    case html

    init(_ raw: ghostty_action_open_url_kind_e) {
        switch raw {
        case GHOSTTY_ACTION_OPEN_URL_KIND_TEXT: self = .text
        case GHOSTTY_ACTION_OPEN_URL_KIND_HTML: self = .html
        default: self = .unknown
        }
    }
}

/// User activated (cmd-clicked) a hyperlink inside the terminal grid.
@MainActor
public protocol TerminalSurfaceOpenURLDelegate: TerminalSurfaceViewDelegate {
    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind)
}

/// Mouse hovered over a recognized hyperlink. nil = hover ended / link lost.
@MainActor
public protocol TerminalSurfaceHoverLinkDelegate: TerminalSurfaceViewDelegate {
    func terminalDidUpdateHoverLink(_ url: String?)
}

/// OSC 7 working-directory update.
@MainActor
public protocol TerminalSurfacePwdDelegate: TerminalSurfaceViewDelegate {
    func terminalDidChangeWorkingDirectory(_ path: String)
}

/// Scrollbar geometry reported by the terminal, in rows: `offset` rows are
/// scrolled off above the viewport, `len` rows are visible, out of `total`
/// rows of content (scrollback + screen).
public struct TerminalScrollbar: Equatable, Sendable {
    public let total: UInt64
    public let offset: UInt64
    public let len: UInt64

    public init(total: UInt64, offset: UInt64, len: UInt64) {
        self.total = total
        self.offset = offset
        self.len = len
    }
}

/// The scrollbar geometry changed (the viewport scrolled or the content grew).
@MainActor
public protocol TerminalSurfaceScrollbarDelegate: TerminalSurfaceViewDelegate {
    func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar)
}

/// User long-pressed to request a selection-page presentation.
public struct TerminalTextSelectionRequest: Sendable {
    /// Viewport text snapshot. Lines separated by `\n`.
    public let text: String

    /// Recommended pre-selection range in UTF-16 units, suitable for direct
    /// assignment to `UITextView.selectedRange`. `nil` means the host should
    /// `selectAll` instead.
    public let anchorRange: NSRange?

    /// Long-press point in the terminal view's coordinate space (points).
    /// Hosts may use this as a popover anchor.
    public let sourcePoint: CGPoint
}

@MainActor
public protocol TerminalSurfaceTextSelectionRequestDelegate: TerminalSurfaceViewDelegate {
    func terminalDidRequestTextSelection(_ request: TerminalTextSelectionRequest)
}

/// Notifies a delegate when the underlying ``TerminalSurface`` is created or
/// torn down. Useful when a consumer needs surface-level APIs (e.g.
/// ``TerminalSurface/sendText(_:)``) reachable from outside the platform view.
@MainActor
public protocol TerminalSurfaceLifecycleDelegate: TerminalSurfaceViewDelegate {
    func terminalDidAttachSurface(_ surface: TerminalSurface)
    func terminalDidDetachSurface()
}

// MARK: - Clipboard read confirmation

/// One MIME-typed clipboard representation. Binary-safe: `data` may contain
/// non-UTF8 bytes and is never implicitly text, even for a `mime` that looks
/// text-like.
public struct TerminalClipboardContent: Sendable {
    public let mime: String
    public let data: Data

    public init(mime: String, data: Data) {
        self.mime = mime
        self.data = data
    }
}

/// The clipboard operation that triggered a
/// ``TerminalSurfaceClipboardConfirmDelegate`` request. Mirrors
/// `ghostty_clipboard_request_e`.
public enum TerminalClipboardRequestKind: Sendable {
    case paste
    case osc52Read
    case osc52Write
    case kittyRead
    case kittyWrite
    case list
    case unknown

    init(_ raw: ghostty_clipboard_request_e) {
        switch raw {
        case GHOSTTY_CLIPBOARD_REQUEST_PASTE: self = .paste
        case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ: self = .osc52Read
        case GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE: self = .osc52Write
        case GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ: self = .kittyRead
        case GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE: self = .kittyWrite
        case GHOSTTY_CLIPBOARD_REQUEST_LIST: self = .list
        default: self = .unknown
        }
    }
}

/// A clipboard **read** that needs the host's permission before the
/// requesting program can see the contents — OSC 52 or Kitty clipboard
/// protocol reads are an exfiltration vector, so libghostty requires an
/// explicit answer rather than defaulting to allow.
///
/// `contents`/`availableMimeTypes` are the values that would be served if
/// the host allows the request. They exist so a host can show the user what
/// they're approving; Batty's macOS UI shows only `name`.
public struct TerminalClipboardConfirmRequest: Sendable {
    public let kind: TerminalClipboardRequestKind
    /// The requesting program's identifier, when libghostty can supply one
    /// (Kitty clipboard protocol only — OSC 52 has no program name). An
    /// unnamed prompt trains users to click through it, so treat `nil` as
    /// "unknown program" in UI copy, never omit the confirmation.
    public let name: String?
    /// `false` means this specific request can never be remembered (e.g. a
    /// password-manager-flagged Kitty request) — the host must prompt every
    /// time regardless of any previously stored answer for this program.
    public let canRemember: Bool
    public let contents: [TerminalClipboardContent]
    public let availableMimeTypes: [String]

    public init(
        kind: TerminalClipboardRequestKind,
        name: String?,
        canRemember: Bool,
        contents: [TerminalClipboardContent],
        availableMimeTypes: [String]
    ) {
        self.kind = kind
        self.name = name
        self.canRemember = canRemember
        self.contents = contents
        self.availableMimeTypes = availableMimeTypes
    }
}

/// The host's answer to a ``TerminalClipboardConfirmRequest``.
public enum TerminalClipboardReadDecision: Sendable {
    /// Serve the request. `remember` is only honored by libghostty when the
    /// request's `canRemember` was `true`.
    case allow(remember: Bool)
    case deny
}

/// Surfaces a clipboard **read** confirmation to the host so a terminal
/// program cannot exfiltrate the clipboard without explicit permission.
///
/// **Exactly one of `.allow`/`.deny` must reach `decide` for every
/// request** — libghostty requires an answer and a program issuing the
/// request hangs until it gets one. `decide` may be called asynchronously
/// (e.g. after showing a confirmation dialog), and it is safe to call more
/// than once: the wrapper is on the request's other side too, and denies
/// automatically if the surface tears down before `decide` is ever called
/// (see `TerminalSurfaceCoordinator.tearDownSurface`) or if no delegate is
/// installed at all — a call to `decide` after that point is a no-op rather
/// than a double free.
@MainActor
public protocol TerminalSurfaceClipboardConfirmDelegate: TerminalSurfaceViewDelegate {
    func terminalDidRequestClipboardReadConfirmation(
        _ request: TerminalClipboardConfirmRequest,
        decide: @escaping (TerminalClipboardReadDecision) -> Void
    )
}
