import Foundation

enum MossTranscript {
    static func hasGap(_ text: String) -> Bool {
        text.unicodeScalars.contains("\u{FFFD}")
    }

    // SpokenNames already recognizes a pair of replacement characters between
    // a named agent and a few explicit requests. Repair only what the original
    // dispatch rules accepted, and never change the recipient or intent.
    static func input(_ text: String) -> String {
        guard hasGap(text) else { return text }
        let intent = DispatchIntent.parse(VoiceRules.clean(text))
        switch intent {
        case .needsTask, .order:
            let repaired = text.replacing(#/\h*\u{FFFD}\h*\u{FFFD}\h*/#, with: " ")
            guard !hasGap(repaired), DispatchIntent.parse(VoiceRules.clean(repaired)) == intent else { return text }
            return repaired
        default:
            return text
        }
    }

    // A revision of an empty dispatch prompt can respell the same name.
    // Only keep a previously clear name if every other word still matches.
    // Never accept this spelling by itself, inside a task, or for approvals.
    static func revision(_ raw: String, previous: String?) -> String {
        let updated = input(raw)
        guard let previous, !hasGap(updated) else { return updated }
        let before = VoiceRules.clean(previous)
        guard let candidate = EnglishAddress.candidate(in:updated, includeBare:true),
              VoiceRules.clean(candidate.corrected) == before,
              DispatchIntent.parse(before) == .needsTask(candidate.engine) else { return updated }
        return previous
    }

    // Compare a complete, previously addressed task with a later ASR revision
    // that lost only the addressee. Never rewrite the text used for controls.
    static func sameTaskBody(_ body: String, _ revision: String) -> Bool {
        guard !hasGap(body), !hasGap(revision) else { return false }
        func comparable(_ s: String) -> String {
            // ASR may add a pause between Chinese words or after a sentence.
            // Do not apply VoiceRules.clean here. It drops '-' and file separators.
            s.trimmingCharacters(in:.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，。！？、")))
                .replacingOccurrences(of:#"(?<=\p{Han})[，。！？、\h]+(?=\p{Han})"#,
                                      with:"", options:.regularExpression)
        }
        let expected = comparable(body)
        return !expected.isEmpty && expected == comparable(revision)
    }

    // A missing word in the user's speech could be a negation or a digit.
    // Mark its position for display only. Never feed this string to a tool.
    static func display(_ text: String) -> String {
        guard hasGap(text) else { return text }
        return text.replacing(#/\u{FFFD}(?:\h*\u{FFFD})*/#.matchingSemantics(.unicodeScalar), with: "〔未听清〕")
    }

    // Assistant snapshots are display-only. Keep word boundaries, including
    // "Open�Code", without normalizing unrelated spacing or punctuation.
    static func output(_ text: String) -> String {
        guard hasGap(text) else { return text }
        let word = #/[\p{Latin}\p{N}]/#
        return text.replacing(#/\h*\u{FFFD}(?:\h*\u{FFFD})*\h*/#.matchingSemantics(.unicodeScalar)) { gap in
            guard let left = text[..<gap.range.lowerBound].last, let right = text[gap.range.upperBound...].first,
                  !left.isNewline, !right.isNewline else { return "" }
            let betweenWords = String(left).contains(word) && String(right).contains(word)
            return betweenWords || gap.output.contains(where: \.isWhitespace) ? " " : ""
        }
    }
}

extension MossTranscript {
    // Only consider the known double replacement at a Latin / Han boundary
    // in a short, explicitly addressed search. Never fill in a missing word.
    static func lookupBoundary(_ text: String) -> String? {
        guard hasGap(text), text.count <= 100,
              text.range(of:#"(?:[A-Za-z]\h*�\h*�\h*\p{Han}|\p{Han}\h*�\h*�\h*[A-Za-z])"#, options:.regularExpression) != nil,
              text.range(of:#"[^\p{Han}A-Za-z�\h。！？，、.,!?]"#,options:.regularExpression) == nil else { return nil }
        let fixed = text.replacingOccurrences(of:#"\h*�\h*�\h*"#,with:" ",options:.regularExpression)
        guard !hasGap(fixed),
              case .order(let engine) = DispatchIntent.parse(VoiceRules.clean(fixed)),
              DispatchIntent.lookup(DispatchIntent.deduplicationKey(fixed,for:engine))
        else { return nil }
        return fixed
    }

    static func verifiedLookup(_ raw: String, local: String) -> String? {
        guard let fixed = lookupBoundary(raw), VoiceRules.clean(fixed) == VoiceRules.clean(local)
        else { return nil }
        return fixed
    }
}
