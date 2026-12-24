//
//  TerminalClipboardReader.swift
//  libghostty-spm
//

import Foundation
import GhosttyKit

#if canImport(UIKit)
    import UIKit
#elseif canImport(AppKit)
    import AppKit
#endif

/// Where a paste binding and a program's own clipboard read get their text.
///
/// The clipboard can hold a promise that another app, or another device,
/// keeps late or never, so ``readText(_:)`` may take any time. The caller is
/// the main thread: an implementation that can wait must wait elsewhere.
public protocol TerminalClipboardReader: AnyObject, Sendable {
    /// Whether there is anything to read, answered at once and without
    /// asking for the contents.
    var hasText: Bool { get }

    /// Calls `completion` once, on any thread, also before this returns. Nil
    /// when there is no text or it never came.
    func readText(_ completion: @escaping @Sendable (String?) -> Void)
}

/// The system pasteboard, read by the rule of ``TerminalPasteboardContent``.
///
/// On AppKit one read at a time runs on a queue of its own. A read that waits
/// for a promise can't be cancelled, so it holds that queue's one thread and
/// the reads behind it until macOS answers; the requests themselves end at
/// the controller's limit. `UIPasteboard` is read where it is asked.
final class TerminalPasteboardReader: TerminalClipboardReader {
    static let general = TerminalPasteboardReader()

    #if canImport(UIKit)
        var hasText: Bool {
            TerminalPasteboardContent.hasText()
        }

        func readText(_ completion: @escaping @Sendable (String?) -> Void) {
            completion(TerminalPasteboardContent.text())
        }

    #elseif canImport(AppKit)
        private final class Reads: @unchecked Sendable {
            let lock = NSLock()
            var waiting = 0
        }

        private let name: NSPasteboard.Name?
        private let reads = Reads()
        private let queue = DispatchQueue(label: "libghostty-spm.clipboard-read", qos: .userInitiated)

        /// `name` is nil for the general pasteboard.
        init(name: NSPasteboard.Name? = nil) {
            self.name = name
        }

        private static func pasteboard(_ name: NSPasteboard.Name?) -> NSPasteboard {
            name.map { NSPasteboard(name: $0) } ?? .general
        }

        /// AppKit keeps one object per pasteboard, and its cache of types is
        /// not safe on two threads: types are never asked for during a read,
        /// and asking under the lock keeps one from starting meanwhile.
        var hasText: Bool {
            reads.lock.lock()
            defer { reads.lock.unlock() }
            return reads.waiting > 0 || TerminalPasteboardContent.hasText(in: Self.pasteboard(name))
        }

        func readText(_ completion: @escaping @Sendable (String?) -> Void) {
            reads.lock.lock()
            reads.waiting += 1
            reads.lock.unlock()
            queue.async { [name, reads] in
                let text = TerminalPasteboardContent.text(from: Self.pasteboard(name))
                reads.lock.lock()
                reads.waiting -= 1
                reads.lock.unlock()
                completion(text)
            }
        }
    #endif
}

/// Which side a clipboard read comes from. libghostty doesn't tell its
/// `read_clipboard` callback, but it handles what programs ask for only
/// inside `ghostty_app_tick`, and a key, a click or a binding outside it.
/// All of these run on the main thread, and so does everything here.
enum TerminalTickScope {
    private(set) nonisolated(unsafe) static var isProgramRequest = false

    static func tick(_ app: ghostty_app_t) {
        run(isProgramRequest: true) { ghostty_app_tick(app) }
    }

    /// A host may perform a binding from a callback that a tick delivers.
    static func performingHostAction<T>(_ body: () -> T) -> T {
        run(isProgramRequest: false, body)
    }

    private static func run<T>(isProgramRequest value: Bool, _ body: () -> T) -> T {
        let previous = isProgramRequest
        isProgramRequest = value
        defer { isProgramRequest = previous }
        return body()
    }
}
