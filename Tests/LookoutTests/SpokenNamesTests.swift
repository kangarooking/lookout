import XCTest
@testable import Lookout

final class SpokenNamesTests: XCTestCase {
    private func normalized(_ phrase: String) -> String {
        SpokenNames.normalize(VoiceRules.clean(phrase))
    }

    func testAliasesStayDistinctForControls() throws {
        for engine in Engine.allCases {
            let names = try XCTUnwrap(SpokenNames.aliases[engine])
            XCTAssertTrue(names.contains(engine.rawValue))
            for name in names {
                XCTAssertEqual(VoiceRules.Address(name).agents, [engine], name)
                XCTAssertEqual(normalized("让\(name)帮我画龙"), "让\(engine.rawValue)帮我画龙", name)
            }
        }
        for name in ["cortex", "codecs", "curser", "claudcode"] {
            XCTAssertTrue(VoiceRules.Address(name).agents.isEmpty, name)
        }
    }

    func testDesktopAgentsAreInTheSameToolsetAsSharingAndVoiceControls() throws {
        let names = VoiceRules.tools.compactMap { $0["name"] as? String }
        for name in ["share_media", "set_voice", "start_job", "send_message"] {
            XCTAssertEqual(names.filter { $0 == name }.count, 1, name)
        }
        let start = try XCTUnwrap(VoiceRules.tools.first { $0["name"] as? String == "start_job" })
        let parameters = try XCTUnwrap(start["parameters"] as? Object)
        let properties = try XCTUnwrap(parameters["properties"] as? Object)
        let agent = try XCTUnwrap(properties["agent"] as? Object)
        let identifiers = try XCTUnwrap(agent["enum"] as? [String])
        XCTAssertEqual(Set(identifiers), Set(Engine.allCases.map(\.rawValue)))
        XCTAssertTrue(identifiers.contains("muse"))
        XCTAssertTrue(identifiers.contains("grokbot"))
    }

    func testCollapseOnlyAdjacentRepetitionsOfTheSameAddressee() {
        let cases: [(String, Engine)] = [
            ("Cortex，Cortex", .codex), ("Ｃｏｄｅｘ Cortex 扣得克斯", .codex),
            ("Anti Gravity，Anti-Gravity 反重力", .antigravity),
            ("Claude Claude Code 克劳德", .claude), ("Cloud Code Claude Code", .claude),
            ("Open Code OpenCode", .opencode), ("Cursor Cursor Agent", .cursor),
            ("Muse，Meta Muse 缪斯", .muse), ("Grok Bot Grok 格罗克", .grokbot)
        ]
        for (name, engine) in cases {
            XCTAssertEqual(normalized("让 \(name) 帮我画一条龙"), "让\(engine.rawValue)帮我画一条龙", name)
        }
    }

    func testDispatchOnlyGuessesNeedAnAction() {
        XCTAssertEqual(normalized("让 Cortex 帮我画一条龙"), "让codex帮我画一条龙")
        XCTAssertEqual(normalized("Let Cortex Cortex 画一条龙"), "letcodex画一条龙")
        XCTAssertEqual(normalized("Curser 帮我写清单"), "cursor帮我写清单")
        XCTAssertEqual(normalized("让 Claud Code 分析日志"), "让claude分析日志")
        XCTAssertEqual(normalized("给 Cortex 贴任务"), "给codex贴任务")
        for action in ["派个活", "拍一项工作", "贴任务", "分配一项任务", "安排个工作"] {
            XCTAssertEqual(normalized("Cortex \(action)"), "codex\(action)")
        }
        for phrase in ["介绍 Cortex", "Cortex 是什么", "Cortex 做什么", "Cortex Cortex",
                       "让 Cortex M4 画图", "Cortex 取消任务", "给 Cortex 补充要求",
                       "让 Gemini 写一首诗", "让 Code 写测试", "让 Claude Codex 画龙", "让 Open Codex 写测试"] {
            XCTAssertEqual(normalized(phrase), VoiceRules.clean(phrase), phrase)
        }
    }

    func testPreserveSubjectsAndConflictingNames() {
        XCTAssertEqual(normalized("让 Claude Code 分析 Cortex M4"), "让claude分析cortexm4")
        XCTAssertEqual(normalized("让 Cortex 画 Cortex Cortex"), "让codex画cortexcortex")
        XCTAssertEqual(normalized("让 Cursor Agent 写 Claude Code 使用说明"), "让cursor写claudecode使用说明")
        XCTAssertEqual(normalized("让 Cortex 和 Cursor 写清单"), "让codex和cursor写清单")
        XCTAssertEqual(normalized("让 Claude Code、Open Code 帮我写清单"), "让claudeopencode帮我写清单")
        XCTAssertEqual(normalized("让 Cortex 或 Codex 画龙"), "让codex或codex画龙")
    }

    func testDispatchNeverGuessesBetweenTargets() {
        let cases: [(String, Engine?)] = [
            ("让 Muse 帮我整理资料", .muse), ("让缪斯帮我找一下今天的新闻", .muse),
            ("让 Grok Bot 查一下今天的新闻，然后告诉我结果", .grokbot),
            ("用 Grok 帮我做个表格", .grokbot), ("请格罗克帮我写个总结", .grokbot),
            ("让 Muse 和 Grok Bot 画龙",nil), ("Grok 进度怎么样",nil),
            ("不要让 Muse 画龙",nil), ("让 MuseScore 帮我写曲子", nil),
            ("让 Grokbotany 写诗",nil), ("慕斯蛋糕怎么做",nil),
            ("让 Claude Code 分析 Cortex M4", .claude),
            ("那你让 Cortex Cortex 给我画一条龙吧", .codex),
            ("让 Anti Gravity 帮我写清单", .antigravity),
            ("让 Open Code Open Code 画龙", .opencode),
            ("让 Cursor Agent Cursor 帮我写测试", .cursor),
            ("介绍 Cortex", nil), ("让 Cortex M4 帮我画图", nil),
            ("让 Cortex 和 Cursor 帮我画龙", nil), ("让 Cursor 和 Gemini 画龙", nil),
            ("让 Gemini 分析 Cursor", nil), ("让 Claude Codex 画龙", nil)
        ]
        for (phrase, target) in cases {
            for engine in Engine.allCases {
                XCTAssertEqual(VoiceRules.dispatch(engine, words: VoiceRules.clean(phrase)), engine == target, phrase)
            }
        }
    }

    func testDesktopNameMustBeARecipientInsteadOfAPartialWordOrSearchTopic() {
        for (engine,phrase,quote) in [(Engine.muse,"帮我查一下 Museum 的开放时间","Muse"),
                                       (.muse,"给我介绍 MuseScore","Muse"), (.grokbot,"找一个 Bot","bot"),
                                       (.grokbot,"让 Codex 查 Grok 的新闻","Grok"), (.muse,"查一下 Muse 的新闻","Muse"),
                                       (.muse,"让 Muse 和 Grok Bot 写个总结","Muse")] {
            var sources = VoiceSources()
            sources.begin()
            sources.update(phrase,conflicting:false)
            XCTAssertFalse(sources.hasRecipient(engine,quoted:quote,mentioned:false),phrase)
        }
        for phrase in ["amuseum","MuseScore","Grokking","SuperGrok","慕斯蛋糕","格洛克"] {
            XCTAssertTrue(VoiceRules.Address(VoiceRules.clean(phrase)).agents.isEmpty,phrase)
        }
        var sources = VoiceSources()
        sources.begin()
        sources.update("把这件事交给 Grok Bot",conflicting:false)
        XCTAssertTrue(sources.hasRecipient(.grokbot,quoted:"Grok Bot",mentioned:false))
        XCTAssertEqual(MossTranscript.input("给 Grok Bot � �派个任务。"), "给 Grok Bot 派个任务。")
        XCTAssertEqual(MossTranscript.input("Muse ��帮我画龙"), "Muse 帮我画龙")
    }
}
