import Foundation

/// A spelling observed by one recognizer is not necessarily an agent name.
/// Inspect only the addressee of a new order. Never rewrite its task body.
enum EnglishAddress {
    // These may also be a person, an unrelated product, or ordinary words.
    // They require a second reading of the same utterance.
    private static let uncertain: [Engine: [String]] = [
        .codex: ["codyx", "cadence", "康德", "cotex", "condex", "condux", "codax", "codeks", "扣地克斯", "卡德克斯"],
        .claude: ["clotcode", "clocode", "cloudcoat", "clodecoat", "claudcoat", "cloco", "克劳德扣", "克劳德口袋"],
        .antigravity: ["antigrav", "antigravitie", "安迪格拉维蒂", "安提格拉维提"],
        .opencode: ["opencoat", "opencoate", "opencold", "openkoud", "欧本扣", "欧朋扣"],
        .cursor: ["crser", "kersir", "cursar", "cursir", "korsor", "科尔瑟", "卡瑟", "扣瑟"],
        .muse: ["慕斯", "穆斯", "myuse", "myooz", "news"],
        .grokbot: ["格洛克", "格若克", "grobbot", "grock", "groc", "grokboard", "rockboat", "rockbot", "grassbot"]
    ]
    // A news request or a third party's bot must never become an address
    // from a single ASR reading, even when the model guesses an agent.
    private static let localCheckOnly: Set<String> = ["news", "grassbot"]

    // Only spellings that sound close and don't designate another common
    // product/person can corroborate a less reliable cloud reading.
    private static let evidence: [Engine: [String]] = [
        .codex: ["cotex", "condex", "condux", "codax", "codeks", "codyx", "卡德克斯"],
        .claude: ["clotcode", "clocode", "cloco", "clodecoat", "claudcoat"],
        .antigravity: ["antigravitie", "安迪格拉维蒂", "安提格拉维提"],
        .opencode: ["opencoate", "opencoat", "opencold", "openkoud"],
        .cursor: ["crser", "kersir", "cursar", "cursir", "korsor", "科尔瑟"],
        .muse: ["myooz", "myuse"],
        .grokbot: ["grokboard", "grockbord", "grockboard"]
    ]
    private struct Spelling {
        let token: String
        let engine: Engine
        let requiresCheck: Bool
    }
    private static let variants = Engine.allCases.flatMap { engine -> [Spelling] in
        let known = SpokenNames.mishearings[engine, default: []].map { Spelling(token:$0, engine:engine, requiresCheck:false) }
        let possible = uncertain[engine, default: []].map { Spelling(token:$0, engine:engine, requiresCheck:true) }
        return known + possible
    }.sorted { $0.token.count > $1.token.count }

    struct Candidate {
        let engine: Engine
        let corrected: String
        let needsEvidence: Bool
    }

    // Reject a shorter match when it merely begins a standard name
    // (e.g. "antigrav" in "Antigravity", or 克劳德扣 in 克劳德扣德).
    private static func variant(_ address: String) -> Spelling? {
        guard let v = variants.first(where: { address.hasPrefix($0.token) }),
              address.dropFirst(v.token.count).first?.isASCII != true,
              !SpokenNames.aliases[v.engine, default: []].contains(where: {
                  $0.count >= v.token.count && address.hasPrefix($0)
              }) else { return nil }
        return v
    }

    static func needsCheck(_ address: String) -> Bool {
        variant(address)?.requiresCheck == true
    }

    private static let desktopNames = Engine.allCases.filter(\.desktop).flatMap { engine -> [Spelling] in
        let canonical = SpokenNames.aliases[engine,default:[]].map { Spelling(token:$0,engine:engine,requiresCheck:false) }
        return canonical + variants.filter { $0.engine == engine && !localCheckOnly.contains($0.token) }
    }.sorted { $0.token.count > $1.token.count }

    // A model tool call can arrive before the optional local ASR check.
    // Match an addressee in a delegation, never a sound-alike in the task.
    // Use this ONLY to verify the model's chosen recipient. Leave the user's
    // actual transcript, approval aliases and cancellation commands alone.
    static func desktopAddress(_ words: String) -> String? {
        let start = DispatchIntent.addressStart(words)
        let address = start.replacingOccurrences(
            of:#"^(?:那个叫做?|这个叫做?|一个叫做?|名叫|名字叫|我说的是|我指的是|就是那个|那个|一下|我的|电脑上的|桌面上的)+"#,
            with:"",options:.regularExpression)
        guard let match = desktopNames.first(where: { address.hasPrefix($0.token) }) else { return nil }
        let prefix = words.dropLast(address.count)
        let directed = prefix.range(of:#"(?:让|给|叫|请|用|交给|派给|启动|打开|开启|调用|安排|委托|我说的是|我指的是)"#,
                                    options:.regularExpression) != nil
        let tail = String(address.dropFirst(match.token.count)).replacingOccurrences(
            of:#"^的?(?:这个|那个)?(?:助手|智能体|应用|软件|机器人)"#,with:"",options:.regularExpression)
        guard directed || tail.range(of:#"^(?:帮我|替我|给我|派个任务|派个活|帮忙)"#,options:.regularExpression) != nil else { return nil }
        let canonical = match.engine.rawValue + tail
        if DispatchIntent.withdrew(tail) { return canonical } // allow VoiceSources to revoke
        switch DispatchIntent.parse(canonical) {
        case .order(match.engine), .needsTask(match.engine): return canonical
        default: return nil
        }
    }

    static func candidate(in raw: String, includeBare: Bool = false) -> Candidate? {
        let words = VoiceRules.clean(raw)
        let address = DispatchIntent.addressStart(words)
        guard let name = variant(address) else { return nil }
        var suffix = address.dropFirst(name.token.count)
        if suffix.hasPrefix("��") { suffix = suffix.dropFirst(2) }
        // Never promote an uncertain name for a question, command or approval.
        // The same conservative action boundary is used by the dispatcher.
        guard (includeBare && suffix.isEmpty) || SpokenNames.startsAction(String(suffix)) else { return nil }
        let offset = words.count - address.count
        if localCheckOnly.contains(name.token) {
            guard !suffix.isEmpty, explicitDelegation(String(words.prefix(offset))) else { return nil }
        }
        guard let range = rawRange(in: raw, start:offset, token:name.token) else { return nil }
        let replacement = raw.replacingCharacters(in:range, with:name.engine.name)
        let fixed = MossTranscript.input(replacement)
        guard !MossTranscript.hasGap(fixed) else { return nil }
        switch DispatchIntent.parse(VoiceRules.clean(fixed)) {
        case .needsTask(name.engine), .order(name.engine):
            return Candidate(engine:name.engine, corrected:fixed, needsEvidence:name.requiresCheck || suffix.isEmpty)
        default: return nil
        }
    }

    // Split only at a verified, leading name. Keep the rest byte-for-byte for
    // the same-turn comparison, including operators, paths and exclusions.
    static func bodyAfterName(in raw: String, engine: Engine) -> String? {
        let words = VoiceRules.clean(raw)
        let address = DispatchIntent.addressStart(words)
        let names = SpokenNames.aliases[engine,default:[]] + SpokenNames.mishearings[engine,default:[]]
        guard let token = names.filter({ address.hasPrefix($0) }).max(by:{ $0.count < $1.count }),
              let range = rawRange(in:raw, start:words.count - address.count, token:token) else { return nil }
        return String(raw[range.upperBound...])
    }

    /// Recover the original range rather than normalizing punctuation, paths,
    /// whitespace, or repeated words in the rest of a dictated task.
    private static func rawRange(in raw: String, start: Int, token: String) -> Range<String.Index>? {
        var pos = 0, first: String.Index?
        for i in raw.indices {
            let part = VoiceRules.clean(String(raw[i]))
            guard !part.isEmpty else { continue }
            if pos == start { first = i }
            pos += part.count
            if pos >= start + token.count, let first {
                let range = first..<raw.index(after:i)
                return VoiceRules.clean(String(raw[range])) == token ? range : nil
            }
        }
        return nil
    }

    private static func explicitDelegation(_ prefix: String) -> Bool {
        prefix.range(of:#"^(?:请|麻烦|现在|你|先|再|帮我|给我|能不能|可以|一下)*(?:让|叫|交给|派给|委托给|安排|调用|请)$"#,options:.regularExpression) != nil
    }

    // Look at the beginning of one utterance while MOSS is still listening.
    // Keep only the assistant identity. Do not pass partial task text, numbers,
    // approval words, or a free-form local transcription into model context.
    static func openingRecipient(_ local: String, canonicalOnly: Bool = false) -> Engine? {
        let words = VoiceRules.clean(local)
        let address = DispatchIntent.addressStart(words)
        guard !MossTranscript.hasGap(local), explicitDelegation(String(words.dropLast(address.count))) else { return nil }
        let matches = Engine.allCases.filter { engine in
            let tokens = canonicalOnly ? [VoiceRules.clean(engine.name)] :
                SpokenNames.aliases[engine,default:[]] + SpokenNames.mishearings[engine,default:[]] + evidence[engine,default:[]]
            guard let token = tokens.filter({ address.hasPrefix($0) }).max(by:{ $0.count < $1.count }) else { return false }
            let tail = String(address.dropFirst(token.count))
            guard SpokenNames.startsAction(tail), !DispatchIntent.withdrew(tail) else { return false }
            return DispatchIntent.parse("让" + engine.rawValue + tail) == .order(engine)
        }
        return matches.count == 1 ? matches.first : nil
    }

    static func corroborates(_ candidate: Candidate, local: String) -> Bool {
        let words = VoiceRules.clean(local)
        guard !words.isEmpty, !MossTranscript.hasGap(words) else { return false }
        let address = DispatchIntent.addressStart(words)
        let engine = candidate.engine
        // With no surrounding action, do not accept a second near match.
        let fullName = VoiceRules.clean(engine.name)
        if DispatchIntent.addressStart(VoiceRules.clean(candidate.corrected)) == fullName {
            return address == fullName && DispatchIntent.parse(words) == .needsTask(engine)
        }
        let tokens = SpokenNames.aliases[engine, default: []] + SpokenNames.mishearings[engine, default: []] + evidence[engine,default:[]]
        guard let token = tokens.filter({ address.hasPrefix($0) }).max(by: { $0.count < $1.count }) else { return false }
        let tail = String(address.dropFirst(token.count))
        guard SpokenNames.startsAction(tail) else { return false }
        // This second pass supplies a name only. It cannot invent an action.
        let verified = engine.rawValue + tail
        switch DispatchIntent.parse(verified) {
        case .needsTask(engine), .order(engine): return true
        default: return false
        }
    }

    // Sometimes the cloud keeps both sides of a short question but drops
    // the entire English name, e.g. 请你给[ ]派个任务. Require the same frame
    // locally and a complete name. Never fill in a recipient for actual work.
    static func missingSetup(_ raw: String) -> Bool {
        VoiceRules.clean(raw).range(of: #"^(?:请|你|帮我|麻烦|先|再)*(?:给|让|叫)(?:派|安排|分配)(?:一?[个项])?(?:活儿?|任务|工作)$"#,
                                   options:.regularExpression) != nil
    }

    static func restoreSetup(_ raw: String, local: String) -> Candidate? {
        guard missingSetup(raw) else { return nil }
        let words = VoiceRules.clean(local)
        let address = DispatchIntent.addressStart(words)
        for engine in Engine.allCases {
            let name = VoiceRules.clean(engine.name)
            guard address.hasPrefix(name) else { continue }
            let localTail = String(address.dropFirst(name.count))
            let original = VoiceRules.clean(raw)
            // A built-in mic sample had the exact name but 快个任务 locally.
            // The action must already be present in full in the cloud text.
            let tail = localTail == "快个任务" ? "派个任务" : localTail
            let checked = String(words.dropLast(localTail.count)) + tail
            guard !tail.isEmpty, original.hasSuffix(tail),
                  DispatchIntent.parse(checked) == .needsTask(engine),
                  let range = rawRange(in:raw, start:original.count - tail.count, token:tail) else { return nil }
            var corrected = raw
            corrected.insert(contentsOf:" " + engine.name + " ", at:range.lowerBound)
            guard DispatchIntent.parse(VoiceRules.clean(corrected)) == .needsTask(engine) else { return nil }
            return Candidate(engine:engine, corrected:corrected, needsEvidence:true)
        }
        return nil
    }

    static func possibleUnclearRecipient(_ words: String) -> Bool {
        let address = DispatchIntent.addressStart(words)
            .replacingOccurrences(of: #"^(?:告诉|转告|提醒|通知|跟|对|发给|补充给|发消息给)+"#,
                                  with: "", options: .regularExpression)
        return variant(address) != nil
    }
}

/// The server announces speech after it has already started. Keep a small
/// pre-roll and the beginning of this turn, never an entire conversation.
struct NameAudioWindow {
    private var preRoll: [Data] = []
    private var opening = Data()
    private var collecting = false
    static let maximum = 5 * 16_000 * 2
    var preview: Data? { collecting && opening.count >= 4 * 16_000 * 2 ? opening : nil }

    mutating func receive(_ packet: Data) {
        guard packet.count == 640 else { return }
        preRoll.append(packet)
        if preRoll.count > 50 { preRoll.removeFirst() }
        if collecting && opening.count < Self.maximum { opening.append(packet) }
    }

    mutating func begin() {
        opening = Data()
        opening.reserveCapacity(Self.maximum)
        for packet in preRoll { opening.append(packet) }
        collecting = true
    }

    mutating func finish() -> Data {
        collecting = false
        defer { opening = Data(); preRoll.removeAll() }
        return opening
    }
}
