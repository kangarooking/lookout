import Foundation
import OSLog

// Nothing here is persisted. Only the very next substantive utterance can
// confirm a clearly addressed but unsubmitted order. Always require a new
// start_job on that turn, matching both the voice and the previously named agent.
struct VoiceRetry {
    private struct Order {
        let engine: Engine
        let prompt: String
        let at: Date
    }
    private var queued: Order?
    private var current: Order?
    mutating func offer(_ engine: Engine, prompt: String, now: Date = Date()) {
        guard !MossTranscript.hasGap(prompt), !prompt.isEmpty else { return }
        queued = Order(engine:engine,prompt:prompt,at:now)
    }
    mutating func begin() {
        current = queued
        queued = nil
    }
    mutating func hear(_ text: String, now: Date = Date()) -> Engine? {
        // A correction to the prior turn makes its earlier offer stale.
        queued = nil
        guard let order = current, now.timeIntervalSince(order.at) < 30,
              VoiceRules.clean(text) == "确认派给" + VoiceRules.clean(order.engine.name)
        else { current = nil; return nil }
        return order.engine
    }
    func prompt(for engine: Engine, now: Date = Date()) -> String? {
        guard let order = current, order.engine == engine, now.timeIntervalSince(order.at) < 30 else { return nil }
        // Only for binding and duplicate detection. MOSS supplies the task
        // from the previous turn when the user confirms the recipient.
        return order.prompt
    }
}

// One voice submission per desktop app, in this listening session only.
// Only a pre-submit draft conflict can make that exact message retryable.
struct DesktopVoiceOrder {
    let job: Int
    let body: String
    let key: String
    var blocked = false
}

// Only fixed codes reach the unified log. Do not interpolate user text,
// model text, files, tool arguments or command output.
enum DispatchTrace: String {
    case followedUp, noTool, conflictingNames, missingRecipient, taskGap, waitingForTask
    case staleTurn, duplicate, registered, launchRefused, invalidCall, localAgreement
    private static let logger = Logger(subsystem:"cn.lookout.agent", category:"Dispatch")
    func record() { Self.logger.notice("outcome=\(self.rawValue, privacy: .public)") }

    static func classify(_ result: String) -> Self {
        if result.hasPrefix("已把补充要求发给") { return .followedUp }
        if result.hasPrefix("已登记") { return .registered }
        if result.contains("没听清") { return .taskGap }
        if result.contains("刚派过") || result.contains("已处理一项") { return .duplicate }
        if result.contains("上一句") || result.contains("对应到完整") || result.contains("转写已更新") { return .staleTurn }
        if result.contains("哪位助手") || result.contains("哪一项") { return .missingRecipient }
        if result.contains("不同的助手") { return .conflictingNames }
        if result.contains("做什么") { return .waitingForTask }
        if result.contains("工具未注册") || result.contains("请确定") { return .invalidCall }
        return .launchRefused
    }
}

// The model selects the operation and the job. Keep user-supplied evidence
// separate from assistant turns, notifications and Agent output. Never use a
// keyword list to decide what counts as an assignment or a follow-up.
struct VoiceSources {
    private var earlier = [String]()
    private(set) var revoked = false
    private var current = ""

    mutating func begin() {
        if !current.isEmpty { earlier.append(current) }
        earlier = Array(earlier.suffix(12))
        current = ""
        revoked = false
    }
    mutating func update(_ text: String, conflicting: Bool) {
        // Do not let an explicit refusal supply future authority to launch
        // a process, even if a later revision omits the negation.
        let words = VoiceRules.clean(text)
        let address = EnglishAddress.desktopAddress(words) ?? SpokenNames.normalize(DispatchIntent.addressStart(words))
        let withdrawal = Engine.allCases.contains {
            address.hasPrefix($0.rawValue) && DispatchIntent.withdrew(String(address.dropFirst($0.rawValue.count)))
        }
        if conflicting || withdrawal || words.range(of:#"^(?:(?:请|你|我|先|暂时|现在|算了)*(?:别|不要|不用|不必|不需要|不想|禁止|没说)(?:再)?(?:让|给|叫|派|启动|确认派给|打开|安排|委托|用|请|交给|调用|开启)|算了$)"#,options:.regularExpression) != nil {
            revoked = true
            earlier.removeAll()
        }
        current = revoked ? "" : words
    }

    func hasRecipient(_ engine: Engine, quoted: String, mentioned: Bool, restored: Engine? = nil) -> Bool {
        if revoked { return false }
        if let restored { return restored == engine }
        if engine.desktop {
            // Sending into a desktop app can reach an existing account. A
            // product mention, the word "bot", or a fabricated quote is not
            // evidence of a recipient. Preserve named setups across turns.
            func recipient(in source: String) -> Set<Engine> {
                let target = Self.destination(source)
                if target.explicit { return target.agents }
                // A name may come at the end, e.g. “把这份清单交给 Muse”.
                guard let verb = source.range(of:#"(?:交给|派给|委托给|转给|让|叫|请|用)"#,
                                              options:[.regularExpression,.backwards]) else { return [] }
                return Self.destination(String(source[verb.upperBound...])).agents
            }
            let now = recipient(in:current)
            if !now.isEmpty { return now == [engine] }
            if mentioned { return true }
            // For an unsubmitted order, the last named choice wins. Never
            // revive an earlier setup after the user selected somebody else.
            for source in earlier.reversed() {
                let previous = recipient(in:source)
                if !previous.isEmpty { return previous == [engine] }
            }
            return false
        }
        if mentioned { return true }
        let alias = VoiceRules.clean(quoted)
        // MOSS may hear a name differently from the written transcript. Let
        // it cite the actual spoken form, even when no local alias exists.
        return (earlier + [current]).contains { source in
            VoiceRules.Address(source).agents.contains(engine)
                || SpokenNames.normalize(DispatchIntent.addressStart(source)).hasPrefix(engine.rawValue)
                || (alias.count >= 2 && source.contains(alias))
                || source.split(whereSeparator: { !$0.isASCII || !$0.isLetter })
                    .contains { $0.count >= 5 && engine.rawValue.hasSuffix($0) }
        }
    }

    // Only cross-check an explicitly addressed recipient. A date, product
    // name or request number inside the task is not its destination.
    static func destination(_ words: String) -> VoiceRules.Address {
        let leading = DispatchIntent.addressStart(words).replacingOccurrences(
            of:#"^(?:转告|告诉|通知|提醒|补充给|发给|跟|和|对)"#,with:"",options:.regularExpression)
        let normalized = EnglishAddress.desktopAddress(words) ?? SpokenNames.normalize(leading)
        if let agent = Engine.allCases.first(where: { normalized.hasPrefix($0.rawValue) }) {
            let tail = normalized.dropFirst(agent.rawValue.count)
            if agent.desktop, let next = tail.first, next.isASCII && (next.isLetter || next.isNumber) {
                // E.g. MuseScore, museum. Splitting at "Muse" would address an unrelated window.
                return VoiceRules.Address("")
            }
            if let join = ["以及","或者","和","与","跟","或"].first(where: tail.hasPrefix) {
                let rest = tail.dropFirst(join.count)
                if let second = Engine.allCases.first(where: { rest.hasPrefix($0.rawValue) }),
                   agent.desktop || second.desktop {
                    return VoiceRules.Address(agent.rawValue + "和" + second.rawValue)
                }
            }
            return VoiceRules.Address(agent.rawValue)
        }
        let id = #"^(?:任务编号|编号|第)?[0-9零〇一二两三四五六七八九十百千万]+号(?!的|当天|之前|之后|到|至)"#
        guard let match = leading.range(of:id,options:.regularExpression) else { return VoiceRules.Address("") }
        return VoiceRules.Address(String(leading[match]))
    }

    // Older task records can contain a transcript appendix. Never copy it
    // into a new message, a status report or a retry.
    private static let legacyAppendix = "\n\n语音转写供核对（可能有同音字，请保留用户的限制，要求冲突时先询问）\n"
    static func summary(_ text: String) -> String {
        guard let marker = text.range(of:legacyAppendix) else { return text }
        return String(text[..<marker.lowerBound])
    }
}

/// MOSS owns routing and wording. These checks only veto specific changes
/// in side effects. They never choose an agent, rewrite a task or add speech
/// to the payload. A veto lets the speaker clarify the missing constraint.
enum HandoffCheck {
    private static let decline = "这版指令和原话的操作限制不一致，未发送。请确认要保留的限制。"
    private static let negative = #"(?:先别|别|不准|不许|不要|禁(?:止)?|不可|切勿|无需|不用|暂缓|不得|暂不|不能|不允许|不)(?:再|去|直接|自动|擅自|对外|实际|做|执行|进行|任何|帮我|把它|往外){0,3}"#
    private static let effects = [
        #"(?:发布|上线|推送到|部署到|发出去|公开发布|发到网上)"#,
        #"(?:删除|删掉|清空|移除|抹掉)(?:全部|所有|这些|整个|原来(?:的)?|项目中(?:的)?)?(?:文件|目录|数据库|仓库|项目|硬盘|磁盘|数据)"#,
        #"(?:发送邀请|发出邀请|约人|发邮件|发送邮件|发送短信)"#,
        #"(?:付款|支付|转账|汇款|下单购买)"#
    ]
    static func objection(source: String, body: String) -> String? {
        let spoken = source.filter { !$0.isWhitespace }
        let task = body.filter { !$0.isWhitespace }
        func has(_ s:String, _ regex:String) -> Bool { s.range(of:regex,options:.regularExpression) != nil }
        for effect in effects {
            let prohibition = negative + effect
            let denied = has(spoken,prohibition)
            if denied && !has(task,prohibition) { return decline }
            let positive = task.replacingOccurrences(of:prohibition,with:"",options:.regularExpression)
            // References to already published material are not instructions.
            if has(positive,#"(?:^|[，,。；;、]|请|然后|并|立即|直接|帮我|同时|再|且|并且|接着)"# + effect + #"(?!了|的|过|于|时间|日期|情况|会|记录|历史)"#),
               denied || !has(spoken,effect) { return decline }
        }
        return nil
    }
}
