#if !canImport(UIKit) && canImport(AppKit)
    import AppKit
    @testable import GhosttyTerminal
    import Testing

    /// Clipboard reads against a real surface, from a clipboard whose text
    /// comes when the test says so. The general pasteboard is never used.
    @Suite("TerminalClipboardRead", .serialized)
    @MainActor
    struct TerminalClipboardReadTests {
        private final class Host: TerminalSurfaceClipboardConfirmationDelegate {
            var requests: [TerminalClipboardConfirmationRequest] = []

            func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
                requests.append(request)
            }
        }

        private final class SlowClipboard: TerminalClipboardReader, @unchecked Sendable {
            private let lock = NSLock()
            private let lists: Bool
            private var _asked = 0
            private var _reads: [@Sendable (String?) -> Void] = []

            init(hasText: Bool = true) {
                lists = hasText
            }

            private func locked<T>(_ body: () -> T) -> T {
                lock.lock()
                defer { lock.unlock() }
                return body()
            }

            var hasText: Bool {
                locked { _asked += 1 }
                return lists
            }

            func readText(_ completion: @escaping @Sendable (String?) -> Void) {
                locked { _reads.append(completion) }
            }

            var reads: Int {
                locked { _reads.count }
            }

            var isUntouched: Bool {
                locked { _asked == 0 && _reads.isEmpty }
            }

            func deliver(_ text: String?, to read: Int = 0) {
                guard let completion = locked({ _reads.indices.contains(read) ? _reads[read] : nil }) else {
                    Issue.record("read \(read) never started")
                    return
                }
                completion(text)
            }
        }

        /// One surface, its host, its clipboard and its clock.
        @MainActor
        private final class Rig {
            let input: AppKitInputRig
            let host = Host()
            let clipboard: SlowClipboard
            var limits: [@MainActor () -> Void] = []
            private let harness: GhosttySurfaceHarness

            init(harness: GhosttySurfaceHarness, hasText: Bool, config: [(key: String, value: String)]) throws {
                self.harness = harness
                clipboard = SlowClipboard(hasText: hasText)
                input = AppKitInputRig(config: config)
                input.view.delegate = host
                let controller = try #require(input.view.controller)
                controller.clipboardReader = clipboard
                controller.afterClipboardReadLimit = { [weak self] in self?.limits.append($0) }
            }

            static func make(hasText: Bool = true, config: [(key: String, value: String)] = []) async throws -> Rig {
                try await Rig(harness: GhosttySurfaceHarness.make(), hasText: hasText, config: config)
            }

            func tearDown() {
                input.tearDown()
                harness.tearDown()
            }

            /// Program output, and the requests in it handed over.
            func receive(_ text: String) {
                input.receive(text)
                input.view.controller?.tick()
            }

            func sent() async -> String {
                await String(decoding: input.take(), as: UTF8.self)
            }
        }

        private static let query = "\u{1B}]52;c;?\u{1B}\\"

        private static func reply(_ text: String) -> String {
            "\u{1B}]52;c;\(Data(text.utf8).base64EncodedString())\u{1B}\\"
        }

        @Test
        func `a program the host refuses never has the clipboard touched`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.receive(Self.query)
            let request = try #require(rig.host.requests.first)
            #expect(request.kind == .osc52Read)
            #expect(request.contents.isEmpty)
            #expect(rig.clipboard.isUntouched)

            request.respond(allow: false)
            #expect(await rig.sent() == Self.reply(""))
            #expect(rig.clipboard.isUntouched)
        }

        @Test
        func `an allowed program gets the text when it comes`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.receive(Self.query)
            try #require(rig.host.requests.first).respond(allow: true)
            #expect(rig.clipboard.reads == 1)
            #expect(await rig.sent().isEmpty)

            rig.clipboard.deliver("from the other Mac")
            #expect(await rig.sent() == Self.reply("from the other Mac"))
            #expect(rig.host.requests.count == 1)

            rig.limits.forEach { $0() }
            #expect(await rig.sent().isEmpty)
        }

        @Test
        func `text that comes after the limit goes nowhere`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.receive(Self.query)
            try #require(rig.host.requests.first).respond(allow: true)
            #expect(rig.limits.count == 1)
            rig.limits.forEach { $0() }
            #expect(await rig.sent() == Self.reply(""))

            // A second request, refused so far, is not what the late text answers.
            rig.receive(Self.query)
            #expect(rig.host.requests.count == 2)
            rig.clipboard.deliver("late")
            #expect(await rig.sent().isEmpty)
            #expect(rig.clipboard.reads == 1)
        }

        @Test
        func `a clipboard without text answers with nothing`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.receive(Self.query)
            try #require(rig.host.requests.first).respond(allow: true)
            rig.clipboard.deliver(nil)
            #expect(await rig.sent() == Self.reply(""))
        }

        @Test
        func `closing the surface denies a waiting read once`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }
            let bridge = rig.input.view.core.bridge

            rig.receive(Self.query)
            try #require(rig.host.requests.first).respond(allow: true)
            #expect(bridge.testHooks_clipboardAnswerCount == 0)

            rig.input.view.controller = nil
            #expect(bridge.testHooks_clipboardAnswerCount == 1)
            rig.clipboard.deliver("late")
            rig.limits.forEach { $0() }
            #expect(bridge.testHooks_clipboardAnswerCount == 1)
        }

        @Test
        func `an answer after the surface has closed reads nothing`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.receive(Self.query)
            let request = try #require(rig.host.requests.first)
            rig.input.view.controller = nil
            request.respond(allow: true)
            #expect(rig.clipboard.isUntouched)
        }

        @Test
        func `clipboard-read allow reads without asking`() async throws {
            let rig = try await Rig.make(config: [("clipboard-read", "allow")])
            defer { rig.tearDown() }
            #expect(rig.input.view.controller?.allowsClipboardReads == true)

            rig.receive(Self.query)
            #expect(rig.clipboard.reads == 1)
            #expect(await rig.sent().isEmpty)
            rig.clipboard.deliver("text")
            #expect(await rig.sent() == Self.reply("text"))
            #expect(rig.host.requests.isEmpty)
        }

        @Test
        func `a Kitty read is refused with the clipboard untouched`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.receive("\u{1B}]5522;type=read:id=1;\(Data("text/plain".utf8).base64EncodedString())\u{1B}\\")
            #expect(await rig.sent().contains("EPERM"))
            #expect(rig.clipboard.isUntouched)
        }

        @Test
        func `the read behind a paste event gets the text`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }
            rig.receive("\u{1B}[?5522h")

            rig.input.view.paste(nil)
            #expect(rig.clipboard.reads == 0)
            let event = await rig.sent()
            let password = try #require(event.firstMatch(of: /pw=([^:;\x1B]+)/)?.1, "\(event.debugDescription)")
            let mime = Data("text/plain".utf8).base64EncodedString()
            let name = Data("test".utf8).base64EncodedString()
            rig.receive("\u{1B}]5522;type=read:id=1:pw=\(password):name=\(name);\(mime)\u{1B}\\")

            #expect(rig.clipboard.reads == 1)
            rig.clipboard.deliver("pasted")
            let answer = await rig.sent()
            #expect(answer.contains(Data("pasted".utf8).base64EncodedString()), "\(answer.debugDescription)")

            // Only that one: the next read asks again.
            rig.receive(Self.query)
            #expect(rig.clipboard.reads == 1)
            #expect(rig.host.requests.count == 1)
        }

        @Test
        func `a paste returns before the clipboard answers`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.input.view.paste(nil)
            #expect(rig.clipboard.reads == 1)
            #expect(await rig.sent().isEmpty)
            rig.clipboard.deliver("ls -la")
            #expect(await rig.sent() == "ls -la")
        }

        @Test
        func `an unsafe paste still asks with its text`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }

            rig.input.view.paste(nil)
            rig.clipboard.deliver("rm -rf x\n")
            #expect(await rig.sent().isEmpty)
            let request = try #require(rig.host.requests.first)
            #expect(request.kind == .paste)
            #expect(request.contents == "rm -rf x\n")
            // The limit was for the read, not for the user's answer.
            rig.limits.forEach { $0() }
            request.respond(allow: true)
            #expect(await rig.sent() == "rm -rf x\r")
            #expect(rig.clipboard.reads == 1)
        }

        @Test
        func `a paste without text starts no read`() async throws {
            let rig = try await Rig.make(hasText: false)
            defer { rig.tearDown() }

            #expect(!rig.input.view.performBindingAction("paste_from_clipboard"))
            #expect(rig.clipboard.reads == 0)
        }

        @Test
        func `a paste performed inside a tick is still a paste`() async throws {
            let rig = try await Rig.make()
            defer { rig.tearDown() }
            let titles = TitleHost { rig.input.view.paste(nil) }
            rig.input.view.delegate = titles
            rig.receive("\u{1B}]2;title\u{07}")
            #expect(titles.wasInsideTick)
            #expect(rig.clipboard.reads == 1)
        }

        private final class TitleHost: TerminalSurfaceTitleDelegate {
            private(set) var wasInsideTick = false
            private let onTitle: () -> Void

            init(onTitle: @escaping () -> Void) {
                self.onTitle = onTitle
            }

            func terminalDidChangeTitle(_: String) {
                wasInsideTick = TerminalTickScope.isProgramRequest
                onTitle()
            }
        }
    }

    /// The reader itself, on pasteboards of the tests' own.
    @MainActor
    struct TerminalPasteboardReaderTests {
        private static func withPasteboard<T>(_ body: (NSPasteboard) async throws -> T) async rethrows -> T {
            let pasteboard = NSPasteboard(name: .init("libghostty-spm-test-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            return try await body(pasteboard)
        }

        private static func read(_ reader: TerminalPasteboardReader) async -> (text: String?, onMain: Bool) {
            await withCheckedContinuation { continuation in
                reader.readText { continuation.resume(returning: ($0, Thread.isMainThread)) }
            }
        }

        @Test
        func `text is read off the main thread`() async {
            await Self.withPasteboard { pasteboard in
                pasteboard.clearContents()
                pasteboard.setString("copied", forType: .string)
                let reader = TerminalPasteboardReader(name: pasteboard.name)
                #expect(reader.hasText)
                let answer = await Self.read(reader)
                #expect(answer.text == "copied")
                #expect(!answer.onMain)
            }
        }

        @Test
        func `an empty pasteboard has no text`() async {
            await Self.withPasteboard { pasteboard in
                pasteboard.clearContents()
                let reader = TerminalPasteboardReader(name: pasteboard.name)
                #expect(!reader.hasText)
                #expect(await Self.read(reader).text == nil)
            }
        }
    }
#endif
