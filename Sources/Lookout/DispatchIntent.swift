import Foundation

/// Conservative transcript hints for spelling recovery and passive UI feedback.
/// A mismatch here must never veto the tool selected by MOSS.
enum DispatchIntent: Equatable {
    case order(Engine)
    case needsTask(Engine)
    case missingAgent
    case ambiguous
    case damaged
    case notAnOrder

    private static let filler = #"^(?:哎呀|哎|诶|嗯|好的|好吧|好|行吧|那就|那你|那么|那个|那|然后|接下来|现在|再|另外|同时|还有|顺便|就|小默|监工|麻烦你|麻烦|请你|请|你能不能|能不能|可不可以|能否|可以|你|我想要|我想|我要|我需要|我希望)+"#
    private static let delegation = #"^(?:帮我|替我|给我|帮忙|请|先|再|去|来|让|叫|用|找|安排给|安排|交给|派给|分给|给|派个活给|派个任务给|派一个任务给|派|拍|启动|打开|开启|调用|开一个|新开|新建|let|委托|交由)+"#
    private static let preface = #"^(?:帮我|给我|替我|帮忙|帮一下忙|麻烦|请|你|它|他|也|来|去|先|再|接着请|顺便|让它|让他|任务是|内容是|具体是|就是|需要|负责|做的是|我想让它|我想让他)+"#
    private static let setup = #"^(?:(?:分派|派发|分配|布置|指派|安排|交代|派|拍|贴|发|接|开|下达|新建|创建|加|领|干|做)(?:一下|点儿?|一?[个项件份条]|一些)?(?:新的?|小)?(?:活儿?|任务|工作|事儿?|单子?)|(?:一?[个项件份条])?(?:新的?|小)?(?:任务|活儿?|工作)|干活|派单|做点事儿?|派点活儿?)"#
    private static let veto = #"^(?:现在|暂时|目前|这次|还是|就|先|还|也|你|这|我)*(?:不|别|没|禁止|算了|暂缓|取消|停|暂停|中止|终止|放弃|等一下|等等|等会|稍等|先别|允许|同意|拒绝|确认|批准|授权|补充|转告|告诉|提醒|回复|发消息|继续|接着|还是|换成|改为|改成|改一下|说一下|查进度|查状态|进度|怎么样|能不能|可以吗|能做什么|是什么|是谁|为什么|怎么|什么|是否|能否|如何|如果|假如|比如|举例|刚才|上次|之前|昨天|在吗|在做|在干|正在|已经|的|和|或者|以及|还有|跟|与|或)"#

    private static func trim(_ text: String, _ pattern: String) -> String {
        text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
    }

    private static func introduction(_ words: String) -> (phrase: String, addressed: String) {
        let phrase = trim(VoiceRules.afterInterjection(words), filler)
        return (phrase, trim(phrase, delegation))
    }

    /// Takes cleaned input. Keep the literal name and all text following it.
    static func addressStart(_ words: String) -> String {
        introduction(words).addressed
    }

    // A trailing withdrawal overrides an earlier request. Keep constraints such
    // as “先别发布” and “先别做动画” intact. A redirect may name an unsupported
    // assistant or an ASR variant that won't occur in the control aliases.
    private static let retraction = #"(?:(?:别|不要|不用|不必|先不)(?:派单?|做|开始|执行|安排|分配|写|画)|算了|不用了|取消吧|撤回派单)(?:了|吧|啊|呀)*$|(?:改让|改交给|改派给|换成让|还是让|还是交给|还是派给|换个助手|换人做)"#

    static func withdrew(_ body: String) -> Bool {
        let task = trim(trim(trim(body, preface), setup), preface)
        let negative = #"^(?:暂时|现在|还是|先)*(?:别|不要|不用|不必|取消|撤回|放弃|算了)"#
        return task.range(of: negative, options: .regularExpression) != nil
            || task.range(of: retraction, options: .regularExpression) != nil
    }

    // “找一下今天的新闻” requests a search. “找小王帮我写” names a
    // new recipient and must not inherit the assistant of the previous turn.
    static func lookup(_ task: String) -> Bool {
        let verb = #"^(?:找一下|找一找|找找|找出|找点|找些|找几条|找一份|找几篇|查找|搜索|搜一下|搜一搜|检索|查询|查一下|查一查|查查|搜集|搜搜|调查|调研|找(?=今天|本周|最新|最近|新闻|资料|有关|关于))"#
        guard let match = task.range(of:verb, options:.regularExpression) else { return false }
        let object = String(task[match.upperBound...])
        return object.count >= 2 && !object.hasSuffix("的")
            && object.range(of:#"^(?:别人|某人|个人|一下|一下子|什么|怎样|怎么样|进度|状态|结果|谁|到了|了|吗|别|不要|取消|停止)|(?:帮我|替我|给我|帮忙|让他|让它|去做|来做|派个活)|(?:完了|好了|到了|怎么样|完成|结束|找过|进度|状态)(?:吗|没|了|呢)*$"#, options:.regularExpression) == nil
    }

    private static func incompleteLookup(_ task: String) -> Bool {
        task.range(of:#"^(?:找|查|搜|查找|检索|查询|搜索|搜集)(?:一下|一?找|一?查|一?搜)?(?:.{0,40}的)?$"#, options:.regularExpression) != nil
    }

    private static func action(_ text: String, requested: Bool) -> Bool {
        guard text.count >= 2, text.range(of: veto, options: .regularExpression) == nil,
              text.range(of: retraction, options: .regularExpression) == nil,
              (lookup(text) || text.range(of: #"(?:了吗|了没|没呢|什么|什么呢|什么啊|呢|过吗|在哪|行不行|怎么样|干嘛|进展|进度)$"#, options: .regularExpression) == nil),
              !["嗯","对","好的","好吧","行吧","可以","没问题","谢谢","再见","随便","稍后","任务","这个","刚才那个","刚才的","之前的","上一个","一样的","照旧"].contains(text)
        else { return false }
        // An explicit delegation need not use a predefined verb. A bare
        // follow-up still needs to sound like work, not an unrelated remark.
        if requested && text.count >= 3 { return true }
        return ["做","写","画","绘","生成","设计","分析","检查","修","搭","建","实现","整理","优化","开发","制作","测试","跑","查","找","读","翻译","总结","处理","编","改","把","将","创建","构建","运行","梳理","导出","比较","列","搜","看","调研","评估","验证","重构","复现","排查","用","润色","撰写","拟","规划","转换"].contains(where:text.hasPrefix)
    }

    static func parse(_ words: String, after waiting: Engine? = nil) -> DispatchIntent {
        guard !words.isEmpty, !VoiceRules.narrationOnly(words) else { return .notAnOrder }
        let (phrase, addressed) = introduction(words)
        // A possible spelling must not fall back to a shorter name or a
        // previous addressee while a second reading is outstanding.
        guard !EnglishAddress.needsCheck(addressed) else { return .notAnOrder }
        let normalized = SpokenNames.normalize(addressed)
        let address = VoiceRules.Address(normalized)
        guard address.requests.isEmpty else { return .notAnOrder }
        if VoiceRules.statusOrControl(phrase) {
            // "然后告诉我结果" is an output instruction, not a status query.
            let stripped = trim(phrase, #"(?:然后|再)?(?:告诉我|汇报|给我|发给我|整理)(?:查询|搜索|检索)?结果$"#)
            let recipient = SpokenNames.normalize(addressStart(stripped))
            let offset = Engine.allCases.first { recipient.hasPrefix($0.rawValue) }?.rawValue.count ?? 0
            let request = trim(String(recipient.dropFirst(offset)), preface)
            guard stripped != phrase, !VoiceRules.statusOrControl(stripped), lookup(request) else { return .notAnOrder }
        }
        guard address.agents.count <= 1 else { return .ambiguous }
        let explicit = addressed != phrase
        let engine: Engine
        if let named = address.agents.first {
            guard normalized.hasPrefix(named.rawValue) else { return .notAnOrder }
            engine = named
            let body = String(normalized.dropFirst(named.rawValue.count))
            if body.range(of: #"^[a-z0-9]"#, options: .regularExpression) != nil { return .ambiguous }
            if ["和","或者","以及","与","或"].contains(where:body.hasPrefix) { return .ambiguous }
            let before = trim(body, preface)
            let after = trim(before, setup)
            let isSetup = before != after
            // “派一个任务” uses a quantity. Only the setup may consume it.
            // Recheck the rest so even a repeated ID such as “一号” still blocks.
            guard address.jobs.isEmpty || (isSetup && VoiceRules.Address(after).jobs.isEmpty)
            else { return .notAnOrder }
            let remainder = trim(after, #"^(?:吧|啊|呀|呗|呢|嘛|啦|好吗|可以吗|好不好|行吗|一下)+$"#)
            if remainder.isEmpty {
                let fullName = addressed == VoiceRules.clean(engine.name)
                    || (engine == .cursor && addressed == "cursoragent")
                    || (engine.desktop && SpokenNames.aliases[engine,default:[]].contains(addressed))
                return (isSetup || explicit || fullName) ? .needsTask(engine) : .notAnOrder
            }
            guard !body.contains("�") else { return .damaged }
            let task = trim(trim(after, filler), preface)
            if incompleteLookup(task) { return .needsTask(engine) }
            guard action(task, requested: explicit || isSetup || before != body) else { return .notAnOrder }
        } else {
            // Do not assign an unrecognized addressee to the previous engine.
            guard address.jobs.isEmpty else { return .notAnOrder }
            guard let waiting else { return .missingAgent }
            engine = waiting
            let body = trim(phrase, preface)
            guard !body.contains("�") else { return .damaged }
            if incompleteLookup(body) { return .needsTask(engine) }
            guard (!body.hasPrefix("找") || lookup(body)),
                  !["给","让","叫","请","交给","派","打开","启动","调用","换","改用","分配","安排"].contains(where:body.hasPrefix),
                  body.range(of: #"^用[a-z]"#, options: .regularExpression) == nil,
                  body.range(of: #"^[a-z0-9]"#, options: .regularExpression) == nil,
                  trim(body,setup) == body,
                  action(body, requested: body != phrase)
            else { return .notAnOrder }
        }
        return .order(engine)
    }

    /// Keep the user's literal text. A suggested shorter form is safe only
    /// when it removes JUST addressing words, not a constraint or subtask.
    static func task(from speech: String, suggested: String, engine: Engine) -> String {
        // parse() has already rejected damage except at a recognized address
        // boundary. Preserve the entire request after it, even if the model
        // drops a detail, changes a filename, or suggests an unrelated task.
        if let boundary = speech.lastIndex(of: "�"),
           parse(VoiceRules.clean(speech)) == .order(engine) {
            return String(speech[speech.index(after:boundary)...]).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        guard !suggested.isEmpty, let match = speech.range(of: suggested, options: .backwards),
              speech[match.upperBound...].allSatisfy({ "。！？!? ,，、.吧呀啊呗".contains($0) || $0.isWhitespace })
        else { return speech }
        let proposal = VoiceRules.clean(suggested)
        guard !proposal.isEmpty else { return speech }
        let header = deduplicationKey(speech, for:engine)
        if header == proposal || ["吧","呀","啊","呗"].contains(where: { header == proposal + $0 }) {
            return String(speech[match])
        }
        return speech
    }

    static func deduplicationKey(_ text: String, for engine: Engine) -> String {
        let words = VoiceRules.clean(text)
        // Use the same address boundary as the model tool guard: a setup
        // like “帮我打开 Rock Boat” names an app but supplies no task.
        let named = engine.desktop ? EnglishAddress.desktopAddress(words) : nil
        var body = named ?? SpokenNames.normalize(addressStart(words))
        if body.hasPrefix(engine.rawValue) {
            body.removeFirst(engine.rawValue.count)
        } else { body = words }
        return trim(trim(trim(body, preface), setup), preface)
    }


}

/// A setup can supply only the name, and only to the immediately following
/// utterance. Revisions recompute the same turn from the same snapshot.
struct DispatchConversation {
    private var waiting: (engine: Engine, at: Date)?
    private var firstTarget: Engine?
    private var withdrawn = false
    private var namedTask: (engine: Engine, body: String)?
    private(set) var addressHint: Engine?
    private(set) var restoredRecipient: Engine?
    private(set) var lostRecipient = false
    private(set) var targetChanged = false
    // For a broken task, retain only an unambiguous, explicit recipient.
    // No task text, permission, or continuation can be inferred from a gap.
    private(set) var clarify: Engine?
    private(set) var previous: Engine?
    private(set) var intent: DispatchIntent = .notAnOrder
    static let lifetime: TimeInterval = 45

    mutating func begin(at now: Date = Date()) {
        previous = waiting.flatMap { now.timeIntervalSince($0.at) < Self.lifetime ? $0.engine : nil }
        waiting = nil
        clarify = nil
        firstTarget = nil
        withdrawn = false
        namedTask = nil
        addressHint = nil
        restoredRecipient = nil
        lostRecipient = false
        targetChanged = false
        intent = .notAnOrder
    }
    mutating func hear(_ text: String, at now: Date = Date()) {
        let words = VoiceRules.clean(text)
        intent = DispatchIntent.parse(words, after: previous)
        restoredRecipient = nil
        addressHint = nil
        // An initial full order and a later anonymous transcript can describe
        // the same utterance. This evidence expires at begin(), never enters
        // the next-turn name history, and cannot supply missing task words.
        if let namedTask, !VoiceSources.destination(words).explicit {
            if !withdrawn && !targetChanged && !lostRecipient,
               DispatchIntent.parse(words) == .missingAgent,
               MossTranscript.sameTaskBody(namedTask.body, text) {
                restoredRecipient = namedTask.engine
                intent = .order(namedTask.engine)
            } else {
                lostRecipient = true
            }
        }
        if intent == .notAnOrder, let desktop = EnglishAddress.desktopAddress(words) {
            // The model can recognize a directed "Grobbot" before the optional
            // on-device reading. Do not change the transcript or control names.
            intent = DispatchIntent.parse(desktop)
        }
        // A server-side revision is not the user changing their mind.
        // Conflicting readings of the same name must not switch recipients.
        let target: Engine?
        switch intent {
        case .order(let name), .needsTask(let name): target = name
        default:
            // The name can be clear even when a word in the task was lost.
            // Never take a mention inside the task as evidence of a recipient.
            let start = SpokenNames.normalize(DispatchIntent.addressStart(words))
            target = Engine.allCases.first {
                start.range(of: "^\($0.rawValue)(?![a-z0-9])", options: .regularExpression) != nil
            }
            // A later rewrite that drops “先别” must not restore the order.
            let body = String(start.dropFirst(target?.rawValue.count ?? 0))
            if DispatchIntent.withdrew(body) { withdrawn = true }
        }
        if let target {
            if let firstTarget, firstTarget != target { targetChanged = true }
            firstTarget = target
        }
        if targetChanged { intent = .ambiguous }
        else if withdrawn || lostRecipient { intent = .notAnOrder }
        // A shorter revision may keep the name but remove the work itself.
        // Only the immediately preceding complete reading may supply a prefix.
        if restoredRecipient == nil { namedTask = nil }
        if let target, !MossTranscript.hasGap(text),
           intent == .order(target) || intent == .needsTask(target),
           restoredRecipient == target || VoiceSources.destination(words).agents == [target] {
            addressHint = target
            if intent == .order(target), restoredRecipient == nil,
               let body = EnglishAddress.bodyAfterName(in:text,engine:target) {
                namedTask = (target, body)
            }
        }
        clarify = nil
        if intent == .damaged, let target {
            let named = SpokenNames.normalize(DispatchIntent.addressStart(words))
            let names = VoiceRules.Address(named)
            let body = String(named.dropFirst(target.rawValue.count))
            if names.agents == [target], names.jobs.isEmpty, names.requests.isEmpty,
               !VoiceRules.statusOrControl(words), !DispatchIntent.withdrew(body),
               body.range(of:#"^(?:帮我|给我|请|替我|找|查|搜索|搜|写|画|整理|做|分析|生成|设计|创建|开发|制作)"#,options:.regularExpression) != nil {
                clarify = target
            }
        }
        if case .needsTask(let engine) = intent {
            waiting = (engine, now)
        } else if let clarify {
            waiting = (clarify, now)
        } else { waiting = nil }
    }
}
