import Foundation
import XCTest
@testable import Lookout

// Exercise MossVoice's real turn → response → tool binding as well as Desk.
private extension MossProbe {
    func openDesk() async throws -> DeskFixture {
        let voice = MossVoice(makeSocket: { self }, makeAudio: { _ in self }, permission: { true })
        let fixture = try DeskFixture(voice: voice)
        await connect(to: fixture.desk)
        return fixture
    }

    func connect(to desk: Desk) async {
        sendEvent = nil
        desk.voice.start(key: "test-only", instructions: VoiceRules.instructions, tools: VoiceRules.tools)
        for _ in 0..<100 where sendEvent == nil { await Task.yield() }
        event("session_attached")
        event("session.updated", ["error": "", "tools": VoiceRules.tools.compactMap { $0["name"] as? String }])
        XCTAssertTrue(desk.live)
    }

    func say(_ turn: Int, _ words: String) {
        event("input.speech.started")
        event("input.speech.stopped")
        event("input.transcript.done", ["turn": String(turn), "text": words])
        event("input.completed", ["turn": String(turn), "run_id": "r\(turn)", "outcome": "response"])
    }

    func revise(_ turn: Int, _ words: String) {
        event("input.transcript.revised", ["turn": String(turn), "text": words])
    }

    @discardableResult func requestJob(_ turn: Int, _ engine: Engine, _ task: String) throws -> String {
        let id = UUID().uuidString
        let args = try JSONEncoder().encode(["agent": engine.rawValue, "task": task])
        event("response.function_call_arguments.done", [
            "call_id": id, "response_id": "r\(turn)", "name": "start_job",
            "arguments": String(decoding: args, as: UTF8.self)
        ])
        let result = try XCTUnwrap(sent.last?["item"] as? Object)
        XCTAssertEqual(result["call_id"] as? String, id)
        XCTAssertEqual(result["type"] as? String, "function_call_output")
        event("conversation.item.created", ["item": result])
        return try XCTUnwrap(result["output"] as? String)
    }
}

final class ConversationDispatchTests: XCTestCase {
    @MainActor func testSameTurnCanLoseOnlyTheAddressForEveryAgent() async throws {
        for engine in Engine.allCases {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            let first = "请让 \(engine.name) 帮我计算三十七加二十六等于多少？只回复数字，不要做其他操作。"
            let revised = "帮我计算，三十七加二十六等于多少？ 只回复数字，不要做其他操作。"
            p.say(1, first)
            XCTAssertTrue(p.sent.contains { $0["action"] as? String == "session.thinking.append" &&
                ($0["content"] as? String)?.contains(engine.name) == true },engine.name)
            p.revise(1,revised)
            XCTAssertEqual(env.desk.voiceLog.last?.text,revised)
            XCTAssertTrue(env.agents.isEmpty)
            let wrong: Engine = engine == .muse ? .codex : .muse
            try p.requestJob(1,wrong,"自行回答")
            XCTAssertTrue(env.agents.isEmpty)
            let task = "计算 37 + 26，只回复数字，不要做其他操作。"
            try p.requestJob(1,engine,task)
            XCTAssertEqual(env.agents.map(\.engine),[engine],engine.name)
            XCTAssertEqual(env.agents.first?.prompts,[task])
            p.revise(1,first)
            try p.requestJob(1,engine,"另做一项任务")
            XCTAssertEqual(env.agents.count,1)
        }
    }

    @MainActor func testDroppedAddressCannotAuthorizeAChangedTaskOrAnotherTurn() async throws {
        let body = "帮我计算 8-4，只回复数字，不要做其他操作。"
        for revision in ["帮我计算 84，只回复数字，不要做其他操作。", "帮我计算 8-4，只回复数字。",
                         "不要让 Muse " + body, "请让 Grok Bot " + body, "给 Muse 派个活", "允许一号", "取消一号",
                         "帮我计算 8�4，只回复数字，不要做其他操作。", ""] {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            p.say(1,"请让 Muse " + body)
            p.revise(1,revision)
            p.revise(1,body)
            try p.requestJob(1,.muse,body)
            XCTAssertTrue(env.agents.isEmpty,revision)
        }
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1,"请让 Muse " + body)
        p.revise(1,body)
        p.event("response.ended",["turn_id":"1","run_id":"r1","status":"completed"])
        XCTAssertTrue(env.desk.dispatchHint?.contains("还没有提交任务") == true)
        XCTAssertTrue(env.agents.isEmpty)
        p.say(2,body)
        try p.requestJob(2,.muse,body)
        XCTAssertTrue(env.agents.isEmpty)
    }

    @MainActor func testOrderWithdrawalIsStickyForAllAgents() async throws {
        for engine in Engine.allCases {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            let words = "请让 \(engine.name) 帮我写标题"
            p.say(1,words)
            p.revise(1,words + "，先别做了。")
            p.revise(1,words)
            try p.requestJob(1,engine,"写标题")
            XCTAssertTrue(env.agents.isEmpty,engine.name)
        }
    }

    func testDroppedPrefixRequiresMatchingNumbersOperatorsPathsAndRestrictions() {
        let body = "帮我检查 My  Docs/a-b.swift，只改 7-3，先别发布。"
        XCTAssertTrue(MossTranscript.sameTaskBody(body,body))
        for revised in ["帮我检查 My Docs/a-b.swift，只改 7-3，先别发布。",
                        "帮我检查 My  Docs/ab.swift，只改 7-3，先别发布。",
                        "帮我检查 My  Docs/a-b.swift，只改 73，先别发布。",
                        "帮我检查 My  Docs/a-b.swift，只改 7-4，先别发布。",
                        "帮我检查 My  Docs/a-b.swift，只改 7-3，先发布。"] {
            XCTAssertFalse(MossTranscript.sameTaskBody(body,revised),revised)
        }
    }

    @MainActor func testGrobbotRequiresAnExplicitDelegationAndARealTool() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        let task = "帮我计算八十四减二十九等于多少？只回复数字，不要做其他操作。"
        let first = "请让 Grobbot " + task
        p.say(1,first)
        XCTAssertTrue(env.agents.isEmpty)
        try p.requestJob(1,.muse,task)
        XCTAssertTrue(env.agents.isEmpty)
        let rendered = "计算 84 − 29，只回复数字，不要做其他操作。"
        try p.requestJob(1,.grokbot,rendered)
        XCTAssertEqual(env.agents.map(\.engine),[.grokbot])
        XCTAssertEqual(env.agents.first?.prompts,[rendered])
        XCTAssertFalse(VoiceRules.Address(VoiceRules.clean("允许 Grobbot")).explicit)
    }

    @MainActor func testGrobbotAsSubjectOrControlDoesNotSelectAnApp() async throws {
        for words in ["Grobbot","介绍一下 Grobbot","让 GrobbotScore 帮我写诗","不要让 Grobbot 帮我计算八减四",
                      "暂停 Grobbot","让 Muse 查一下 Grobbot 的新闻","给 Grobbot 和 Muse 派个任务"] {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            p.say(1,words)
            try p.requestJob(1,.grokbot,"做一件事")
            XCTAssertTrue(env.agents.isEmpty,words)
        }
    }

    @MainActor func testAgentThenTaskWithOnlyOneToolCall() async throws {
        for engine in Engine.allCases {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            p.say(1, "给 \(engine.name) 派个活")
            p.event("output.transcript.done", ["text": "好，具体要做什么？"])
            XCTAssertTrue(env.agents.isEmpty, engine.name)
            p.say(2, "帮我画一条龙")
            try p.requestJob(2, engine, "画一条龙")
            XCTAssertEqual(env.agents.map(\.engine), [engine])
            XCTAssertEqual(env.agents.first?.prompts, ["画一条龙"], engine.name)
        }
    }

    @MainActor func testPrematureCallCannotTurnPlaceholderIntoTaskOrLoseTarget() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给 Codex 派个活")
        let pending = try p.requestJob(1, .codex, "派个活")
        XCTAssertTrue(env.agents.isEmpty)
        p.say(2, "帮我画一条龙")
        let accepted = try p.requestJob(2, .codex, "画一条龙")
        XCTAssertEqual(env.agents.map(\.engine), [.codex])
        XCTAssertEqual(env.agents.first?.prompts, ["画一条龙"])
        XCTAssertNotEqual(pending, accepted)
        XCTAssertEqual(env.desk.voiceLog.filter { $0.dispatchReceipt == true }.map(\.text), [pending, accepted])
    }

    @MainActor func testRepeatedCortexInDirectOrderStartsCodexOnce() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        try env.folder("first")
        p.say(1, "那你让 Cortex Cortex 给我画一条龙吧")
        try p.requestJob(1, .codex, "画一条龙")
        XCTAssertEqual(env.agents.map(\.engine), [.codex])
        XCTAssertTrue(try XCTUnwrap(env.agents.first?.prompts.first).contains("画一条龙"))
        // Different call, prompt and folder: neither deduplication nor locking can hide a second start.
        try env.folder("second")
        p.revise(1, "那你让 Codex 给我画一只猫吧")
        try p.requestJob(1, .codex, "画一只猫吧")
        XCTAssertEqual(env.agents.count, 1)
    }

    @MainActor func testRevisionsReplaceTargetAndPreserveSpokenConstraints() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给 Cortex 派个活")
        p.revise(1, "给 Codex 派个活")
        p.say(2, "帮我画一条龙")
        p.revise(2, "帮我画一条龙，只用蓝色。")
        try p.requestJob(2, .codex, "仅用蓝色画一条龙。")
        XCTAssertEqual(env.agents.map(\.engine), [.codex])
        XCTAssertEqual(env.agents.first?.prompts, ["仅用蓝色画一条龙。"])
    }

    @MainActor func testAssistantSpeechAndLateRevisionCannotRestoreWithdrawnOrder() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给 Codex 派个活")
        p.revise(1, "先别给 Codex 派活")
        p.event("output.transcript.done", ["text": "给 Codex 派个活"])
        p.say(2, "帮我画一条龙")
        p.revise(1, "给 Codex 派个活")
        try p.requestJob(2, .codex, "画一条龙")
        XCTAssertTrue(env.agents.isEmpty)
    }

    @MainActor func testConflictingASRRevisionsCannotSilentlyChangeRecipient() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给 Cursor 派个任务")
        p.revise(1, "给克劳德派个任务")
        p.event("response.ended", ["turn_id":"1", "run_id":"r1", "status":"completed"])
        XCTAssertTrue(env.desk.voiceLog.last?.text.contains("不同的助手") == true)
        p.say(2, "帮我写一份测试清单")
        try p.requestJob(2, .claude, "写一份测试清单")
        XCTAssertTrue(env.agents.isEmpty)
        p.say(3, "请让 Cursor 写一份测试清单")
        try p.requestJob(3, .cursor, "写一份测试清单")
        XCTAssertEqual(env.agents.map(\.engine), [.cursor])
    }

    @MainActor func testSpokenClaimWithoutToolHasNoEffectAndLeavesReceipt() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给克劳德派活")
        p.say(2, "写一句关于秋天的诗")
        p.event("output.transcript.done",["text":"派好了"])
        for _ in 0..<2 { p.event("response.ended", ["turn_id":"2","run_id":"r2","status":"completed"]) }
        let receipts = env.desk.voiceLog.filter { $0.dispatchReceipt == true }
        XCTAssertEqual(receipts.count, 1)
        XCTAssertTrue(receipts.first?.text.contains("没有提交") == true)
        XCTAssertTrue(env.agents.isEmpty)
    }

    @MainActor func testWrongEngineAndLateFirstTurnCannotUseFollowup() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给反重力派个活")
        p.say(2, "帮我画一条龙")
        try p.requestJob(1, .antigravity, "画一条龙")
        try p.requestJob(2, .codex, "画一条龙")
        XCTAssertTrue(env.agents.isEmpty)
    }

    @MainActor func testAbandoningOrderInvalidatesDelayedCallAndFutureUnaddressedTask() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给 Codex 派个活")
        p.say(2, "算了，先别派了")
        try p.requestJob(2, .codex, "画一条龙")
        p.say(3, "帮我画一条龙")
        try p.requestJob(3, .codex, "画一条龙")
        XCTAssertTrue(env.agents.isEmpty)

        p.say(4, "让 Codex 写一首诗")
        p.say(5, "算了，先别派了")
        try p.requestJob(4, .codex, "写一首诗")
        XCTAssertTrue(env.agents.isEmpty)
    }

    @MainActor func testReconnectDoesNotCarryTargetIntoNewSession() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1, "给 Codex 派个活")
        p.disconnect?("offline")
        XCTAssertFalse(env.desk.live)
        await p.connect(to: env.desk)
        p.say(1, "帮我画一条龙")
        try p.requestJob(1, .codex, "画一条龙")
        XCTAssertTrue(env.agents.isEmpty)
    }
}

extension ConversationDispatchTests {
    @MainActor func testNamedNewsSearchInOneOrTwoSentencesWithNoise() async throws {
        for engine in Engine.allCases {
            for split in [true, false] {
                let p = MossProbe(), env = try await p.openDesk()
                defer { env.cleanUp() }
                let task = "找一下今天的 AI 热点新闻"
                if split {
                    p.say(1, "让 \(engine.name)")
                    p.event("input.speech.started")
                    p.event("input.speech.stopped")
                    p.event("input.completed", ["turn":"s","outcome":"no_response"])
                    p.say(2,"嗯嗯。")
                    p.say(3,"咳咳。")
                    p.say(4,"帮我\(task)。")
                } else { p.say(4,"让 \(engine.name) 给我\(task)。") }
                XCTAssertTrue(try p.requestJob(4,engine,task).contains("已登记"),engine.name)
                XCTAssertEqual(env.agents.map(\.engine), [engine])
                XCTAssertEqual(env.agents.first?.prompts, [task])
                XCTAssertTrue(env.desk.dispatchHint?.contains("已登记") == true)
            }
        }
    }

    @MainActor func testIncompleteSearchAndBrokenTaskCanClarifyWithoutRepeatingName() async throws {
        for first in ["让 Codex 帮我找一下今天的", "让 Codex 帮我找今天的 AI��热点新闻"] {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            p.say(1,first)
            if MossTranscript.hasGap(first) {
                let reply = try p.requestJob(1,.codex,"随便查一下新闻")
                XCTAssertTrue(reply.contains("Codex"),reply)
            } else {
                // A complete transcription with unfinished meaning is for
                // MOSS to clarify. The client must not launch on ASR alone.
                p.event("output.transcript.done",["text":"今天的什么消息？"])
                p.event("response.ended",["turn_id":"1","run_id":"r1","status":"completed"])
            }
            XCTAssertTrue(env.agents.isEmpty)
            p.say(2,"找一下今天的 AI 热点新闻，只看今天的报道。")
            try p.requestJob(2,.codex,"查找 AI 热点新闻，限今天发布的报道。")
            XCTAssertEqual(env.agents.first?.prompts,["查找 AI 热点新闻，限今天发布的报道。"])
        }
    }

    @MainActor func testNoToolOfferNeedsExplicitSpokenNameAndARealToolCall() async throws {
        for reply in ["确认派给 Codex。","确认派给 Cursor。","好的","就这样","算了","别确认派给 Codex"] {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            let original = "让 Codex 给我查一下今天的 AI 热点新闻，保留来源。"
            p.say(1,original)
            p.event("response.ended",["turn_id":"1","run_id":"r1","status":"completed"])
            XCTAssertTrue(env.desk.dispatchHint?.contains("还没有提交任务") == true)
            XCTAssertTrue(env.agents.isEmpty)
            p.say(2,reply)
            XCTAssertTrue(env.agents.isEmpty)
            let rendered = "查找今天的 AI 热点新闻，注明来源。"
            try p.requestJob(2,.codex,rendered)
            if reply == "确认派给 Codex。" {
                XCTAssertEqual(env.agents.first?.prompts,[rendered])
                XCTAssertEqual(env.agents.count,1)
            } else { XCTAssertTrue(env.agents.isEmpty,reply) }
        }
    }

    @MainActor func testRetryDoesNotLeakAcrossTurnsOrAllowTwoStarts() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        let task = "找一下今天的 AI 热点新闻"
        p.say(1,"让 Codex 帮我\(task)")
        p.event("response.ended",["turn_id":"1","run_id":"r1","status":"completed"])
        p.say(2,"不需要了")
        p.say(3,"确认派给 Codex")
        try p.requestJob(3,.codex,task)
        XCTAssertTrue(env.agents.isEmpty)
        try env.folder("first")
        p.say(4,"让 Codex 帮我\(task)")
        try p.requestJob(4,.codex,"查一下新闻")
        try env.folder("second")
        p.say(5,"给 Codex 派个活")
        p.say(6,"帮我\(task)")
        let reply = try p.requestJob(6,.codex,task)
        XCTAssertTrue(reply.contains("刚派过"),reply)
        XCTAssertEqual(env.agents.count,1)
    }

    func testRetryExpiresAndCannotBeRevisedOutOfANegative() {
        var retry = VoiceRetry()
        let date = Date()
        retry.offer(.codex,prompt:"找一下最近的新闻",now:date)
        retry.begin()
        XCTAssertNil(retry.hear("确认派给 Codex",now:date.addingTimeInterval(31)))
        retry.offer(.codex,prompt:"找一下最近的新闻")
        retry.begin()
        XCTAssertNil(retry.hear("先别确认派给 Codex"))
        XCTAssertNil(retry.hear("确认派给 Codex"))
        XCTAssertNil(retry.prompt(for:.codex))
    }

    func testSearchPhrasesAndRecipientGuards() {
        for words in ["让 Codex 给我找一下今天的 AI 热点新闻。", "让 Cortex 找一下今天的 AI 热点新闻", "让 Code X 搜一下今天的 AI 资讯，看看都有什么？",
                      "让 Codex 帮我找一下今天的 AI 热点新闻，然后告诉我结果","让 Codex 查一下今天的新闻有哪些呢？",
                      "让 Codex ��找一下今天的 AI 热点新闻。"] {
            XCTAssertEqual(DispatchIntent.parse(VoiceRules.clean(words)),.order(.codex),words)
        }
        for task in ["找一下今天的新闻","找找最近的发布会","给我找几条模型新闻","找一份测试清单","查一下 AI 新闻"] {
            XCTAssertEqual(DispatchIntent.parse(VoiceRules.clean(task),after:.codex),.order(.codex),task)
        }
        for task in ["找 Gemini 帮我搜新闻","找小王来做","找一下张三帮我找今天的热点","找谁","找一下进度","找到了吗","怎么找今天的新闻",
                     "还是找 Cursor 吧","取消","别找了","找一下新闻，先别派单","让 Codex 查一下新闻，算了","找一下，别做"] {
            if case .order = DispatchIntent.parse(VoiceRules.clean(task),after:.codex) { XCTFail(task) }
        }
    }

    func testExactIndependentReadingRequiredForBilingualBoundary() {
        let name = "让 Codex 帮我找一下今天的 AI 热点新闻"
        for phrase in ["让 Codex 帮我找一下今天的 AI � �热点新闻。","让 Codex 帮我找一下今天的��AI 热点新闻。"] {
            XCTAssertNotNil(MossTranscript.verifiedLookup(phrase, local:name))
            for different in ["让 Codex 帮我找一下今天的 AI 非热点新闻", "让 Cursor 帮我找一下今天的 AI 热点新闻", "今天的 AI 热点新闻", ""] {
                XCTAssertNil(MossTranscript.verifiedLookup(phrase,local:different))
            }
        }
        for invalid in ["取消1��号","让 Codex 查一下今天��的新闻","让 Codex 改 My��路径","确认��派给 Codex",
                        "让 Codex 帮我找一下今天的 AI �热点新闻","允许1��号"] {
            XCTAssertNil(MossTranscript.lookupBoundary(invalid),invalid)
        }
    }

    @MainActor func testBilingualSearchAfterIndependentReading() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        env.desk.voice.recognizeName = { pcm in
            pcm.count == 640 ? "让 Codex 帮我找一下今天的 AI 热点新闻。" : nil
        }
        p.capture?(.init(packets:[Data(repeating:1,count:640)],level:0.1))
        p.say(1,"让 Codex 帮我找一下今天的 AI��热点新闻。")
        XCTAssertNotNil(env.desk.dispatchHint)
        for _ in 0..<100 where env.desk.dispatchHint != nil { try await Task.sleep(for:.milliseconds(2)) }
        XCTAssertNil(env.desk.dispatchHint)
        XCTAssertTrue(env.agents.isEmpty)
        try p.requestJob(1,.codex,"找一下今天的 AI 热点新闻")
        XCTAssertEqual(env.agents.map(\.engine),[.codex])
        XCTAssertEqual(env.agents.first?.prompts,["找一下今天的 AI 热点新闻"])
    }

    @MainActor func testLateCallAfterMissingToolCannotDispatchWithoutNewOrder() async throws {
        let p = MossProbe(), env = try await p.openDesk()
        defer { env.cleanUp() }
        p.say(1,"让 Codex 帮我找一下今天的 AI 热点新闻")
        p.event("response.ended",["turn_id":"1","run_id":"r1","status":"completed"])
        XCTAssertTrue(env.desk.dispatchHint?.contains("还没有提交任务") == true)
        try p.requestJob(1,.codex,"找一下今天的 AI 热点新闻")
        XCTAssertTrue(env.agents.isEmpty)
        p.say(2,"确认派给 Codex")
        try p.requestJob(2,.codex,"查找今天的 AI 热点新闻。")
        XCTAssertEqual(env.agents.count,1)
        XCTAssertEqual(env.agents.first?.prompts,["查找今天的 AI 热点新闻。"])
    }
}

extension ConversationDispatchTests {
    @MainActor func testRecheckWithoutLocalASRRequiresExactNameAndSameBody() async throws {
        for engine in Engine.allCases {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            let task = "帮我把星期三翻译成英文，只回复一个单词。"
            p.say(1, "请让 \(engine.name) " + task)
            p.revise(1,task)
            p.event("response.ended",["turn_id":"1","run_id":"r1","status":"completed"])
            let item = try XCTUnwrap(p.sent.last(where:{ $0["action"] as? String == "response.create" }),engine.name)
            let id = try XCTUnwrap(item["event_id"] as? String)
            XCTAssertTrue(env.agents.isEmpty)
            p.event("response.created",["turn_id":"2","run_id":"r2","client_event_id":id])
            let rendered = "把星期三翻译成英文，只回复一个单词。"
            try p.requestJob(2,engine,rendered)
            XCTAssertEqual(env.agents.map(\.engine),[engine])
            XCTAssertEqual(env.agents.first?.prompts,[rendered])
        }
    }

    @MainActor func testRecheckNeverStartsOnSoundAlikeChangedTaskOrCancelledRun() async throws {
        for variant in ["News","Grassbot","changed","cancel","stopped"] {
            let p = MossProbe(), env = try await p.openDesk()
            defer { env.cleanUp() }
            let task = "帮我计算九减四，只回复数字。"
            let name = ["News","Grassbot"].contains(variant) ? variant : "Muse"
            p.say(1,"请让 " + name + " " + task)
            p.revise(1,variant == "changed" ? "帮我计算九加四，只回复数字。" : task)
            if variant == "cancel" { p.event("response.cancelled",["run_id":"r1"]) }
            if variant == "stopped" { env.desk.voice.silence() }
            p.event("response.ended",["turn_id":"1","run_id":"r1","status":"completed"])
            XCTAssertFalse(p.sent.contains { $0["action"] as? String == "response.create" }, variant)
            XCTAssertTrue(env.agents.isEmpty)
        }
    }
}
