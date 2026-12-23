import XCTest
@testable import Lookout

private extension MossProbe {
    func transcriptFixture() async throws -> DeskFixture {
        let voice = MossVoice(makeSocket: { self }, makeAudio: { _ in self }, permission: { true })
        let fixture = try DeskFixture(voice: voice)
        voice.start(key: "test-only", instructions: "中文", tools: VoiceRules.tools)
        for _ in 0..<100 where sendEvent == nil { await Task.yield() }
        event("session_attached")
        event("session.updated", ["error": "", "tools": VoiceRules.tools.compactMap { $0["name"] as? String }])
        XCTAssertTrue(fixture.desk.live)
        return fixture
    }

    func completeSpeech(_ turn: String, _ text: String) {
        event("input.speech.started")
        event("input.transcript.done", ["turn": turn, "text": text])
        event("input.completed", ["turn": turn, "run_id": turn, "outcome": "response"])
    }

    @discardableResult func invoke(_ turn: String, _ name: String, _ args: [String: String]) throws -> String {
        let id = UUID().uuidString
        event("response.function_call_arguments.done", [
            "call_id": id, "response_id": turn, "name": name,
            "arguments": String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
        ])
        let item = try XCTUnwrap(sent.last?["item"] as? Object)
        XCTAssertEqual(item["call_id"] as? String, id)
        return try XCTUnwrap(item["output"] as? String)
    }

    // A model request may precede the independent reading. Keep the event
    // and its acknowledgement separate so tests can insert a correction.
    func dispatchCall(_ id: String, _ name: String, _ args: [String:String]) throws {
        event("response.function_call_arguments.done", [
            "call_id":id, "response_id":"r", "name":name,
            "arguments":String(decoding:try JSONEncoder().encode(args),as:UTF8.self)
        ])
    }

    func waitForReceipt(_ id: String) async throws {
        for _ in 0..<200 {
            if sent.contains(where: { ($0["item"] as? Object)?["call_id"] as? String == id }) { return }
            try await Task.sleep(for:.milliseconds(5))
        }
        XCTFail("Missing tool receipt for \(id)")
    }
}

final class MossTranscriptTests: XCTestCase {
    @MainActor func testSetupThenRevisedTaskPreservesConstraintsAndRunBinding() async throws {
        let p = MossProbe(), env = try await p.transcriptFixture()
        defer { env.cleanUp() }
        try env.folder("first")
        p.completeSpeech("1", "你给 Codex � �派个活。")
        XCTAssertEqual(env.desk.caption, "你  你给 Codex 派个活。")
        XCTAssertEqual(env.desk.voiceLog.last?.text, "你给 Codex 派个活。")
        p.event("input.transcript.revised", ["turn": "1", "text": "你给Cody X派个活。"])
        XCTAssertEqual(env.desk.voiceLog.last?.text, "你给 Codex 派个活。")
        try p.invoke("1", "start_job", ["agent": "codex", "task": "派个活"])
        XCTAssertTrue(env.agents.isEmpty)

        p.completeSpeech("2", "帮我画一条龙")
        p.event("input.transcript.revised", ["turn": "1", "text": "给 Cursor � �派个活。"])
        XCTAssertEqual(env.desk.voiceLog.last?.text, "帮我画一条龙")
        try p.invoke("2", "start_job", ["agent": "codex", "task": "画一条龙"])
        XCTAssertEqual(env.agents.map(\.engine), [.codex])
        XCTAssertEqual(env.agents.first?.prompts, ["画一条龙"])

        try env.folder("second")
        p.completeSpeech("3", "让 Open Code 帮我写测试。")
        let body = "帮我只改 My  Docs/a+b.swift，先别发布。"
        p.event("input.transcript.revised", ["turn": "3", "text": "让 Open Code � �" + body])
        let corrected = "让 Open Code " + body
        XCTAssertEqual(env.desk.voiceLog.last?.text, corrected)
        let task = "只改 My  Docs/a+b.swift，暂不发布。"
        try p.invoke("3", "start_job", ["agent": "opencode", "task": task])
        XCTAssertEqual(env.agents.last?.engine, .opencode)
        XCTAssertEqual(env.agents.last?.prompts, [task])
    }

    func testRevisionCannotInventOrRedirectAnAssignment() {
        let prompt = "你给 Codex 派个活。"
        let variant = "你给Cody X派个活。"
        XCTAssertEqual(MossTranscript.revision(variant, previous: nil), variant)
        for changed in ["你给 Cursor 派个活。", "别给 Cody X 派个活。", "你给Cody X派个活，别发布。"] {
            XCTAssertEqual(MossTranscript.revision(changed, previous: prompt), changed)
        }
        for body in ["画一条龙", "允许一号", "取消任务"] {
            let revised = "让 Cody X " + body
            XCTAssertEqual(MossTranscript.revision(revised, previous: "让 Codex " + body), revised)
        }
    }

    @MainActor func testUnknownGapsStayVisibleAndCannotAuthorizeTools() async throws {
        let p = MossProbe(), env = try await p.transcriptFixture()
        defer { env.cleanUp() }
        var calls: [String] = []
        env.desk.voice.onTool = { name, _ in calls.append(name); return "ok" }
        let cases = [
            ("允�许一号", "answer_request", ["job": "1", "request": "1", "value": "allow"]),
            ("取消1�2号", "cancel_job", ["job": "12"]),
            ("告诉一号，只改 A�B", "send_message", ["job": "1", "message": "只改 AB"]),
            ("让 Codex 只改 My�Docs", "start_job", ["agent": "codex", "task": "改 MyDocs"])
        ]
        for (i, item) in cases.enumerated() {
            let turn = String(i), (text, name, args) = item
            p.completeSpeech(turn, text)
            XCTAssertEqual(env.desk.voiceLog.last?.text, text.replacingOccurrences(of: "�", with: "〔未听清〕"))
            XCTAssertFalse(env.desk.caption.contains("�"))
            XCTAssertTrue(try p.invoke(turn, name, args).contains("没听清"))
        }
        XCTAssertTrue(calls.isEmpty)
        p.event("input.transcript.revised", ["turn": "3", "text": "让 Codex 只改 My Docs"])
        try p.invoke("3", "start_job", ["agent": "codex", "task": "只改 My Docs"])
        XCTAssertEqual(calls, ["start_job"])
    }

    @MainActor func testOutputSnapshotsAndLateFinalUseTheSameWordBoundaries() async {
        let p = MossProbe(), voice = await p.openVoice()
        defer { voice.stop() }
        var entries: [String] = []
        voice.onTranscript = { text, _ in entries.append(text) }
        p.event("input.transcript.updated", ["text": "未确认的�半句"])
        p.reply("response.created")
        p.chunk("a")
        p.position = (0, 48_000)
        p.reply("output.transcript.updated", ["text": "Open�Code 就�绪"])
        XCTAssertEqual(voice.petCaption, "Open Code 就绪")
        XCTAssertTrue(entries.isEmpty)
        p.reply("response.audio.done")
        p.finishes[0]()
        p.reply("output.transcript.done", ["text": "Open � �Code 就�绪！"])
        XCTAssertEqual(voice.petCaption, "Open Code 就绪！")
        XCTAssertEqual(entries, ["Open Code 就绪！"])
    }

    func testOnlyRecognizedBoundariesCanBeRepairedInUserInput() {
        let literal = "让 Codex 只改 A  B/v2.0 (C++)，不删 #123。\n  保留 👩‍💻、é 和 ©。"
        XCTAssertEqual(MossTranscript.input(literal), literal)
        XCTAssertEqual(MossTranscript.output(literal), literal)
        for text in ["给 Co�dex 派个活", "让 Codex 画一�条龙", "让 Codex ��帮我生成 A�B",
                     "让 Cortex � 画条龙", "不要给 Codex � �派个活", "给 Cursor ��派活和 Codex 一起做"] {
            XCTAssertEqual(MossTranscript.input(text), text)
            XCTAssertFalse(MossTranscript.display(text).contains("�"))
        }
        XCTAssertEqual(MossTranscript.output("�Café�Code  v2�3 👩‍💻�"), "Café Code  v2 3 👩‍💻")
        XCTAssertEqual(MossTranscript.output("� �"), "")
    }
}

extension MossTranscriptTests {
    @MainActor func testCorroboratedAddressInInitialOrRevisedTranscript() async throws {
        for revised in [false,true] {
            let p = MossProbe(), env = try await p.transcriptFixture()
            defer { env.cleanUp() }
            env.desk.voice.recognizeName = { pcm in
                pcm.count == 640 ? "你给 Cotex 派个任务" : nil
            }
            p.capture?(.init(packets:[Data(repeating:1, count:640)], level:0.1))
            p.completeSpeech("a", revised ? "你给那边派个任务" : "你给康德派个任务")
            if revised { p.event("input.transcript.revised", ["turn":"a","text":"你给 Cadence 派个任务"]) }
            for _ in 0..<100 where env.desk.voiceLog.last?.text.contains("Codex") != true {
                try await Task.sleep(for:.milliseconds(2))
            }
            XCTAssertEqual(env.desk.voiceLog.filter(\.fromUser).count, 1)
            XCTAssertTrue(env.desk.voiceLog.last?.text.contains("Codex") == true)
            XCTAssertTrue(env.agents.isEmpty)
            p.completeSpeech("b", "帮我画一条龙")
            try p.invoke("b","start_job",["agent":"codex","task":"画一条龙"])
            XCTAssertEqual(env.agents.map(\.engine), [.codex])
            XCTAssertEqual(env.agents.first?.prompts, ["画一条龙"])
        }
    }

    @MainActor func testLateNameCannotBeAppliedAcrossTurnsOrAfterRefusal() async throws {
        for nextTurn in [true, false] {
            let p = MossProbe(), env = try await p.transcriptFixture()
            defer { env.cleanUp() }
            env.desk.voice.recognizeName = { _ in
                try? await Task.sleep(for:.milliseconds(25))
                return "请给 Codex 派个活"
            }
            p.capture?(.init(packets:[Data(repeating:1,count:640)], level:0.1))
            p.completeSpeech("a", "请给康德派个活")
            if nextTurn { p.completeSpeech("b", "Cursor") }
            else { try p.invoke("a","start_job",["agent":"codex","task":"派个活"]) }
            try await Task.sleep(for:.milliseconds(60))
            XCTAssertFalse(env.desk.voiceLog.contains { $0.fromUser && $0.text.contains("Codex") })
            XCTAssertTrue(env.agents.isEmpty)
        }
    }
}

extension MossTranscriptTests {
    @MainActor func testCorrectedNameIsASilentFactAndDoesNotOverrideTheModelsReply() async throws {
        let p = MossProbe(), env = try await p.transcriptFixture()
        defer { env.cleanUp() }
        env.desk.voice.recognizeName = { _ in "请你给 Claude Code 派个任务" }
        p.capture?(.init(packets:[Data(repeating:1,count:640)],level:0.1))
        p.event("input.speech.started")
        p.event("input.transcript.done",["turn":"t","text":"请你给 Cloco 派个任务"])
        p.reply("response.created")
        p.event("input.completed",["turn":"t","run_id":"r","outcome":"response"])
        for _ in 0..<100 where env.desk.voiceLog.last?.text.contains("Claude Code") != true {
            try await Task.sleep(for:.milliseconds(15))
        }
        let questions = p.sent.compactMap { ($0["response"] as? Object)?["speech"] as? String }
        XCTAssertTrue(questions.isEmpty)
        XCTAssertFalse(p.actions.contains("response.cancel"))
        XCTAssertTrue(p.sent.contains { $0["action"] as? String == "session.thinking.append" &&
            ($0["content"] as? String)?.contains("Claude Code") == true })
        p.chunk("model")
        XCTAssertEqual(p.finishes.count,1)
        XCTAssertTrue(env.agents.isEmpty)
        p.completeSpeech("2","帮我画一条龙")
        try p.invoke("2","start_job",["agent":"claude","task":"画一条龙"])
        XCTAssertEqual(env.agents.map(\.engine), [.claude])
    }
}

extension MossTranscriptTests {
    // Cloud and independent local readings from the same two synthetic utterances.
    // The local reading is deliberately shorter and uses different number formatting.
    private var desktopReadings: [(agent: Engine, local: String, cloud: String, revision: String)] {
        [
            (.muse, "请让 Muse帮我计算 37+26",
             "请让 News 帮我计算三十七加二十六等于多少？只回复数字，不要做其他操作。",
             "帮我计算，三十七加二十六等于多少？ 只回复数字，不要做其他操作。"),
            (.grokbot, "请让 grockbord帮我计算 84-29",
             "请让Grassbot帮我计算八十四减二十九等于多少？只回复数字，不要做其他操作。",
             "帮我计算八十四减二十九等于多少？ 只回复数字，不要做其他操作。")
        ]
    }

    @MainActor private func beginLocalReading(_ p: MossProbe, _ env: DeskFixture,
                                             local: String?, expecting name: Engine?, delayed: Bool = false) async throws {
        env.desk.voice.recognizeName = { _ in
            if delayed { try? await Task.sleep(for:.milliseconds(40)) }
            return local
        }
        let packet = Data(repeating: 1, count: 640)
        p.capture?(.init(packets: Array(repeating: packet, count: 50), level: 0.1))
        p.event("input.speech.started")
        p.capture?(.init(packets: Array(repeating: packet, count: 250), level: 0.1))
        if let name {
            @MainActor func hasHint() -> Bool {
                p.sent.contains { event in
                    event["action"] as? String == "session.thinking.append" &&
                    VoiceRules.clean(event["content"] as? String ?? "").contains(VoiceRules.clean(name.name))
                }
            }
            for _ in 0..<100 where !hasHint() { try await Task.sleep(for:.milliseconds(5)) }
            XCTAssertTrue(hasHint(), "Expected a silent name hint before the cloud transcript for \(name.name)")
        }
        XCTAssertTrue(env.agents.isEmpty)
        p.event("input.speech.stopped")
    }

    @MainActor func testEarlyReadingRepairsOnlyTheAddressBeforeCloudDropsThePrefix() async throws {
        for sample in desktopReadings {
            let p = MossProbe(), env = try await p.transcriptFixture()
            defer { env.cleanUp() }
            try await beginLocalReading(p,env,local:sample.local,expecting:sample.agent)
            p.event("input.transcript.done", ["turn":"t","text":sample.cloud])
            let corrected = try XCTUnwrap(env.desk.voiceLog.last?.text)
            XCTAssertTrue(corrected.contains(sample.agent.name),corrected)
            let start = try XCTUnwrap(sample.cloud.range(of:"帮我计算"))
            XCTAssertTrue(corrected.hasSuffix(String(sample.cloud[start.lowerBound...])),corrected)
            p.event("input.completed", ["turn":"t","run_id":"r","outcome":"response"])
            p.event("input.transcript.revised", ["turn":"t","text":sample.revision])
            XCTAssertTrue(env.agents.isEmpty)
            try p.invoke("r","start_job",["agent":sample.agent.rawValue,"task":sample.revision])
            XCTAssertEqual(env.agents.map(\.engine),[sample.agent])
            let delivered = try XCTUnwrap(env.agents.first?.prompts.first)
            XCTAssertEqual(delivered,sample.revision)
        }
    }

    @MainActor func testNewsAndGrassbotNeedMatchingIndependentEvidence() async throws {
        for sample in desktopReadings {
            for mismatch in [false,true] {
                let other = mismatch ? desktopReadings.first(where: { $0.agent != sample.agent }) : nil
                let p = MossProbe(), env = try await p.transcriptFixture()
                defer { env.cleanUp() }
                try await beginLocalReading(p,env,local:other?.local,expecting:other?.agent)
                p.event("input.transcript.done", ["turn":"t","text":sample.cloud])
                p.event("input.completed", ["turn":"t","run_id":"r","outcome":"response"])
                for engine in [Engine.muse,.grokbot] {
                    try p.dispatchCall(engine.rawValue,"start_job",["agent":engine.rawValue,"task":sample.revision])
                    try await p.waitForReceipt(engine.rawValue)
                }
                XCTAssertTrue(env.agents.isEmpty,sample.cloud)
            }
        }
    }

    @MainActor func testEarlyNameHintCannotOverrideWithdrawalOrReplaceAToolCall() async throws {
        for sample in desktopReadings {
            for withdrawn in [false,true] {
                let p = MossProbe(), env = try await p.transcriptFixture()
                defer { env.cleanUp() }
                try await beginLocalReading(p,env,local:sample.local,expecting:sample.agent)
                p.event("input.transcript.done", ["turn":"t","text":sample.cloud])
                p.event("input.completed", ["turn":"t","run_id":"r","outcome":"response"])
                if withdrawn {
                    p.event("input.transcript.revised", ["turn":"t","text":"不要让 \(sample.agent.name) 做了。"])
                    try p.invoke("r","start_job",["agent":sample.agent.rawValue,"task":sample.revision])
                } else {
                    p.event("input.transcript.revised", ["turn":"t","text":sample.revision])
                    p.reply("output.transcript.done",["text":sample.agent == .muse ? "63" : "55"])
                    p.reply("response.ended",["status":"completed"])
                }
                XCTAssertTrue(env.agents.isEmpty)
                XCTAssertTrue(env.desk.jobs.isEmpty)
            }
        }
    }

    @MainActor func testUnverifiedAddressCannotFallBackToOldJobOrToolQuote() async throws {
        for sample in desktopReadings {
            for clipped in [false,true] {
                for followUp in [false,true] {
                    let p = MossProbe(), env = try await p.transcriptFixture()
                    defer { env.cleanUp() }
                    try await beginLocalReading(p,env,local:nil,expecting:nil)
                    var calls = [String]()
                    env.desk.voice.onTool = { name,_ in calls.append(name); return "unexpected" }
                    p.event("input.transcript.done", ["turn":"t","text":sample.cloud])
                    p.event("input.completed", ["turn":"t","run_id":"r","outcome":"response"])
                    if clipped { p.event("input.transcript.revised", ["turn":"t","text":sample.revision]) }
                    if followUp {
                        try p.dispatchCall("prior","send_message",["job":"1","message":sample.revision])
                    } else {
                        try p.dispatchCall("prior","start_job",["agent":"codex","task":sample.revision,"address":"Codex"])
                    }
                    try await p.waitForReceipt("prior")
                    XCTAssertTrue(calls.isEmpty,sample.cloud)
                }
            }
        }
    }

    @MainActor func testLateLocalReadingRestoresNameWithLatestBodyExactlyOnce() async throws {
        for sample in desktopReadings {
            let p = MossProbe(), env = try await p.transcriptFixture()
            defer { env.cleanUp() }
            try await beginLocalReading(p,env,local:sample.local,expecting:nil,delayed:true)
            p.event("input.transcript.done", ["turn":"t","text":sample.cloud])
            p.event("input.completed", ["turn":"t","run_id":"r","outcome":"response"])
            p.event("input.transcript.revised", ["turn":"t","text":sample.revision])
            let args = ["agent":sample.agent.rawValue,"task":sample.revision]
            try p.dispatchCall("slow","start_job",args)
            try p.dispatchCall("slow","start_job",args)
            XCTAssertTrue(env.agents.isEmpty)
            try await p.waitForReceipt("slow")
            XCTAssertEqual(env.agents.map(\.engine),[sample.agent])
            let expected = "请让 \(sample.agent.name) " + sample.revision
            XCTAssertEqual(env.desk.voiceLog.last(where: { $0.fromUser })?.text,expected)
            XCTAssertEqual(env.agents.first?.prompts,[sample.revision])
            XCTAssertEqual(p.sent.filter { ($0["item"] as? Object)?["call_id"] as? String == "slow" }.count,1)
        }
    }

    @MainActor func testWithdrawalOrNewTurnInvalidatesPendingNameCheck() async throws {
        for sample in desktopReadings {
            for nextTurn in [false,true] {
                let p = MossProbe(), env = try await p.transcriptFixture()
                defer { env.cleanUp() }
                try await beginLocalReading(p,env,local:sample.local,expecting:nil,delayed:true)
                var calls = [String]()
                env.desk.voice.onTool = { name,_ in calls.append(name); return "unexpected" }
                p.event("input.transcript.done", ["turn":"t","text":sample.cloud])
                p.event("input.completed", ["turn":"t","run_id":"r","outcome":"response"])
                p.event("input.transcript.revised", ["turn":"t","text":sample.revision])
                try p.dispatchCall("stale","start_job",["agent":sample.agent.rawValue,"task":sample.revision])
                if nextTurn { p.completeSpeech("other","今天星期几？") }
                else { p.event("input.transcript.revised", ["turn":"t","text":"算了，先别派了。"]) }
                try await Task.sleep(for:.milliseconds(100))
                XCTAssertTrue(calls.isEmpty)
                XCTAssertEqual(env.desk.voiceLog.last(where: { $0.fromUser })?.text,
                               nextTurn ? "今天星期几？" : "算了，先别派了。")
            }
        }
    }
}

extension MossTranscriptTests {
    @MainActor private func prepareRecheck(_ p: MossProbe, _ env: DeskFixture) async throws -> String {
        let sample = desktopReadings[0]
        try await beginLocalReading(p,env,local:sample.local,expecting:.muse)
        p.event("input.transcript.done", ["turn":"t","text":sample.cloud])
        p.event("input.completed", ["turn":"t","run_id":"r","outcome":"response"])
        p.event("input.transcript.revised", ["turn":"t","text":sample.revision])
        p.event("response.ended", ["run_id":"r","turn_id":"t","status":"completed"])
        let request = try XCTUnwrap(p.sent.last(where:{ $0["action"] as? String == "response.create" }))
        let instructions = try XCTUnwrap((request["response"] as? Object)?["instructions"] as? String)
        XCTAssertTrue(instructions.contains("Muse"))
        XCTAssertFalse(instructions.contains("三十七"))
        XCTAssertTrue(env.agents.isEmpty)
        return try XCTUnwrap(request["event_id"] as? String)
    }

    @MainActor func testVerifiedOmissionLetsModelReconsiderOnlyTheOriginalOrderOnce() async throws {
        let p = MossProbe(), env = try await p.transcriptFixture()
        defer { env.cleanUp() }
        let id = try await prepareRecheck(p,env)
        p.event("response.created", ["turn_id":"t2","run_id":"retry","client_event_id":id])
        let task = "计算 37 加 26，只回复数字，不要做其他操作。"
        for run in ["r","retry","retry"] {
            try p.invoke(run,"start_job",["agent":"muse","task":task])
        }
        XCTAssertEqual(env.agents.map(\.engine),[.muse])
        XCTAssertEqual(env.agents.first?.prompts,[task])
    }

    @MainActor func testReviewCannotRedirectShareLoopOrRunAfterWithdrawal() async throws {
        for scenario in ["wrong","noTool","new","withdraw","share","otherEvent","silence","redirect"] {
            let p = MossProbe(), env = try await p.transcriptFixture()
            defer { env.cleanUp() }
            let id = try await prepareRecheck(p,env)
            var called = false
            env.desk.voice.onTool = { _, _ in called = true; return "unexpected" }
            if scenario == "silence" { env.desk.voice.silence() }
            p.event("response.created", ["turn_id":"t2","run_id":"retry","client_event_id":scenario == "otherEvent" ? "another" : id])
            switch scenario {
            case "noTool":
                p.event("response.ended", ["run_id":"retry","turn_id":"t2","status":"completed"])
                XCTAssertEqual(p.sent.filter { $0["action"] as? String == "response.create" }.count,1)
                XCTAssertTrue(env.desk.dispatchHint?.contains("还没有提交任务") == true)
            case "wrong": try p.invoke("retry","start_job",["agent":"grokbot","task":"换一个人"])
            case "redirect": try p.invoke("retry","start_job",["agent":"muse","task":"换成别的任务","retry_job":"3"])
            case "share": try p.invoke("retry","get_status",[:])
            case "new": p.completeSpeech("other","明天星期几？")
            case "withdraw": p.event("input.transcript.revised",["turn":"t","text":"不要派单了"])
            default: break
            }
            try p.invoke("retry","start_job",["agent":"muse","task":"转发"])
            XCTAssertFalse(called,scenario)
            XCTAssertTrue(env.agents.isEmpty)
        }
    }
}
