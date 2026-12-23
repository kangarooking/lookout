import XCTest
@testable import Lookout

final class DispatchGuardTests: XCTestCase {
    private func intent(_ text: String) -> DispatchIntent {
        DispatchIntent.parse(VoiceRules.clean(text))
    }

    func testAddressStartPreservesActualNameAndTask() {
        let text = "等一下，那你帮我让 Claude Code 写 OpenCode 的使用说明。"
        XCTAssertEqual(DispatchIntent.addressStart(VoiceRules.clean(text)), "claudecode写opencode的使用说明")
        let negative = VoiceRules.clean("先别让 Codex 画龙")
        XCTAssertEqual(DispatchIntent.addressStart(negative), "别让codex画龙")
    }

    func testOnlyClearEnglishNamesPromptForWork() {
        let names: [(String, Engine)] = [
            ("ＣｏｄｅＸ", .codex), ("Claude Code", .claude), ("Cursor", .cursor),
            ("Cursor Agent", .cursor), ("Open Code", .opencode), ("OpenCode", .opencode),
            ("Antigravity", .antigravity), ("Anti Gravity", .antigravity)
        ]
        for (name, engine) in names {
            var c = DispatchConversation()
            c.begin()
            c.hear(name)
            XCTAssertEqual(c.intent, .needsTask(engine), name)
            XCTAssertNotEqual(c.intent,.order(engine))
            c.begin()
            c.hear("帮我写首诗")
            XCTAssertEqual(c.intent, .order(engine), name)
        }
        for name in ["Code", "Cloud", "Open", "Agent", "Cortex", "CodexX", "Open Codex", "Cursor 和 Codex"] {
            var c = DispatchConversation()
            c.begin()
            c.hear(name)
            if case .needsTask = c.intent { XCTFail(name) }
            if case .order = c.intent { XCTFail(name) }
            c.begin()
            c.hear("帮我写首诗")
            XCTAssertEqual(c.intent, .missingAgent, name)
        }
    }

    @MainActor func testPrematureCallOnJustANameCannotStartAnything() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        env.connect()
        env.say("Claude Code")
        let args: Object = ["agent": "claude", "task": "写首诗"]
        env.tool("start_job", args)
        XCTAssertTrue(env.agents.isEmpty)
        env.say("写首诗")
        env.tool("start_job", args)
        XCTAssertEqual(env.agents.map(\.engine), [.claude])
        XCTAssertEqual(env.agents.first?.prompts, ["写首诗"])
    }

    func testQuantityBelongsToTheSetupOnly() {
        for engine in Engine.allCases {
            let setup = "给 \(engine.name) 派一个任务"
            XCTAssertEqual(intent(setup), .needsTask(engine), setup)
            XCTAssertEqual(intent(setup + "，写测试"), .order(engine), setup)
            XCTAssertEqual(DispatchIntent.task(from: setup + "，写测试", suggested: "写测试", engine: engine), "写测试")
        }
        for phrase in ["给 Cursor 派第一个任务", "让 Cursor 做第二个任务", "给 Cursor 一号任务",
                       "给 Cursor 派一个任务，修改一号", "给 Cursor 派一个任务，处理任务编号 2",
                       "给 Cursor 派一个任务，允许请求 1", "给 Cursor 派一个任务，继续第一个任务"] {
            XCTAssertEqual(intent(phrase), .notAnOrder, phrase)
        }
        XCTAssertEqual(VoiceRules.Address(VoiceRules.clean("停止第一个任务")).jobs, [1])
        XCTAssertTrue(VoiceRules.cancellation(VoiceRules.clean("停止第一个任务")))
    }

    func testWithdrawalsAndRedirectsCannotStartAJobOrSupplyTheNextRecipient() {
        for phrase in ["让 Codex 写一首诗，等等先别做", "让 Cursor 写诗，改让 Cortex 写",
                       "给 Cursor 派一个任务，写诗，先别派了", "让 Cursor 写诗，还是交给 Gemini 吧",
                       "让 Cursor 写诗，先不要执行", "让 Cursor 写诗，算了别写了"] {
            var c = DispatchConversation()
            c.begin()
            c.hear(phrase)
            if case .order = c.intent { XCTFail(phrase) }
            c.begin()
            c.hear("帮我写首诗")
            XCTAssertEqual(c.intent, .missingAgent, phrase)
        }
        for phrase in ["让 Cursor 写诗，先别发布", "让 Cursor 做网页，先别做动画",
                       "让 Cursor 把按钮改成蓝色", "先别说了，再让 Cursor 写测试"] {
            XCTAssertEqual(intent(phrase), .order(.cursor), phrase)
        }
    }

    func testConflictingNamesAcrossRevisionsBlockEvenWithDamagedBody() {
        for (first, second) in [("让 Cursor 写一�诗", "让 Codex 写一首诗"),
                                ("让 Claude Code 写一首诗", "让 Open Code 写�首诗"),
                                ("给 Anti Gravity 派�个任务", "给 Cursor 派一个任务")] {
            var c = DispatchConversation()
            c.begin()
            c.hear(first)
            c.hear(second)
            XCTAssertTrue(c.targetChanged, first)
            XCTAssertEqual(c.intent, .ambiguous)
            c.hear("给 Cursor 派一个任务")
            XCTAssertEqual(c.intent, .ambiguous)
            c.begin()
            c.hear("写一首诗")
            XCTAssertEqual(c.intent, .missingAgent)
        }

        var c = DispatchConversation()
        c.begin()
        c.hear("让 Cursor 写一�诗")
        c.hear("让 Cursor 写一首诗")
        XCTAssertEqual(c.intent, .order(.cursor))
    }

    func testRevisionCannotUndoWithdrawalButANewUtteranceCan() {
        for withdrawal in ["先别给 Cursor 派活", "让 Cursor 先别写了", "让 Cursor 写诗，等等先别做",
                           "让 Cursor 写诗，改让 Cortex 写", "算了，先别派了"] {
            var c = DispatchConversation()
            c.begin()
            c.hear("给 Cursor 派一个任务")
            c.hear(withdrawal)
            c.hear("让 Cursor 写诗")
            XCTAssertEqual(c.intent, .notAnOrder, withdrawal)
            c.begin()
            c.hear("写诗")
            XCTAssertEqual(c.intent, .missingAgent)
            c.begin()
            c.hear("让 Cursor 写诗")
            XCTAssertEqual(c.intent, .order(.cursor))
        }
    }
}
