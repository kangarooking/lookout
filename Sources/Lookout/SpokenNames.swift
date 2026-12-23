import Foundation

enum SpokenNames {
    // Also used for controls and approvals. Keep ASR guesses out of this list.
    static let aliases: [Engine: [String]] = [
        .codex: ["codex", "扣得克斯", "扣戴克斯", "扣德克斯", "科德克斯", "扣迪克斯", "科迪克斯", "代码助手"],
        .antigravity: ["antigravity", "反重力", "安提格拉维蒂", "安提格雷维蒂", "安蒂格拉维蒂", "安蒂格雷维蒂"],
        .claude: ["claudecode", "claude", "cloudcode", "克劳德代码", "克劳德code", "克劳德扣德",
                  "克洛德代码", "克洛德code", "克劳德", "克洛德", "克劳得"],
        .opencode: ["opencode", "open扣德", "open扣得", "欧本code", "欧朋code", "欧本扣德", "欧朋扣德", "欧喷扣德"],
        .cursor: ["cursoragent", "cursor", "科瑟", "柯瑟", "科索", "科萨"],
        .muse: ["metamuse", "muse", "缪斯助手", "缪斯"],
        .grokbot: ["grokbot", "grok机器人", "grok", "格罗克机器人", "格罗克bot", "格罗克"]
    ]

    static let mishearings: [Engine: [String]] = [
        .codex: ["cortex", "cardex", "codecs", "kodex", "codexx", "codexagent"],
        .claude: ["claudcode", "clodecode", "clawdcode", "claudecodeagent"],
        .antigravity: ["antigraviti", "antigravety", "antigravit", "antigravityagent"],
        .opencode: ["opencoad", "opencodeagent", "openkode"],
        .cursor: ["curser", "kursor", "cursorai"],
        .muse: ["museagent", "谬斯", "缪思", "缪丝"],
        .grokbot: ["grockbot", "grocbot", "grokboat", "grok波特", "格洛克bot", "格洛克机器人"]
    ]

    // Muse is also the first syllable of Museum and MuseScore. Grok is
    // contained in other products and filenames. Never use such a fragment
    // to select an existing desktop conversation for a control or approval.
    static func mentions(_ engine: Engine, in words: String) -> Bool {
        let options = aliases[engine,default:[]]
        guard engine.desktop else { return options.contains(where: words.contains) }
        let tokens = words.split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
        return options.contains { option in
            option.allSatisfy(\.isASCII) ? tokens.contains(Substring(option)) : words.contains(option)
        }
    }

    // Prefer whole names such as "claudecode" over the shorter "claude".
    private typealias Name = (text: String, engine: Engine, uncertain: Bool)
    private static let names: [Name] = Engine.allCases.flatMap { engine -> [Name] in
        let strict = aliases[engine, default: []].map { ($0, engine, false) }
        return strict + mishearings[engine, default: []].map { ($0, engine, true) }
    }.sorted { $0.text.count > $1.text.count }

    // Called only on cleaned dispatch text. Never rewrite a name inside the task
    // or collapse two distinct addressees into one.
    static func normalize(_ words: String) -> String {
        let lead = #"^(?:请|麻烦|你|帮我|给我|先|再|让|叫|用|交给|派给|给|启动|打开|开启|调用|新建|新开|开一个|let)+"#
        let start = words.range(of: lead, options: .regularExpression)?.upperBound ?? words.startIndex
        var rest = words[start...]
        var result = String(words[..<start])
        var last: Engine?
        var uncertain = false
        while let name = names.first(where: { rest.hasPrefix($0.text) }) {
            if last != name.engine { result += name.engine.rawValue }
            last = name.engine
            uncertain = uncertain || name.uncertain
            rest = rest.dropFirst(name.text.count)
            if let join = ["以及", "或者", "和", "与", "跟", "或"].first(where: rest.hasPrefix) {
                result += join
                rest = rest.dropFirst(join.count)
                last = nil
            }
        }
        // Spaces are already gone, so e.g. "Claude Codex" would otherwise
        // consume "claudecode" and leave an unexplained "x".
        guard last != nil, rest.range(of: #"^[a-z0-9]"#, options: .regularExpression) == nil else { return words }
        // MOSS sometimes inserts the pair U+FFFD U+FFFD between a
        // transcribed English name and the Mandarin request. Restrict this
        // repair to a clear request boundary. Never strip damage in its body.
        if (rest.hasPrefix("��") && DispatchIntent.lookup(String(rest.dropFirst(2)))) ||
            ["��帮我","��给我","��替我","��请你","��派","��安排","��分配"].contains(where: rest.hasPrefix) {
            rest = rest.dropFirst(2)
        }
        if uncertain && !startsAction(String(rest)) { return words }
        return result + rest
    }

    static func startsAction(_ text: String) -> Bool {
        if DispatchIntent.lookup(text) { return true }
        let setup = #"(?:派|拍|贴|分配|安排)(?:一?[个项])?(?:活|任务|工作)"#
        let action = #"^(?:请|麻烦|你|先|再|来|去|也)*(?:\#(setup)|帮我|给我|替我|帮忙|写|做|画|生成|创建|实现|开发|制作|设计|整理|修复|检查|翻译|搭建|分析|优化|总结|编写|构建|绘制|测试)(?!什么|了)"#
        return text.range(of: action, options:.regularExpression) != nil
    }
}
