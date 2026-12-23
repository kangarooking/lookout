import Foundation

/// Convert attachment links into ordinary punctuation for spoken task results.
/// The object replacement character exists only during this transformation.
enum SpokenReport {
    private static let file = "\u{FFFC}"

    static func text(_ source: String) -> String {
        let body = flattenLinks(source)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.contains(file) else { return body }

        // A link on its own line is often a bulleted download beneath a colon.
        let normalized = body
            .replacingOccurrences(of: #"\h+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^ ?(?:[-*+]|\d+[.)、])? ?(?:下载链接|附件|文件路径|文件)?[：:]? ?(?=\x{FFFC})"#,
                                  with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\x{FFFC}(?:[\s、，,]*\x{FFFC})+"#, with: file, options: .regularExpression)
        var rest = normalized[...], compact = ""
        while let mark = rest.firstIndex(of: "\u{FFFC}") {
            compact += rest[..<mark]
            rest = rest[rest.index(after: mark)...].drop(while: { $0 == " " })
            while compact.last?.isWhitespace == true { compact.removeLast() }
            // Keep a noun inside a sentence. Drop a trailing attachment and
            // close the preceding clause once, even across paragraph breaks.
            if let next = rest.first, !next.isNewline, !"。！？".contains(next) {
                compact += "文件"
                continue
            }
            while let last = compact.last, last.isWhitespace || "：:，,、".contains(last) { compact.removeLast() }
            let stop = rest.first.flatMap { "。！？".contains($0) ? rest.removeFirst() : nil }
            if let last = compact.last, !"。！？.!?".contains(last) { compact.append(stop ?? "。") }
        }
        compact += rest
        compact = compact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard compact.contains(where: { $0.isLetter || $0.isNumber }) else {
            return "文件链接请在任务详情中查看。"
        }
        if let last = compact.last, !last.isPunctuation { return compact + "。" }
        return compact
    }

    // Preserve surrounding prose when an agent writes a path without Markdown.
    private static func plain(_ part: Substring) -> String {
        guard part.contains("/") else { return String(part) }
        return String(part)
            .replacingOccurrences(of: #"(?i)https?://[^\s，。；！？、]+"#, with: "链接", options: .regularExpression)
            .replacingOccurrences(of: #"(?im)(^|[\s：:，。])(?:file://|sandbox:)?(?:~|\.\.?)?/(?![/\s])[^\n，。；！？]{0,4096}?\.[a-z][a-z0-9]{0,9}(?=$|[\s，。；！？])"#,
                                  with: "$1" + file, options: .regularExpression)
    }

    private static func flattenLinks(_ source: String) -> String {
        var rest = source[...]
        var output = ""
        while let match = rest.firstMatch(of: #/\x60([^\x60\n]*)\x60|!?\[([^\[\]\n]*)\]\(/#) {
            output += plain(rest[..<match.range.lowerBound])
            rest = rest[match.range.upperBound...]
            if let code = match.1 {
                output += plain(code) == file ? file : String(match.0)
                continue
            }
            // Agents emit unescaped spaces, nested parentheses and escaped
            // delimiters in local filenames. Scan to the matching closing ')'.
            var depth = 1, escaped = false
            let end = rest.firstIndex { char in
                if char.isNewline { return true }
                if escaped { escaped = false; return false }
                if char == "\\" { escaped = true }
                if char == "(" { depth += 1 }
                if char == ")" { depth -= 1 }
                return depth == 0
            }
            guard let end, depth == 0 else {
                // Don't repeatedly scan the same malformed line for a closing ')'.
                let stop = end ?? rest.endIndex
                output += match.0
                output += plain(rest[..<stop])
                rest = rest[stop...]
                continue
            }
            let target = rest[..<end].trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "<>")))
            rest = rest[rest.index(after: end)...]
            let label = String(match.2 ?? "")
            if target.lowercased().starts(with: #/^(?:https?:\/\/|#)/#), !match.0.hasPrefix("!") {
                output += label.isEmpty || label.contains("://") ? "链接" : label
            } else {
                output += file
            }
        }
        output += plain(rest)
        return output
    }
}

extension SpokenReport {
    /// Speak the first complete headlines, never the introduction alone. The
    /// caller supplies the redacted report. Do not infer news from a checklist,
    /// splice partial titles, or count links in the supporting paragraphs.
    static func headlineDigest(_ report: String, limit: Int = 130) -> String? {
        guard limit > 0, !report.contains("~~~"), !report.contains("```") else { return nil }
        var titles = [String]()
        var seen = Set<String>()
        var hasBody = false
        var countIsClear = true
        // A gap, repeated numbering, mixed list or missing paragraph means
        // the list's extent is unclear. Fall back to the ordinary summary.
        for row in report.split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in:.whitespaces)
            guard !line.isEmpty else { continue }
            guard let item = line.wholeMatch(of: #/([0-9]+)[.、)]\h*(.*)/#) else {
                if line.contains(#/未经(?:证实|核实|确认)|未获证实|尚未证实|无法(?:核实|确认)|有待核实|仅为示例|以下为假设|传闻|网传|虚构/#) {
                    return nil
                }
                if line.contains(#/仅列|节选|未完待续|省略其余|下略|其他略/#)
                    || (titles.isEmpty && line.contains(#/[0-9一二两三四五六七八九十百]+\h*条/#)) {
                    countIsClear = false
                }
                if !titles.isEmpty && line.contains(where: \.isLetter) { hasBody = true }
                continue
            }
            guard titles.isEmpty || hasBody, item.1 == String(titles.count + 1),
                  let marked = item.2.wholeMatch(of: #/\*\*([^*]+)\*\*/#) else { return nil }
            let title = marked.1.trimmingCharacters(in:.whitespaces)
            guard seen.insert(title).inserted, (5...256).contains(title.count),
                  !title.hasSuffix("…"), !title.hasSuffix("..."),
                  !title.contains(#/[\[\]<>〈〉*@\\\/\x60�]|\d{7}|[a-zA-Z0-9_-]{24}|(?i:[a-z0-9_-]+\.[a-z]{2,}|api[ _-]?key|token|secret|password|bearer|sk-|ghp_)/#),
                  !title.contains(#/密码|密钥|验证码|凭据|令牌|手机号|身份证|银行卡|已隐藏|建议|请|务必|点击|执行|运行命令|打开终端|允许一次|需要授权|同意授权|转账|汇款|立即|下一步|操作步骤|风险提示|注意事项|免责声明|如何|教程|(?:^|[，。；！？：])(?:先|再|授权|输入|下载|打开|安装|运行|登录|批准|删除|发送|使用|更新|升级|操作)/#)
            else { return nil }
            titles.append(title)
            hasBody = false
        }
        guard titles.count >= 2, hasBody else { return nil }

        // Positive evidence of reported events in each spoken headline.
        // Leave qualifiers such as “拟”, “有望”, “据报道” intact.
        let headlines = titles.prefix(3).prefix { title in
            title.contains(#/.+(?:发布|推出|新增|公布|更新|宣布|亮相|开源|上线|获批|首次|启动|合作|升级|融资|收购|增长|下降|突破|暂停|成立|开放|扩大|披露|达成|获得|签署|恢复|完成|下调|上调|入选|揭晓|开幕|落地)/#)
        }
        for n in [3, 2] where headlines.count >= n {
            let spoken = headlines.prefix(n).map { title in
                title + ("。！？.!?".contains(title.last ?? " ") ? "" : "。")
            }.joined()
            let more = titles.count > n ? "其余见任务详情。" : ""
            let count = countIsClear ? "共列出\(titles.count)条。" : ""
            let digest = count + spoken + more
            if digest.count <= limit { return digest }
        }
        return nil
    }
}
