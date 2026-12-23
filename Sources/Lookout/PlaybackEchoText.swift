import Foundation

/// Compare only with a reply that was playing when this utterance started.
/// Never use these normalized strings as commands or as speech transcripts.
enum PlaybackEchoText {
    private static let names = Set(SpokenNames.aliases.values.joined())
    private static let controls = [
        "暂停", "停下", "停止", "先停", "等等", "等一下", "等会", "打住", "继续", "重播",
        "先别", "别说", "不要", "不用", "取消", "换成", "改成", "帮我", "给我", "告诉我",
        "请你", "派给", "允许", "拒绝", "确认", "stop", "wait", "pause", "resume"
    ]

    static func matches(_ input: String, output: String) -> Bool {
        // Don't truncate an added command at the end of a long utterance.
        guard !output.isEmpty, input.prefix(161).count <= 160 else { return false }
        let words = VoiceRules.clean(input)
        guard words.count >= 2, !names.contains(words),
              !words.hasPrefix("让"), !words.hasPrefix("请"),
              !controls.contains(where: words.contains),
              !input.contains("?"), !input.contains("？") else { return false }
        let phrase = normalized(input)
        guard phrase.count >= 2 else { return false }
        let reply = normalized(String(output.suffix(2_000)))
        if reply.contains(phrase) { return true }

        // Both ends must match. Allow one interior ASR edit per seven
        // characters, at most two. An overlapping topic is not enough.
        let a = Array(phrase.unicodeScalars), b = Array(reply.unicodeScalars)
        let edits = min(2, a.count / 7)
        guard edits > 0, b.count >= a.count - edits else { return false }
        for start in 0...(b.count - a.count + edits)
            where b[start] == a[0] && b[start + 1] == a[1] {
            for n in (a.count - edits)...min(a.count + edits, b.count - start) {
                let end = start + n
                guard b[end - 1] == a[a.count - 1], b[end - 2] == a[a.count - 2] else { continue }
                if close(a[2..<(a.count - 2)], b[(start + 2)..<(end - 2)], edits) { return true }
            }
        }
        return false
    }

    private typealias Slice = ArraySlice<Unicode.Scalar>
    private static func close(_ lhs: Slice, _ rhs: Slice, _ edits: Int) -> Bool {
        guard abs(lhs.count - rhs.count) <= edits else { return false }
        if edits == 0 { return lhs.elementsEqual(rhs) }
        var a = lhs, b = rhs
        while let first = a.first, first == b.first { a.removeFirst(); b.removeFirst() }
        if a.isEmpty || b.isEmpty { return true }
        return close(a.dropFirst(), b.dropFirst(), edits - 1)
            || close(a, b.dropFirst(), edits - 1)
            || close(a.dropFirst(), b, edits - 1)
    }

    private static let digits = Array("零一二三四五六七八九")
    private static func normalized(_ text: String) -> String {
        // Mandarin usually reads a year digit by digit, but a date, hour,
        // minute or job number as a cardinal. Convert before stripping punctuation.
        let chars = Array(text.folding(options: .widthInsensitive, locale: nil).lowercased())
        func digit(_ i: Int) -> Bool { chars.indices.contains(i) && chars[i].isASCII && chars[i].isNumber }
        var result = "", i = 0
        while i < chars.count {
            if digit(i) {
                let start = i
                while digit(i) { i += 1 }
                let run = chars[start..<i].compactMap(\.wholeNumberValue)
                if run.count == 2, run[0] != 0 {
                    if run[0] > 1 { result.append(digits[run[0]]) }
                    result.append("十")
                    if run[1] > 0 { result.append(digits[run[1]]) }
                } else {
                    for d in run { result.append(digits[d]) }
                }
                continue
            }
            let c = chars[i]
            if (c == ":" || c == ".") && digit(i - 1) && digit(i + 1) { result.append("点") }
            else if c.isLetter || c.isNumber { result.append(c == "〇" ? "零" : c) }
            i += 1
        }
        return result
    }
}
