import Foundation

/// Follows the bytes handed to a surface far enough to know whether they
/// stopped inside a control string (OSC, DCS, APC, PM or SOS), whose payload
/// a parser swallows but a fresh one prints as text.
///
/// A surface built for a session that already fed another one starts its
/// parser in ground state. When the earlier surface stopped mid-string (a
/// kitty-graphics image arrives as hundreds of APC chunks), the rest of that
/// payload would land on the new screen as base64. `skipPayload` drops it.
///
/// 8-bit C1 controls (0x9C and friends) are not recognised: in UTF-8 output
/// those bytes are continuation bytes, and ghostty reads them that way too.
struct InMemoryTerminalStringTracker {
    private enum State {
        case ground
        case escape
        /// `bellEnds`: an OSC, which BEL also ends.
        case string(bellEnds: Bool)
    }

    private static let escape: UInt8 = 0x1B
    private static let bell: UInt8 = 0x07
    private static let cancel: UInt8 = 0x18
    private static let substitute: UInt8 = 0x1A

    private var state = State.ground

    var isInsideString: Bool {
        if case .string = state { return true }
        return false
    }

    mutating func consume(_ data: Data) {
        for byte in data {
            state = Self.next(state, byte)
        }
    }

    /// Bytes at the front of `data` that belong to the string payload this
    /// tracker is inside, ending the string there: through a BEL that ends
    /// an OSC or a CAN/SUB, or up to (not including) an ESC, which a fresh
    /// parser reads itself, as ST or as the start of what aborts the string.
    /// All of `data` when the string doesn't end in it. 0 outside a string.
    mutating func skipPayload(in data: Data) -> Int {
        guard case let .string(bellEnds) = state else { return 0 }
        for (offset, byte) in data.enumerated() {
            switch byte {
            case Self.escape:
                state = .ground
                return offset
            case Self.cancel, Self.substitute:
                state = .ground
                return offset + 1
            case Self.bell where bellEnds:
                state = .ground
                return offset + 1
            default:
                continue
            }
        }
        return data.count
    }

    private static func next(_ state: State, _ byte: UInt8) -> State {
        switch state {
        case .ground:
            return byte == escape ? .escape : .ground
        case .escape:
            switch byte {
            case escape: return .escape
            case UInt8(ascii: "]"): return .string(bellEnds: true)
            case UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"):
                return .string(bellEnds: false)
            default: return .ground
            }
        case let .string(bellEnds):
            switch byte {
            case escape: return .escape
            case cancel, substitute: return .ground
            case bell where bellEnds: return .ground
            default: return state
            }
        }
    }
}
