import Foundation
@testable import GhosttyTerminal
import Testing

struct InMemoryTerminalPendingOperationsTests {
    @Test
    func `entries come out in order across compactions`() {
        var queue = InMemoryTerminalPendingOperations()
        var expected = 0
        for value in 0 ..< 5000 {
            queue.append(.write(Data("\(value)".utf8)))
            if value % 3 == 0 {
                #expect(text(queue.popFirst()) == "\(expected)")
                expected += 1
            }
        }
        while let operation = queue.popFirst() {
            #expect(text(operation) == "\(expected)")
            expected += 1
        }
        #expect(expected == 5000)
        #expect(queue.isEmpty)
        #expect(queue.writeByteCount == 0)
    }

    @Test
    func `coalescing joins only consecutive writes`() {
        var queue = InMemoryTerminalPendingOperations()
        queue.appendCoalescing(Data("a".utf8))
        queue.appendCoalescing(Data("b".utf8))
        queue.append(.processExit(exitCode: 1, runtimeMilliseconds: 0))
        queue.appendCoalescing(Data("c".utf8))

        #expect(queue.count == 3)
        #expect(queue.writeByteCount == 3)
        #expect(text(queue.popFirst()) == "ab")
        #expect(text(queue.popFirst()) == "exit:1")
        #expect(text(queue.popFirst()) == "c")
        #expect(queue.popFirst() == nil)
    }

    @Test
    func `trimming drops the oldest bytes and keeps exits`() {
        var queue = InMemoryTerminalPendingOperations()
        queue.append(.write(Data("0123".utf8)))
        queue.append(.processExit(exitCode: 2, runtimeMilliseconds: 0))
        queue.append(.write(Data("4567".utf8)))
        queue.append(.write(Data("89".utf8)))

        queue.trimWrites(toLimit: 3)

        #expect(queue.writeByteCount == 3)
        #expect(queue.count == 3)
        #expect(text(queue.popFirst()) == "exit:2")
        #expect(text(queue.popFirst()) == "7")
        #expect(text(queue.popFirst()) == "89")
        #expect(queue.isEmpty)
    }

    /// The detached cap bounds live output. A replay is a reconstruction:
    /// cut short it is a state that never existed, and counted against the
    /// cap it would push the live output behind it out.
    @Test
    func `a replay is counted apart and survives a trim`() {
        var queue = InMemoryTerminalPendingOperations()
        queue.append(.write(Data("0123".utf8)))
        queue.append(.replay(Data("history".utf8), unseenFrom: nil))
        queue.appendCoalescing(Data("45".utf8))

        #expect(queue.count == 3)
        #expect(queue.writeByteCount == 6)
        #expect(queue.replayByteCount == 7)

        queue.trimWrites(toLimit: 3)

        #expect(queue.writeByteCount == 3)
        #expect(queue.replayByteCount == 7)
        #expect(text(queue.popFirst()) == "3")
        #expect(text(queue.popFirst()) == "replay:history")
        #expect(queue.replayByteCount == 0)
        #expect(text(queue.popFirst()) == "45")
        #expect(queue.isEmpty)
    }

    @Test
    func `removing all output keeps the exits and retires what it drops`() {
        var queue = InMemoryTerminalPendingOperations()
        queue.append(.write(Data("0123".utf8)))
        #expect(text(queue.popFirst()) == "0123")
        queue.append(.write(Data("45".utf8)))
        queue.append(.processExit(exitCode: 3, runtimeMilliseconds: 0))
        queue.append(.replay(Data("history".utf8), unseenFrom: nil))
        queue.append(.write(Data("6".utf8)))

        #expect(queue.removeAllOutput() == 10)

        #expect(queue.count == 1)
        #expect(queue.writeByteCount == 0)
        #expect(queue.replayByteCount == 0)
        #expect(queue.retiredSequence == 2)
        #expect(text(queue.popFirst()) == "exit:3")
        #expect(queue.retiredSequence == queue.appendedSequence)
        #expect(queue.isEmpty)

        queue.appendCoalescing(Data("7".utf8))
        #expect(text(queue.popFirst()) == "7")
    }

    /// `waitForPendingOutput()` waits for `retiredSequence` to reach what
    /// was appended. An exit that survives a discard still waits for its
    /// turn; once it is popped, the output dropped from behind it counts too,
    /// or the wait never ends.
    @Test
    func `a surviving exit holds back the output dropped behind it until it is popped`() {
        var queue = InMemoryTerminalPendingOperations()
        queue.append(.processExit(exitCode: 0, runtimeMilliseconds: 0))
        queue.append(.write(Data("after exit".utf8)))

        #expect(queue.removeAllOutput() == 10)
        #expect(queue.retiredSequence == 0)
        #expect(text(queue.popFirst()) == "exit:0")
        #expect(queue.retiredSequence == queue.appendedSequence)
    }

    @Test
    func `a trim of newer writes leaves an older replay unretired`() {
        var queue = InMemoryTerminalPendingOperations()
        queue.append(.replay(Data("history".utf8), unseenFrom: nil))
        queue.append(.write(Data("live".utf8)))

        queue.trimWrites(toLimit: 0)

        #expect(queue.retiredSequence == 0)
        #expect(text(queue.popFirst()) == "replay:history")
        #expect(queue.retiredSequence == queue.appendedSequence)
    }

    /// The entry holds bytes of both appends, so neither has left before it.
    @Test
    func `a coalesced write is retired as a whole`() {
        var queue = InMemoryTerminalPendingOperations()
        queue.append(.write(Data("a".utf8)))
        queue.append(.write(Data("b".utf8)))
        queue.appendCoalescing(Data("c".utf8))

        #expect(text(queue.popFirst()) == "a")
        #expect(queue.retiredSequence == 1)
        #expect(text(queue.popFirst()) == "bc")
        #expect(queue.retiredSequence == 3)
    }

    private func text(_ operation: InMemoryTerminalPendingOperations.Operation?) -> String? {
        switch operation {
        case let .write(data)?:
            String(decoding: data, as: UTF8.self)
        case let .replay(data, _)?:
            "replay:" + String(decoding: data, as: UTF8.self)
        case let .processExit(exitCode, _)?:
            "exit:\(exitCode)"
        case nil:
            nil
        }
    }
}
