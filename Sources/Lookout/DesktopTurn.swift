import Foundation

/// The external conversation contains only the assignment. The AX window,
/// outgoing row and response belong to one local turn and never leave this Mac.
enum DesktopRow: Equatable {
    case sent(String), reply(String), chrome, pending, unknown
}

struct DesktopUpdate: Sendable {
    var echoed = false
    var reply: String?
    var unavailable = false
}

struct DesktopTurn<ID: Hashable> {
    private(set) var outgoing: ID?
    private var candidate: (row: ID, text: String, since: Double)?

    mutating func suspend() { candidate = nil }

    /// An idle composer alone is insufficient. Require the same finished
    /// assistant row across samples and discard a partial result after a gap.
    mutating func observe(_ request: DesktopRequest, engine: Engine,
                          rows: [(ID, DesktopRow)], busy: Bool, now: Double)
    throws -> (update: DesktopUpdate, reply: ID?) {
        let uncertain = DesktopFailure("对话里出现了其他消息，无法确认哪条是本次回复。请在原应用核对，本次不会重发。")
        var found: ID?
        var answer: (ID, String)?
        var waiting = busy
        for (id, row) in rows {
            switch row {
            case .chrome: continue
            case .sent(let body):
                guard found == nil, outgoing == nil || outgoing == id,
                      request.matchesEcho(body, engine: engine) else { throw uncertain }
                found = id
            case .pending:
                waiting = true
            case .unknown:
                throw uncertain
            case .reply(let text):
                // Never take an answer without its own echo, even if a
                // previous or identical task happened to use the same words.
                guard found != nil else { throw uncertain }
                if !text.isEmpty { answer = (id, text) }
            }
        }
        guard let found else {
            suspend()
            if outgoing != nil { throw uncertain }
            return (DesktopUpdate(), nil)
        }
        outgoing = found
        let echo = DesktopUpdate(echoed: true)
        guard let (id, text) = answer, !waiting else {
            suspend()
            return (echo, nil)
        }
        if let previous = candidate, previous.row == id, previous.text == text {
            if now - previous.since >= 2.4 {
                return (DesktopUpdate(echoed: true, reply: text), id)
            }
        } else {
            candidate = (id, text, now)
        }
        return (echo, nil)
    }
}

enum DesktopComposer {
    // Treat only a narrow set of blank editor fillers as empty. Never
    // overwrite a draft, attachment, unknown value or placeholder-like text.
    static func blank(_ value: String?) -> Bool {
        guard let value else { return false }
        let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}"))
        return value.unicodeScalars.allSatisfy(whitespace.contains)
    }
}
