import Foundation

/// MOSS sends cumulative text snapshots, without character timestamps. Keep
/// the visible clause anchored to heard PCM, not to packet arrival or a timer.
struct SpokenCaption {
    struct Phrase {
        let text: String
        let offset: Int
        let start: Double
        let end: Double
    }

    private var pages: [Phrase] = []
    private var page = 0
    private var refreshAt = 0
    fileprivate private(set) var pending: String?
    fileprivate private(set) var final = false
    fileprivate private(set) var visible: Phrase?

    mutating func update(_ snapshot: String, final: Bool) {
        guard !self.final, !snapshot.isEmpty else { return }
        // No splitting or shaping on the audio packet path. Coalesce updates
        // until the next visible frame and scrub before any text is displayed.
        pending = snapshot
        self.final = final
        if final { refreshAt = 0 }
    }

    mutating func text(at sample: Int, total: Int?) -> String? {
        guard sample >= 0 else { return nil }
        if let pending, sample >= refreshAt {
            // The suffix may be revised. Never lay out a previously retired
            // page again, even if the server adds punctuation to this phrase.
            let next = Self.split(pending, from: visible?.offset ?? 0, weight: visible?.start ?? 0)
            self.pending = nil
            if !next.isEmpty { pages = next; page = 0 }
        }
        guard let end = pages.last?.end else { return nil }
        // Estimate while streaming (~4.7 Chinese syllables/sec). Once both
        // ends are known, use the measured duration. Never rewind a clause
        // if the audio node resumes a few samples before the pause position.
        let units: Double
        if let total, total > 0, final {
            units = Double(sample) / Double(total) * end
        } else {
            units = Double(sample) / (48_000 * 0.215)
        }
        while page + 1 < pages.count && pages[page+1].start <= units {
            // Wait for a couple of characters before opening a new page.
            if !final, page + 2 == pages.count, pages[page+1].text.count < 3 { break }
            page += 1
        }
        let phrase = pages[page]
        if phrase.offset != visible?.offset || phrase.text != visible?.text {
            visible = phrase
            // Group small changes instead of popping the panel on each word.
            refreshAt = sample + 19_200
        }
        return visible?.text
    }

    /// Prefer punctuation, avoid breaking English words, and operate on
    /// graphemes so accented letters and compound emoji stay together.
    static func split(_ raw: String, from first: Int = 0, weight initial: Double = 0) -> [Phrase] {
        let cleaned = scrub(String(raw.unicodeScalars.prefix(8_000)))
        let chars = Array(cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
        var result: [Phrase] = []
        var start = first, weight = initial
        let punctuation = "。！？!?…；;，,、：:."
        let closing = punctuation + "」』）】》〉”’"
        while start < chars.count {
            if chars[start].isWhitespace { start += 1; continue }
            var end = start, lastSpace: Int?, wide = 0
            let prior = weight
            while end < chars.count {
                let ch = chars[end]
                if ch.isWhitespace { lastSpace = end }
                if !ch.isASCII { wide += 1 }
                end += 1
                if punctuation.contains(ch) {
                    let period = ch == "." && (end == chars.count || chars[end].isWhitespace)
                    if "。！？!?…；;".contains(ch) || period || (ch != "." && end - start >= 6) { break }
                }
                if end - start >= 20 || (wide >= 12 && end - start >= 13) {
                    // Keep the short tail of a clause with the rest rather
                    // than orphaning two characters and a comma on a new page.
                    if end < start+17,
                       let boundary = chars[end..<min(chars.count, start+17)].firstIndex(where: { punctuation.contains($0) }) {
                        end = boundary + 1
                        break
                    }
                    if end < chars.count, chars[end].isASCII && !chars[end].isWhitespace,
                       let space = lastSpace, space - start >= 5 { end = space }
                    break
                }
            }
            while end < chars.count && end - start < 20 && closing.contains(chars[end]) { end += 1 }
            let text = String(chars[start..<end]).trimmingCharacters(in: .whitespaces)
            for ch in text {
                if ch.isASCII && ch.isLetter { weight += 0.38 }
                else if ch.isWhitespace { weight += 0.16 }
                else if "。！？!?…".contains(ch) { weight += 1.3 }
                else if ch.isPunctuation { weight += 0.75 }
                else { weight += 1 }
            }
            result.append(Phrase(text: text, offset: start, start: prior, end: weight))
            start = end
        }
        return result
    }
}

/// A reply's final characters often come after playback.completed. Only the
/// most recently completed speech can finish its current page. Keep it visible
/// until the end of the short grace period or an earlier interruption.
struct LateCaption {
    let run: String
    let turn: String
    private let completed: Double
    private let visible: SpokenCaption.Phrase?
    private var pages: [String] = []
    private var began: Double?
    private var sealed = false

    init(run: String, turn: String, completed: Double, caption: SpokenCaption = SpokenCaption()) {
        self.run = run
        self.turn = turn
        self.completed = completed
        visible = caption.visible
        // A snapshot may arrive between the last visible frame and the
        // playback callback. Never lose that update.
        if let pending = caption.pending {
            receive(pending, now: completed, final: caption.final)
        }
        if pages.isEmpty, let visible {
            pages = [visible.text]
            began = completed
        }
        sealed = caption.final
    }

    mutating func receive(_ text: String, now: Double, final: Bool = true) {
        guard !sealed, now - completed <= 1.5 else { return }
        if !final, let began, now - began < 0.35 { return }
        sealed = final
        let phrases = SpokenCaption.split(text, from: visible?.offset ?? 0)
        guard !phrases.isEmpty else { return }
        let first = phrases.count > 1 && phrases[0].text == visible?.text ? 1 : 0
        var next = phrases.dropFirst(first).prefix(3).map(\.text)
        if phrases.count - first > next.count {
            if next[2].last?.isPunctuation == true || next[2].count >= 20 { next[2].removeLast() }
            next[2] += "…"
        }
        if pages != next {
            pages = next
            began = now
        }
    }

    func text(now: Double) -> String? {
        guard let began, now >= began else { return nil }
        let i = Int((now - began) / 1.6)
        return pages.indices.contains(i) ? pages[i] : nil
    }
}
