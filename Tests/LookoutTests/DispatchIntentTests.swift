import XCTest
@testable import Lookout

final class DispatchIntentTests: XCTestCase {
    func testRealTranscriptAndRevisions() {
        var c = DispatchConversation()
        c.begin()
        for text in ["你给 Cortex 贴任务。","你给 Codex � �派个活。","你给 Cardex 派个活。","你给 Codex 派任务。"] {
            c.hear(text)
            XCTAssertEqual(c.intent, .needsTask(.codex),text)
        }
        c.begin()
        c.hear("帮我画一条龙。")
        XCTAssertEqual(c.intent, .order(.codex))
        for text in ["那你让 Cortex Cortex 给我画一条龙吧。","那你让 Codex 给我画一条龙吧。",
                     "帮我给代码助手派个活，画一条龙。","交给 Codex 画一条龙，先别发布。",
                     "请叫 Codex 用蓝色画龙，保存成 SVG 文件。","能不能让 Codex 帮我出三条标题？"] {
            XCTAssertTrue(VoiceRules.dispatch(.codex,words:VoiceRules.clean(text)),text)
        }
    }

    func testPunctuationConstraintsAndBrokenNameBoundary() {
        let damaged = "让 Open Code � �帮我做一个网页。"
        XCTAssertTrue(VoiceRules.dispatch(.opencode, words:VoiceRules.clean(damaged)))
        XCTAssertEqual(DispatchIntent.task(from:damaged, suggested:"做个网页", engine:.opencode), "帮我做一个网页。")
        XCTAssertEqual(DispatchIntent.parse(VoiceRules.clean("让 Open Code 画一条�龙")), .damaged)
        for speech in ["请让 Codex 只用蓝色画一条龙。", "让 Codex 用蓝色画一条龙", "先让 Codex 写一首诗，再画一条龙。",
                       "让 Codex 画一条龙，先别发布。","让 Codex 在 My-Docs/ 插画组里画一条龙"] {
            XCTAssertEqual(DispatchIntent.task(from:speech, suggested:"画一条龙",engine:.codex),speech)
        }
        XCTAssertEqual(DispatchIntent.task(from:"那你让 Cortex Cortex 给我画一条龙吧。", suggested:"画一条龙", engine:.codex),"画一条龙")
    }

    func testAllSetupsAreQuestionsNotEmptyWork() {
        for engine in Engine.allCases {
            for suffix in ["派任务", "派个活儿吧", "也派一项任务", "安排一份工作", "分配一个新任务", "派单", "派个小活", "拍个活"] {
                let text = VoiceRules.clean("帮我给 \(engine.name) \(suffix)")
                XCTAssertEqual(DispatchIntent.parse(text), .needsTask(engine),text)
            }
        }
    }

    func testBusyworkAndControlsNeverContinueAnOrder() {
        for phrase in ["嗯","对","好","稍等一下","让我想想","先别说了","不用了","算了","你是谁",
                       "现在什么进度","先别画了","允许一号","换成蓝色","你能做什么","告诉一号改颜色",
                       "让 Gemini 画龙","给我换成 Gemini","停止2号","取消上一项","先别派给 Codex",
                       "Codex 进展如何？","给 Cursor 补充说明","给 Codex 和 Cursor 一起写诗",
                       "让 Cortex � 画一条龙","那你让 Codex 别画了","帮我把蓝色改成�"] {
            var c = DispatchConversation()
            c.begin()
            c.hear("你给 Codex 派个活")
            c.begin()
            c.hear(phrase)
            if case .order = c.intent { XCTFail(phrase) }
            c.begin()
            c.hear("画条龙")
            XCTAssertEqual(c.intent, .missingAgent, phrase)
        }
    }

    func testExpiryAndSwitchingAreLocal() {
        var c = DispatchConversation()
        let now = Date()
        c.begin(at:now)
        c.hear("给反重力派个活",at:now)
        c.begin(at:now.addingTimeInterval(DispatchConversation.lifetime + 1))
        c.hear("帮我画条龙")
        XCTAssertEqual(c.intent, .missingAgent)
        c.begin()
        c.hear("给反重力派个活")
        c.begin()
        c.hear("给 Cursor 安排个活")
        XCTAssertEqual(c.intent, .needsTask(.cursor))
        c.begin()
        c.hear("请帮我润色一首诗")
        XCTAssertEqual(c.intent, .order(.cursor))
        XCTAssertNotEqual(c.intent,.order(.antigravity))
    }
}
