import Foundation
import XCTest
@testable import Lookout

// Only the model's decisions are scripted. Exercise the real turn binding,
// task context and delivery path without a microphone, network or CLI.
@MainActor private final class ModelConversation {
    let probe: MossProbe
    let fixture: DeskFixture

    init() async throws {
        let transport = MossProbe()
        probe = transport
        let voice = MossVoice(makeSocket: { transport }, makeAudio: { _ in transport }, permission: { true })
        fixture = try DeskFixture(voice: voice)
        voice.start(key: "test-only", instructions: VoiceRules.instructions, tools: VoiceRules.tools)
        for _ in 0..<100 where transport.sendEvent == nil { await Task.yield() }
        transport.event("session_attached")
        transport.event("session.updated", ["error": "", "tools": VoiceRules.tools.compactMap { $0["name"] as? String }])
        XCTAssertTrue(fixture.desk.live)
    }

    func say(_ turn: Int, _ words: String) {
        probe.event("input.speech.started")
        probe.event("input.speech.stopped")
        probe.event("input.transcript.done", ["turn": String(turn), "text": words])
        probe.event("input.completed", ["turn": String(turn), "run_id": "r\(turn)", "outcome": "response"])
    }

    func call(_ turn: Int, _ name: String, _ args: [String:String]) throws {
        let id = UUID().uuidString
        let data = try JSONEncoder().encode(args)
        probe.event("response.function_call_arguments.done", [
            "call_id": id, "response_id": "r\(turn)", "name": name, "arguments": String(decoding: data, as: UTF8.self)
        ])
        let result = try XCTUnwrap(probe.sent.last?["item"] as? Object)
        XCTAssertEqual(result["type"] as? String, "function_call_output")
        XCTAssertEqual(result["call_id"] as? String, id)
        probe.event("conversation.item.created", ["item": result])
    }

    func start(_ engine: Engine, words: String? = nil, address: String? = nil) throws -> DeskAgent {
        let task = "查一下今天最新的AI讯息"
        say(1, words ?? "让 \(engine.name) 帮我\(task)")
        XCTAssertTrue(fixture.agents.isEmpty)
        var args = ["agent": engine.rawValue, "task": task]
        args["address"] = address
        try call(1, "start_job", args)
        let agent = try XCTUnwrap(fixture.agents.first)
        XCTAssertEqual(agent.engine, engine)
        agent.emit(.ready("news-session"))
        agent.emit(.started)
        return agent
    }
}

final class ModelFollowUpTests: XCTestCase {
    @MainActor func testRestoredAddresseeWinsOverOlderJobAndUnrelatedModelChoice() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        try c.fixture.folder("prior")
        let first = try c.start(.codex)
        try c.fixture.folder("next")
        let body = "帮我计算三十七加二十六等于多少？只回复数字，不要做其他操作。"
        c.say(2,"请让 Muse " + body)
        c.probe.event("input.transcript.revised", ["turn":"2","text":body])
        try c.call(2,"send_message",["job":"1","message":body])
        try c.call(2,"start_job",["agent":"codex","task":body,"address":"Codex"])
        XCTAssertTrue(first.messages.isEmpty)
        XCTAssertEqual(c.fixture.agents.count,1)
        try c.call(2,"start_job",["agent":"muse","task":body])
        XCTAssertEqual(c.fixture.agents.map(\.engine),[.codex,.muse])
        XCTAssertEqual(c.fixture.agents.last?.prompts,[body])
    }

    @MainActor func testDesktopDelegationWorksWhenToolArrivesBeforeTheSecondNameReading() async throws {
        for (engine,words) in [(Engine.muse,"让慕斯帮我查一下今天的 AI 新闻"),
                               (.muse,"请给那个叫 Muse 的助手派个任务，查一下今天的 AI 新闻"),
                               (.grokbot,"用格洛克查一下今天的 AI 新闻"),
                               (.grokbot,"帮我打开 Rock Boat，查一下今天的 AI 新闻")] {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            c.say(1,words)
            XCTAssertTrue(c.fixture.agents.isEmpty)
            try c.call(1,"start_job",["agent":engine.rawValue,"task":"查一下今天的 AI 新闻"])
            XCTAssertEqual(c.fixture.agents.map(\.engine), [engine],words)
        }
    }

    @MainActor func testDesktopSetupDoesNotInventATaskAndSuppliesOnlyTheSelectedRecipient() async throws {
        for (engine,setup) in [(Engine.muse,"给慕斯派个任务"),(.grokbot,"帮我打开 Rock Boat。")] {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            c.say(1,setup)
            try c.call(1,"start_job",["agent":engine.rawValue,"task":"查一下今天的 AI 新闻"])
            XCTAssertTrue(c.fixture.agents.isEmpty,setup)
            c.say(2,"查一下今天的 AI 新闻")
            try c.call(2,"start_job",["agent":engine.rawValue,"task":"查一下今天的 AI 新闻"])
            XCTAssertEqual(c.fixture.agents.map(\.engine),[engine],setup)
        }
    }

    @MainActor func testDesktopSoundAlikesDoNotInventARecipient() async throws {
        for (engine,words) in [(Engine.muse,"帮我查下慕斯蛋糕的配方"), (.muse,"不要给慕斯派个任务"),
                               (.muse,"给慕斯蛋糕写一条文案"),(.muse,"让 MuseScore 帮我写谱"),
                               (.muse,"别用慕斯帮我写文案"),(.muse,"让慕斯写文案，先别做"),
                               (.muse,"慕斯和 Grok 帮我查新闻"),(.muse,"告诉我慕斯是谁"),
                               (.grokbot,"帮我搜一下 Rock Boat 的新闻"),(.grokbot,"Rock Boat"),
                               (.grokbot,"帮我打开 Rock Boat 乐队的主页"),(.grokbot,"给 Rock Boat 乐队写一首歌"),
                               (.grokbot,"让慕斯帮我整理新闻"),(.muse,"让格洛克帮我整理新闻"),
                               (.grokbot,"别打开 Rock Boat"),(.grokbot,"格洛克是什么"),
                               (.grokbot,"让 Codex 查一下 Rock Boat 的新闻")] {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            c.say(1,words)
            try c.call(1,"start_job",["agent":engine.rawValue,"task":"查新闻","address":engine.name])
            XCTAssertTrue(c.fixture.agents.isEmpty,words)
        }
    }

    @MainActor func testDesktopToolWaitsForRealReceiptAndOnlyRespondsOnce() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        var confirmed:String?
        c.fixture.desk.voice.checkDelivery = { _ in { confirmed } }
        c.say(1,"让 Muse 写一条标语")
        let data = try JSONEncoder().encode(["agent":"muse","task":"写一条标语"])
        let event: Object = ["call_id":"test-held","response_id":"r1","name":"start_job",
            "arguments":String(decoding:data,as:UTF8.self)]
        func receipts() -> [Object] {
            c.probe.sent.compactMap{$0["item"] as? Object}.filter{$0["call_id"] as? String == "test-held"}
        }
        c.probe.event("response.function_call_arguments.done",event)
        c.probe.event("response.function_call_arguments.done",event)
        XCTAssertEqual(c.fixture.agents.count,1)
        XCTAssertTrue(receipts().isEmpty)
        confirmed="1号 Muse 已确认送达。"
        for _ in 0..<50 where receipts().isEmpty {try await Task.sleep(for:.milliseconds(10))}
        XCTAssertEqual(receipts().count,1)
        XCTAssertEqual(receipts().first?["output"] as? String,confirmed)
    }

    @MainActor func testDesktopNamesCarryAcrossTwoTurnsAndStayBoundAfterReply() async throws {
        for (engine,label) in [(Engine.muse,"Muse"), (.muse,"缪斯"), (.grokbot,"Grok Bot"),
                              (.grokbot,"Grok"), (.grokbot,"格罗克")] {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            c.say(1,label)
            XCTAssertTrue(c.fixture.agents.isEmpty)
            c.say(2,"帮我查一下今天的 AI 新闻")
            try c.call(2,"start_job",["agent":engine.rawValue,"task":"查一下今天的 AI 新闻"])
            let agent = try XCTUnwrap(c.fixture.agents.first,label)
            XCTAssertEqual(agent.engine,engine)
            agent.emit(.ready("fixture"))
            agent.emit(.started)
            agent.emit(.done("查好了。"))
            c.say(3,"让他只保留三条，附上链接")
            try c.call(3,"send_message",["job":"1","message":"只保留三条，附上链接"])
            XCTAssertEqual(agent.messages.count,1,label)
            XCTAssertTrue(agent.messages.first?.contains("附上链接") == true)
            XCTAssertEqual(c.fixture.agents.count,1)
        }
    }

    @MainActor func testDesktopNameCannotBeInventedByTheToolOrExtractedFromTheTopic() async throws {
        for words in ["让 Grok Bot 查一下 Muse 的新闻","给我介绍一下 MuseScore","我想看慕斯蛋糕的配方",
                      "给 Muse 和 Grok Bot 各派一个活","不要给缪斯派活","我不想让 Muse 画图","Muse，先别做了"] {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            c.say(1,words)
            try c.call(1,"start_job",["agent":"muse","task":"查新闻","address":"Muse"])
            XCTAssertTrue(c.fixture.agents.isEmpty,words)
        }
    }

    @MainActor func testNewerDesktopChoiceSupersedesAnUnsubmittedName() async throws {
        for requested in [Engine.grokbot, .muse] {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            c.say(1,"Muse")
            c.say(2,"这次交给 Grok Bot")
            c.say(3,"查一下今天的 AI 新闻")
            try c.call(3,"start_job",["agent":requested.rawValue,"task":"查一下今天的 AI 新闻"])
            XCTAssertEqual(c.fixture.agents.map(\.engine), requested == .grokbot ? [.grokbot] : [])
        }
    }

    @MainActor func testThreeNewsTurnsKeepTheModelCorrectionAndExclusionInOneSession() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        let agent = try c.start(.antigravity, words: "Gravity安排一个任务，让他帮我查一下今天最新的AI讯息。", address: "Gravity")
        c.say(2, "算了，你让他查那个啊一类的新闻，不要查大类的")
        XCTAssertTrue(agent.messages.isEmpty)
        try c.call(2, "send_message", ["job": "1", "message": "只查 AI 类新闻，不要查大类的"])
        let sent = try XCTUnwrap(agent.messages.first)
        XCTAssertTrue(sent.uppercased().contains("AI"), sent)
        XCTAssertTrue(sent.contains("不要查大类的"), sent)
        c.say(3, "只看今天的，带原文链接")
        try c.call(3, "send_message", ["job": "1", "message": "只看今天的，带原文链接"])
        XCTAssertEqual(c.fixture.agents.count, 1)
        XCTAssertEqual(agent.prompts.count, 1)
        XCTAssertEqual(agent.messages.count, 2)
        XCTAssertTrue(agent.messages.last?.contains("原文链接") == true)
        XCTAssertEqual(agent.interrupts, 0)
    }

    @MainActor func testFinishedVoiceTaskRemainsAddressableDuringUnrelatedWork() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        try c.fixture.folder("news")
        let news = try c.start(.antigravity)
        news.emit(.done("整理了五条新闻。"))
        let other = try c.fixture.run(.codex, "web")
        XCTAssertEqual(c.fixture.desk.active, 1)
        let facts = c.probe.sent.filter { $0["action"] as? String == "session.thinking.append" }
            .compactMap { $0["content"] as? String }
        XCTAssertTrue(facts.contains { $0.contains("job=1") && $0.contains("antigravity") && $0.contains("本轮结束") })
        XCTAssertTrue(facts.contains { $0.contains("job=2") && $0.contains("最近一次语音操作的任务编号=1") })
        c.say(2, "让他只看今天的新闻")
        try c.call(2, "send_message", ["job": "1", "message": "只看今天的新闻"])
        XCTAssertEqual(news.messages.count, 1)
        XCTAssertTrue(other.messages.isEmpty)
        XCTAssertEqual(c.fixture.desk.active, 2)
        XCTAssertEqual(c.fixture.agents.count, 2)
    }

    @MainActor func testAllAgentsAcceptAShortQualifierWithoutAnActionVerb() async throws {
        for engine in Engine.allCases {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            let agent = try c.start(engine)
            let words = "三条，每条五十字以内"
            c.say(2, words)
            try c.call(2, "send_message", ["job": "1", "message": words])
            XCTAssertEqual(agent.messages, [words], engine.name)
            XCTAssertEqual(c.fixture.agents.count, 1)
        }
    }

    @MainActor func testSameWordsDoNotAuthorizeLateCallsOrDuplicateDelivery() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        let agent = try c.start(.antigravity)
        let words = "只看今天的"
        let args = ["job": "1", "message": words]
        c.say(2, words)
        c.say(3, words)
        try c.call(2, "send_message", args)
        XCTAssertTrue(agent.messages.isEmpty)
        try c.call(3, "send_message", args)
        try c.call(3, "send_message", args) // New call ID, same speech.
        XCTAssertEqual(agent.messages, [words])
    }

    @MainActor func testFollowUpCannotBypassPendingQuestionOrPermission() async throws {
        for permission in [false, true] {
            let c = try await ModelConversation()
            defer { c.fixture.cleanUp() }
            let agent = try c.start(.antigravity)
            agent.ask("pending", permission: permission, voiceSafe: true)
            c.say(2, "只看今天的")
            try c.call(2, "send_message", ["job": "1", "message": "只看今天的"])
            XCTAssertTrue(agent.messages.isEmpty)
            XCTAssertTrue(agent.answers.isEmpty)
            XCTAssertEqual(c.fixture.desk.pending(1).map(\.id), ["pending"])
        }
    }

    @MainActor func testDateOrProductInContentIsNotADestination() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        let agent = try c.start(.antigravity)
        c.say(2, "让他只看23号的Codex新闻")
        try c.call(2, "send_message", ["job":"1", "message":"只看 23 号的 Codex 新闻"])
        XCTAssertEqual(agent.messages.count, 1)
        c.say(3, "啊一那种")
        try c.call(3, "send_message", ["job":"1", "message":"只看 AI"])
        XCTAssertTrue(agent.messages.last?.contains("AI") == true)
        XCTAssertEqual(agent.messages.count, 2)
    }

    @MainActor func testModelCanStartParaphrasedRequestWithExclusions() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        c.say(1, "反重力，查 AI 类新闻，不要查大类的")
        try c.call(1, "start_job", ["agent":"antigravity","task":"只筛选人工智能新闻，其他类别排除"])
        XCTAssertEqual(c.fixture.agents.map(\.engine), [.antigravity])
        let task = try XCTUnwrap(c.fixture.agents.first?.prompts.first)
        XCTAssertTrue(task.contains("人工智能") && task.contains("不要查大类的"))
    }

    @MainActor func testLongReportRetainsTheEndingCaveat() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        let excerpt = c.fixture.desk.reportExcerpt("今日头条" + String(repeating:"文",count:8000) + "尚未核实")
        XCTAssertTrue(excerpt.contains("今日头条") && excerpt.contains("尚未核实"))
        XCTAssertLessThan(excerpt.count, 1600)
    }

    @MainActor func testQuestionInsideANewRequestIsNotMistakenForStatus() async throws {
        let c = try await ModelConversation()
        defer { c.fixture.cleanUp() }
        c.say(1, "让反重力查查今天发布的 AI 模型进展如何")
        try c.call(1, "start_job", ["agent":"antigravity", "task":"调查今日人工智能模型发布进展"])
        XCTAssertEqual(c.fixture.agents.map(\.engine), [.antigravity])
    }
}
