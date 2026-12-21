import Foundation

/// Bells and desktop notifications found in the part of a replay the viewer
/// never saw, collapsed the way Ghostty's own rate limit would leave a
/// burst: at most one bell and only the last notification, ordered by their
/// last occurrence.
public struct InMemoryTerminalUnseenAlerts: Equatable, Sendable {
    public enum Alert: Equatable, Sendable {
        case bell
        case notification(title: String, body: String)
    }

    public private(set) var alerts: [Alert] = []

    public init(_ alerts: [Alert] = []) {
        for alert in alerts {
            record(alert)
        }
    }

    public var isEmpty: Bool {
        alerts.isEmpty
    }

    mutating func record(_ alert: Alert) {
        switch alert {
        case .bell:
            alerts.removeAll { $0 == .bell }
        case .notification:
            alerts.removeAll { if case .notification = $0 { true } else { false } }
        }
        alerts.append(alert)
    }

    /// `later` happened after everything here.
    public mutating func merge(_ later: Self) {
        for alert in later.alerts {
            record(alert)
        }
    }
}

/// Finds the bells and OSC 9 / OSC 777 desktop notifications in output
/// whose final byte lies at or past an index, following escape and control
/// string state from the start of the data so an OSC begun before that
/// index and ended after it still counts, and a BEL that ends an OSC or
/// sits inside a DCS/APC/PM/SOS payload is not taken for a bell.
struct InMemoryTerminalAlertScanner {
    private enum State {
        case ground
        case escape
        case osc
        case otherString
        /// ESC inside a string: ST if `\` follows, otherwise it aborts the
        /// string and starts a new sequence.
        case stringEscape(osc: Bool)
    }

    static let payloadLimit = 4096

    private static let escape: UInt8 = 0x1B
    private static let bell: UInt8 = 0x07
    private static let cancel: UInt8 = 0x18
    private static let substitute: UInt8 = 0x1A

    static func alerts(in data: Data, from unseenStart: Int) -> InMemoryTerminalUnseenAlerts {
        var result = InMemoryTerminalUnseenAlerts()
        guard unseenStart < data.count else { return result }
        var state = State.ground
        var payload: [UInt8] = []
        var payloadOverflowed = false

        func finishOSC(at index: Int) {
            defer {
                payload.removeAll(keepingCapacity: true)
                payloadOverflowed = false
            }
            guard index >= unseenStart, !payloadOverflowed,
                  let alert = notification(in: payload) else { return }
            result.record(alert)
        }

        for (index, byte) in data.enumerated() {
            switch state {
            case .ground:
                if byte == escape {
                    state = .escape
                } else if byte == bell, index >= unseenStart {
                    result.record(.bell)
                }
            case .escape:
                switch byte {
                case escape:
                    state = .escape
                case bell:
                    state = .ground
                    if index >= unseenStart { result.record(.bell) }
                case UInt8(ascii: "]"):
                    payload.removeAll(keepingCapacity: true)
                    payloadOverflowed = false
                    state = .osc
                case UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"):
                    state = .otherString
                default:
                    state = .ground
                }
            case .osc:
                switch byte {
                case bell:
                    finishOSC(at: index)
                    state = .ground
                case escape:
                    state = .stringEscape(osc: true)
                case cancel, substitute:
                    payload.removeAll(keepingCapacity: true)
                    state = .ground
                default:
                    if payload.count < payloadLimit {
                        payload.append(byte)
                    } else {
                        payloadOverflowed = true
                    }
                }
            case .otherString:
                switch byte {
                case escape: state = .stringEscape(osc: false)
                case cancel, substitute: state = .ground
                default: break
                }
            case let .stringEscape(osc):
                if byte == UInt8(ascii: "\\") {
                    if osc { finishOSC(at: index) }
                    state = .ground
                } else {
                    payload.removeAll(keepingCapacity: true)
                    // The ESC aborted the string and begins a new sequence.
                    state = .escape
                    switch byte {
                    case escape:
                        state = .escape
                    case bell:
                        state = .ground
                        if index >= unseenStart { result.record(.bell) }
                    case UInt8(ascii: "]"):
                        payloadOverflowed = false
                        state = .osc
                    case UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"):
                        state = .otherString
                    default:
                        state = .ground
                    }
                }
            }
        }
        return result
    }

    private static func notification(in payload: [UInt8]) -> InMemoryTerminalUnseenAlerts.Alert? {
        let text = String(decoding: payload, as: UTF8.self)
        if text.hasPrefix("9;") {
            let body = String(text.dropFirst(2))
            if isConEmuSubcommand(body) { return nil }
            return .notification(title: "", body: body)
        }
        if text.hasPrefix("777;notify;") {
            let rest = text.dropFirst("777;notify;".count)
            guard let separator = rest.firstIndex(of: ";") else {
                return .notification(title: String(rest), body: "")
            }
            return .notification(
                title: String(rest[..<separator]),
                body: String(rest[rest.index(after: separator)...]),
            )
        }
        return nil
    }

    /// `9;4;1;50` (progress) and the other ConEmu `OSC 9;<n>` commands.
    private static func isConEmuSubcommand(_ body: String) -> Bool {
        let digits = body.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return false }
        let rest = body.dropFirst(digits.count)
        return rest.isEmpty || rest.first == ";"
    }
}
