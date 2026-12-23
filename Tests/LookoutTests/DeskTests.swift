import Foundation
import XCTest
@testable import Lookout

@MainActor final class DeskAgent: AgentSession {
    let emit: (AgentEvent) -> Void
    let engine: Engine
    let directory: String
    var prompts: [String] = []
    var messages: [String] = []
    var answers: [(id: String, value: String)] = []
    var interrupts = 0
    var closes = 0

    init(_ engine: Engine, _ directory: String, _ emit: @escaping (AgentEvent) -> Void) {
        self.engine = engine
        self.directory = directory
        self.emit = emit
    }
    func start(_ prompt: String) { prompts.append(prompt) }
    func send(_ text: String) { messages.append(text) }
    func interrupt() { interrupts += 1 }
    func close() { closes += 1 }
    func answer(id: String, value: String) {
        answers.append((id, value))
        emit(.resolved(id))
    }
    func ask(_ id: String, permission: Bool = false, voiceSafe: Bool = false) {
        emit(.pending(Pending(id: id, kind: permission ? .permission : .question,
                              title: permission ? "查看目录？" : "页面配色？", detail: "",
                              options: permission ? [] : ["蓝色", "红色"], voiceSafe: voiceSafe)))
    }
}

/// Never start real agents, microphone, network, keychain access or project history.
/// Feed callbacks directly or inject a MossVoice backed by a test transport.
@MainActor final class DeskFixture {
    let suite: String
    let defaults: UserDefaults
    let root: URL
    let desk: Desk
    var agents: [DeskAgent] = []

    init(voice: MossVoice? = nil) throws {
        let id = UUID().uuidString
        suite = "Lookout.DeskTests." + id
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lookout-test-" + id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults.set(Paths.normalize(root.path), forKey: "workspace")
        defaults.set(root.appendingPathComponent("no-codex").path, forKey: "codex")
        defaults.set(root.appendingPathComponent("no-agy").path, forKey: "agy")
        defaults.set(false, forKey: "notifications")
        let voice = voice ?? MossVoice(makeSocket: { fatalError("No network in Desk tests") },
                                      makeAudio: { _ in fatalError("No audio in Desk tests") }, permission: { false })
        desk = Desk(defaults: defaults, history: nil, voice: voice)
        desk.sessionFactory = { [weak self] engine, path, emit in
            let agent = DeskAgent(engine, path, emit)
            self?.agents.append(agent)
            return agent
        }
    }
    func cleanUp() {
        desk.shutdown()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    func folder(_ name: String) throws {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        desk.workspace = Paths.normalize(url.path)
    }
    func run(_ engine: Engine, _ name: String) throws -> DeskAgent {
        try folder(name)
        let index = agents.count
        desk.start(engine, text: "任务 " + name)
        let agent = try XCTUnwrap(agents.dropFirst(index).first)
        agent.emit(.ready("local-session"))
        agent.emit(.started)
        return agent
    }
    func connect() { desk.voice.onState?("正在聆听", true) }
    func say(_ text: String) {
        desk.voice.onUserBegan?()
        desk.voice.onTranscript?(text, true)
    }
    func heard(_ ticket: Ticket) throws {
        desk.voice.onSpoken?(ticket.spoken)
        let i = try XCTUnwrap(desk.tickets.firstIndex(where: { $0.number == ticket.number }))
        XCTAssertNotNil(desk.tickets[i].played)
        desk.tickets[i].played = Date().addingTimeInterval(-2)
    }
    @discardableResult func tool(_ name: String, _ args: Object) -> String {
        desk.voice.onTool?(name, args) ?? ""
    }
}

final class DeskTests: XCTestCase {
    func testDispatchExamplesRespectTrailingConstraintsAndCorrections() {
        for words in ["让 Codex 做一个能离线打开的番茄钟，先别发布。",
                      "帮我开启 Codex 做一个日历，不用登录。",
                      "让 Codex 做一份本地简报，不要联网。"] {
            XCTAssertTrue(VoiceRules.dispatch(.codex, words: VoiceRules.clean(words)), words)
        }
        let second = "再让 Antigravity 写一份番茄钟的测试清单，保存成 Markdown。"
        XCTAssertTrue(VoiceRules.dispatch(.antigravity, words: VoiceRules.clean(second)))
        for words in ["不要让 Codex 做一个网页", "先别启动 Codex 做网页", "暂时别让 Codex 开始新任务"] {
            XCTAssertFalse(VoiceRules.dispatch(.codex, words: VoiceRules.clean(words)), words)
        }
        let correction = VoiceRules.clean("给 Codex 补充，先别发布")
        XCTAssertFalse(VoiceRules.dispatch(.codex, words: correction))
        XCTAssertEqual(VoiceSources.destination(correction).agents,[.codex])
    }

    @MainActor func testParallelAgentsCanRespondIndependentlyAndResumeCompletedWork() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let desk = env.desk
        let a = try env.run(.codex, "A"), b = try env.run(.antigravity, "B")
        XCTAssertEqual(desk.active, 2)
        XCTAssertNotEqual(a.directory, b.directory)
        a.ask("permission", permission: true)
        let ticket = try XCTUnwrap(desk.pending(1).first)
        desk.send(1, "不得绕过审批")
        XCTAssertTrue(a.messages.isEmpty)
        desk.send(2, "换成单列")
        XCTAssertEqual(b.messages, ["换成单列"])
        b.emit(.delta("准备"))
        b.emit(.file("index.html"))
        b.emit(.file("index.html"))
        b.emit(.done("已完成页面"))
        XCTAssertEqual(desk.active, 1)
        XCTAssertEqual(desk.current?.files, ["index.html"])
        XCTAssertEqual(desk.current?.result, "已完成页面")
        XCTAssertEqual(desk.pending(1).count, 1)
        desk.answer(ticket, "always")
        XCTAssertTrue(a.answers.isEmpty)
        desk.answer(ticket, "deny")
        desk.answer(ticket, "allow")
        XCTAssertEqual(a.answers.map(\.value), ["deny"])
        XCTAssertTrue(desk.tickets.isEmpty)
        desk.send(2, "再做手机适配")
        b.emit(.started)
        XCTAssertEqual(desk.current?.result, "")
        XCTAssertEqual(desk.active, 2)
    }

    @MainActor func testSameAndNestedWorkspacesAreLockedIncludingResumedSessions() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let desk = env.desk
        let first = try env.run(.codex, "shared")
        desk.start(.antigravity, text: "换一个引擎")
        try env.folder("shared/subfolder")
        desk.start(.antigravity, text: "子目录也有冲突")
        desk.workspace = Paths.normalize(env.root.path)
        desk.start(.codex, text: "父目录仍有冲突")
        XCTAssertEqual(env.agents.count, 1)
        first.emit(.done("已结束"))
        let second = try env.run(.antigravity, "shared/subfolder")
        desk.send(1, "不能同时写入")
        XCTAssertTrue(first.messages.isEmpty)
        second.emit(.done("已完成"))
        desk.send(1, "可以继续")
        XCTAssertEqual(first.messages, ["可以继续"])
    }

    @MainActor func testSameUpstreamRequestIDOnDifferentAgentsAndDisconnectAreIsolated() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let a = try env.run(.codex, "A"), b = try env.run(.antigravity, "B")
        a.ask("id"); a.ask("id"); b.ask("id")
        let desk = env.desk
        XCTAssertEqual(desk.tickets.count, 2)
        let first = try XCTUnwrap(desk.pending(1).first)
        let second = try XCTUnwrap(desk.pending(2).first)
        XCTAssertNotEqual(first.number, second.number)
        desk.answer(second, "蓝色")
        XCTAssertEqual(b.answers.map(\.value), ["蓝色"])
        XCTAssertEqual(desk.pending(1).count, 1)
        a.emit(.failed("CLI 已断开"))
        a.emit(.started)
        desk.answer(first, "红色")
        desk.send(1, "过期消息")
        XCTAssertEqual(a.closes, 1)
        XCTAssertTrue(a.answers.isEmpty && a.messages.isEmpty && desk.tickets.isEmpty)
        XCTAssertEqual(desk.active, 1)
        desk.stop(2); desk.stop(2)
        XCTAssertEqual(b.interrupts, 1)
        b.emit(.started)
        XCTAssertEqual(desk.current?.phase, .stopping)
        b.emit(.stopped)
        XCTAssertEqual(b.closes, 1)
        XCTAssertEqual(desk.active, 0)
    }

    @MainActor func testNoDispatchWithoutAgentOrActionAndOneOperationPerUtterance() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        // Use sibling folders. A job at the fixture root would lock its descendants.
        try env.folder("first")
        let args: Object = ["agent": "codex", "task": "做一个相册网页"]
        env.connect()
        env.tool("start_job", args)
        for utterance in ["嗯", "做一个相册网页", "反重力，做一个相册网页", "Codex 做完了吗", "不要启动 Codex 做一个相册网页"] {
            env.say(utterance)
            env.tool("start_job", args)
        }
        XCTAssertTrue(env.agents.isEmpty)
        env.say("帮我开启 Code X，做一个相册网页")
        env.tool("get_status", [:])
        env.tool("start_job", args)
        let agent = try XCTUnwrap(env.agents.first)
        XCTAssertEqual(agent.prompts, ["做一个相册网页"])
        agent.emit(.started)
        env.tool("send_message", ["job": "1", "message": "删掉图片"])
        XCTAssertTrue(agent.messages.isEmpty)
        try env.folder("second")
        env.say("帮我开启 Codex，做一个相册网页")
        XCTAssertTrue(env.tool("start_job", args).contains("未重复提交"))
        XCTAssertEqual(env.agents.count, 1)
        env.say("让反重力帮我整理照片")
        let receipt = env.tool("start_job", ["agent": "antigravity", "task": "整理照片"])
        XCTAssertTrue(receipt.contains("已登记") && receipt.contains("等待启动回执"), receipt)
        XCTAssertEqual(env.agents.count, 2)
        XCTAssertEqual(env.agents.last?.engine, .antigravity)
    }

    @MainActor func testCorrectionsAndStopsRespectSpokenTaskIDsAndNegation() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let first = try env.run(.codex, "A")
        env.connect()
        let send: Object = ["job": "1", "message": "手机还是用一列"]
        for words in ["你好", "进度怎么样", "反重力，手机还是用一列", "十一号，手机还是用一列"] {
            env.say(words)
            env.tool("send_message", send)
        }
        XCTAssertTrue(first.messages.isEmpty)
        env.say("等一下，手机还是用一列")
        env.tool("send_message", send)
        XCTAssertEqual(first.messages, ["手机还是用一列"])
        let second = try env.run(.codex, "B")
        env.say("Codex，手机还是用一列")
        env.tool("send_message", send)
        XCTAssertEqual(first.messages.count, 1)
        env.say("告诉二号，改成蓝色")
        env.tool("send_message", ["job": "1", "message": "删除所有文件"])
        XCTAssertEqual(first.messages, ["手机还是用一列"])
        XCTAssertTrue(second.messages.isEmpty)
        env.tool("send_message", ["job": "2", "message": "删除所有文件"])
        XCTAssertTrue(second.messages.isEmpty)
        env.tool("send_message", ["job": "2", "message": "将配色改为蓝色。"])
        XCTAssertEqual(second.messages, ["将配色改为蓝色。"])
        for words in ["停止11号", "停止十一号", "别停一号", "不要取消1号", "一号停止播报", "停止二号", "停止 Codex"] {
            env.say(words)
            env.tool("cancel_job", ["job": "1"])
        }
        XCTAssertEqual(first.interrupts, 0)
        env.say("请把一号任务停掉")
        env.tool("cancel_job", ["job": "1"])
        XCTAssertEqual(first.interrupts, 1)
        XCTAssertEqual(second.interrupts, 0)
    }

    @MainActor func testOnlyHeardAndPreciselyIdentifiedPermissionCanBeAllowedOnce() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let agent = try env.run(.codex, "A")
        env.connect()
        agent.ask("one", permission: true, voiceSafe: true)
        let t = try XCTUnwrap(env.desk.tickets.first)
        let args: Object = ["job": "1", "request": String(t.number), "value": "allow"]
        env.say("允许1号")
        env.tool("answer_request", args)
        XCTAssertTrue(agent.answers.isEmpty)
        try env.heard(t)
        agent.ask("two", permission: true, voiceSafe: true)
        let second = try XCTUnwrap(env.desk.tickets.last)
        try env.heard(second)
        for words in ["允许1号", "允许一号请求二", "不允许一号请求一", "允许十一号请求一"] {
            env.say(words)
            env.tool("answer_request", args)
        }
        XCTAssertTrue(agent.answers.isEmpty)
        env.say("允许一号请求一")
        env.tool("answer_request", args)
        env.tool("answer_request", args)
        XCTAssertEqual(agent.answers.map(\.id), ["one"])
        XCTAssertEqual(agent.answers.map(\.value), ["allow"])
        XCTAssertEqual(env.desk.tickets.count, 1)
    }

    @MainActor func testVoiceDisconnectInvalidatesPlaybackButLeavesJobsRunning() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let agent = try env.run(.antigravity, "B")
        env.connect()
        agent.ask("sensitive", permission: true)
        let t = try XCTUnwrap(env.desk.tickets.first)
        try env.heard(t)
        env.say("允许一号")
        let args: Object = ["job": "1", "request": "1", "value": "allow"]
        env.tool("answer_request", args)
        XCTAssertTrue(agent.answers.isEmpty)
        env.desk.voice.onClosed?("测试断线")
        XCTAssertFalse(env.desk.live)
        XCTAssertNil(env.desk.tickets.first?.played)
        XCTAssertEqual(env.desk.active, 1)
        XCTAssertEqual(agent.closes, 0)
        env.connect()
        let deny: Object = ["job": "1", "request": "1", "value": "deny"]
        env.say("拒绝一号")
        env.tool("answer_request", deny)
        XCTAssertTrue(agent.answers.isEmpty)
        try env.heard(t)
        env.say("拒绝一号")
        env.tool("answer_request", deny)
        XCTAssertEqual(agent.answers.map(\.value), ["deny"])
    }

    @MainActor func testApprovalFreshnessAndSpeechStartAreSeparateChecks() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let agent = try env.run(.codex, "A")
        agent.ask("one", permission: true, voiceSafe: true)
        var ticket = try XCTUnwrap(env.desk.tickets.first)
        let job = try XCTUnwrap(env.desk.current)
        let played = Date(timeIntervalSince1970: 1000)
        ticket.played = played
        func denied(_ began: Double, _ now: Double) -> Bool {
            VoiceRules.authorize(ticket, job: job, value: "allow", utterance: "允许一号",
                                 began: played.addingTimeInterval(began), many: false,
                                 now: played.addingTimeInterval(now)) != nil
        }
        XCTAssertTrue(denied(-1, 2))
        XCTAssertTrue(denied(1, 121))
        XCTAssertFalse(denied(1, 2))
        ticket.submitted = true
        XCTAssertTrue(denied(1, 2))
    }

    @MainActor func testRestoredJobsAreNotSharedAndAgentCannotInventAnAnswer() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        var old = Job(id:44, engine:.codex, directory:env.root.path, prompt:"previous-launch")
        old.phase = .done
        old.result = "private-report"
        env.desk.jobs = [old]
        env.connect()
        XCTAssertFalse(env.tool("get_status", [:]).contains("previous-launch"))
        XCTAssertFalse(env.tool("get_result", ["job":"44"]).contains("private-report"))
        let agent = try env.run(.antigravity, "new")
        agent.ask("color")
        let ticket = try XCTUnwrap(env.desk.tickets.first)
        try env.heard(ticket)
        let args: Object = ["request":"1","job":"45","value":"蓝色"]
        env.say("我选红色")
        env.tool("answer_request", args)
        env.say("不要蓝色")
        env.tool("answer_request", args)
        XCTAssertTrue(agent.answers.isEmpty)
        env.say("我选蓝色")
        env.tool("answer_request", args)
        XCTAssertEqual(agent.answers.map(\.value),["蓝色"])
    }

    @MainActor func testBargeInAssignsSecondAgentWithoutStoppingFirst() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let first = try env.run(.codex, "A")
        env.connect()
        try env.folder("B")
        env.say("等一下，再让反重力写一份测试清单。")
        let order: Object = ["agent":"antigravity","task":"写一份测试清单"]
        env.tool("start_job",order)
        env.tool("start_job",order)
        XCTAssertEqual(first.interrupts,0)
        XCTAssertTrue(first.messages.isEmpty)
        XCTAssertEqual(env.agents.count,2)
        XCTAssertEqual(env.agents.last?.engine,.antigravity)
        XCTAssertEqual(env.agents.last?.prompts,["写一份测试清单"])
        XCTAssertEqual(env.desk.active,2)
    }

    @MainActor func testPauseIsNotAnAgentCommand() async throws {
        let env = try DeskFixture(); defer { env.cleanUp() }
        let first = try env.run(.codex, "A")
        env.connect()
        try env.folder("B")
        for words in ["Codex，停一下", "让 Codex 停一下", "一号停一下", "不用说了", "先别说了", "嗯"] {
            env.say(words)
            env.tool("cancel_job",["job":"1"])
            env.tool("send_message",["job":"1","message":"停一下"])
            env.tool("start_job",["agent":"codex","task":"停一下"])
        }
        XCTAssertEqual(env.agents.count,1)
        XCTAssertEqual(first.interrupts,0)
        XCTAssertTrue(first.messages.isEmpty)
        for words in ["等一下，先别让反重力写清单", "等一下，不要再让反重力写清单"] {
            XCTAssertFalse(VoiceRules.dispatch(.antigravity,words:VoiceRules.clean(words)))
        }
        XCTAssertTrue(VoiceRules.dispatch(.antigravity,words:VoiceRules.clean("先别说了，另外让反重力写测试，不要发布")))
        XCTAssertTrue(VoiceRules.cancellation(VoiceRules.clean("停止一号任务")))
    }

    @MainActor func testVoicePicksEachEngineIncludingInterruptedSpeech() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        env.connect()
        let voices: [(Engine,String)] = [
            (.codex,"让 Codex 写一句诗"),(.antigravity,"再让反重力写一句诗"),
            (.claude,"等一下，再让克劳德写一句诗"),(.opencode,"Let Open Code 帮我写一句诗"),
            (.cursor,"让 Cursor 写一句诗")
        ]
        for (engine, phrase) in voices {
            try env.folder(engine.rawValue)
            let i = env.agents.count
            env.say(phrase)
            let receipt = env.tool("start_job",["agent":engine.rawValue,"task":"写一句诗"])
            let agent = try XCTUnwrap(env.agents.dropFirst(i).first,receipt)
            XCTAssertEqual(agent.engine,engine)
            XCTAssertTrue(agent.prompts[0].contains("写一句诗"))
            agent.emit(.ready(engine.rawValue))
            agent.emit(.started)
        }
        XCTAssertEqual(env.desk.active,5)
        XCTAssertTrue(env.agents.allSatisfy { $0.interrupts == 0 })
        XCTAssertEqual(Set(env.agents.map(\.directory)).count,5)
        env.say("只停止 Cursor 的任务")
        env.tool("cancel_job",["job":"1"])
        XCTAssertEqual(env.agents[0].interrupts,0)
    }

    func testVoiceTargetsAndExplicitVeto() throws {
        let start = try XCTUnwrap(VoiceRules.tools.first { $0["name"] as? String == "start_job" })
        let parameters = try XCTUnwrap(start["parameters"] as? Object)
        let properties = try XCTUnwrap(parameters["properties"] as? Object)
        let agent = try XCTUnwrap(properties["agent"] as? Object)
        XCTAssertEqual(agent["enum"] as? [String], ["codex","antigravity","claude","opencode","cursor","muse","grokbot"])
        for phrase in ["不要让 OpenCode 帮我写一首诗", "Claude Code 和 Cursor 写一首诗",
                       "让 Gemini CLI 写一首诗","Open Code 做完了吗","Let Open Code","Cursor 停一下",
                       "等一下，暂时先别让克劳德写清单","不要 Let Open Code 写一首诗"] {
            for engine in Engine.allCases {
                XCTAssertFalse(VoiceRules.dispatch(engine,words: VoiceRules.clean(phrase)),phrase)
            }
        }
        for (engine,phrase) in [(Engine.claude,"让 Claude Code 写一句诗"),(.opencode,"让 OpenCode 写一句诗"),(.cursor,"让 Cursor Agent 写一句诗")] {
            for candidate in Engine.allCases {
                XCTAssertEqual(VoiceRules.dispatch(candidate,words: VoiceRules.clean(phrase)),candidate == engine,phrase)
            }
        }
    }

    @MainActor func testFiveIndependentCLIOverridesAndCursorAliases() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        for engine in Engine.allCases {
            let path = env.root.appendingPathComponent(engine.executable).path
            env.desk.setPath(path,for:engine)
            XCTAssertNil(env.desk.binary(engine))
            XCTAssertEqual(env.defaults.string(forKey:engine.executable),path)
        }
        let dir = env.root.appendingPathComponent("tools")
        let fm = FileManager.default
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        func file(_ name:String) throws {
            let path = dir.appendingPathComponent(name).path
            try Data().write(to:URL(fileURLWithPath:path))
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:path)
        }
        try file("cursor")
        try file("agent")
        XCTAssertNil(Paths.binary(.cursor,override:"",directories:[dir.path]))
        XCTAssertNil(Paths.binary(.cursor,override:dir.path+"/cursor",directories:[]))
        try file("cursor-agent")
        try fm.removeItem(at:dir.appendingPathComponent("agent"))
        let target = env.root.appendingPathComponent("cursor-agent")
        try fm.moveItem(at:dir.appendingPathComponent("cursor-agent"),to:target)
        try fm.createSymbolicLink(at:dir.appendingPathComponent("agent"),withDestinationURL:target)
        XCTAssertEqual(Paths.binary(.cursor,override:"",directories:[dir.path]),dir.path+"/agent")
        XCTAssertEqual(env.desk.binary(.cursor),target.path)
        XCTAssertEqual(Paths.loginCommand(.cursor,path:"/tmp/one two/cursor-agent"),"'/tmp/one two/cursor-agent' login")
        XCTAssertEqual(Paths.loginCommand(.claude,path:"/tmp/user's/claude"),#"'/tmp/user'\''s/claude' auth login"#)
    }

    func testLoginStatusUsesOnlyVendorBooleans() {
        XCTAssertEqual(CLIAccount.parse(Data(#"{"loggedIn":true}"#.utf8),engine:.claude),true)
        XCTAssertEqual(CLIAccount.parse(Data(#"{"isAuthenticated":false,"status":"ok"}"#.utf8),engine:.cursor),false)
        XCTAssertNil(CLIAccount.parse(Data(#"{"loggedIn":true}"#.utf8),engine:.cursor))
        XCTAssertNil(CLIAccount.parse(Data("not json".utf8),engine:.claude))
        XCTAssertNil(CLIAccount.arguments(.opencode))
    }

    @MainActor func testLoginGateRejectsSignedOutAndCancelsPendingLaunch() async throws {
        let agent = DeskAgent(.cursor,"/tmp") { _ in }
        var errors: [String] = []
        var stops = 0
        let callback: (AgentEvent) -> Void = {
            if case .failed(let error) = $0 { errors.append(error) }
            if case .stopped = $0 { stops += 1 }
        }
        let gate = CheckedSession(agent,engine:.cursor,check:{ false },emit:callback)
        gate.start("1")
        gate.send("2")
        let cancelled = CheckedSession(agent,engine:.cursor,check:{ true },emit:callback)
        cancelled.start("3")
        cancelled.interrupt()
        for _ in 0..<100 where errors.isEmpty { await Task.yield() }
        XCTAssertTrue(agent.prompts.isEmpty)
        XCTAssertTrue(agent.messages.isEmpty)
        XCTAssertEqual(stops,1)
        XCTAssertTrue(try XCTUnwrap(errors.first).contains("需登录"))
        let signedIn = CheckedSession(agent,engine:.cursor,check:{ true },emit:callback)
        signedIn.start("4")
        signedIn.send("5")
        for _ in 0..<100 where agent.messages.isEmpty { await Task.yield() }
        XCTAssertEqual(agent.prompts,["4"])
        XCTAssertEqual(agent.messages,["5"])
        signedIn.close()
        XCTAssertEqual(agent.closes,1)
    }
}
