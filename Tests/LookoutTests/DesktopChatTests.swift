import Foundation
import XCTest
@testable import Lookout

@MainActor private final class LocalDesktop: DesktopTransport {
    var requests = [DesktopRequest]()
    var next: (DesktopRequest) throws -> DesktopUpdate = { _ in DesktopUpdate() }
    var polls = 0
    var problem: DesktopFailure?
    func submit(_ request: DesktopRequest) async throws {
        if let problem { throw problem }
        requests.append(request)
    }
    func poll(_ request: DesktopRequest) async throws -> DesktopUpdate {
        polls += 1
        return try next(request)
    }
}

final class DesktopChatTests: XCTestCase {
    func testCleanMessageAndGrokLinkAtExactLimit() throws {
        let text = "把示例排成表格，只回复表格。"
        let request = DesktopRequest(task:"000000",text:text)
        XCTAssertEqual(request.wire,text)
        XCTAssertEqual(request.linkText,text)
        XCTAssertEqual(URLComponents(url:try XCTUnwrap(request.deepLink),resolvingAgainstBaseURL:false)?.queryItems?.first?.value,text)
        let max = text + String(repeating:"。",count:1000 - request.wire.utf16.count)
        let exact = DesktopRequest(task:"000000",text:max)
        XCTAssertEqual(exact.linkText.utf16.count,1000)
        XCTAssertNotNil(exact.deepLink)
        XCTAssertNil(DesktopRequest.problem(max,for:.grokbot))
        XCTAssertNotNil(DesktopRequest.problem(max+"。",for:.grokbot))
        XCTAssertNil(DesktopRequest(task:"000000",text:max+"。").deepLink)
        XCTAssertNil(DesktopRequest.problem(String(repeating:"字",count:800),for:.grokbot))
    }

    func testOtherSpaceUsesOnlyTheRetainedLogOrItsOriginalWindow() {
        func unexpected() -> DesktopBindingCheck { XCTFail("Unexpected AX lookup"); return .changed }
        for windows:[Int]? in [[],nil] {
            let direct = DesktopBindingCheck.resolve(listed:windows,bound:1,same:==,
                retained:{ .verified },inspect:unexpected)
            XCTAssertEqual(direct,.background)
            let webKit = DesktopBindingCheck.resolve(listed:windows,bound:1,same:==,
                retained:{ .unavailable },inspect:{ .verified })
            XCTAssertEqual(webKit,.background)
            XCTAssertEqual(DesktopBindingCheck.resolve(listed:windows,bound:1,same:==,
                retained:{ .unavailable },inspect:{ .unavailable }),.unavailable)
            XCTAssertEqual(DesktopBindingCheck.resolve(listed:windows,bound:1,same:==,
                retained:{ .changed },inspect:unexpected),.changed)
        }
        XCTAssertEqual(DesktopBindingCheck.resolve(listed:[2],bound:1,same:==,
            retained:unexpected,inspect:unexpected),.changed)
        XCTAssertEqual(DesktopBindingCheck.resolve(listed:[1,2],bound:1,same:==,
            retained:unexpected,inspect:unexpected),.unavailable)
        XCTAssertEqual(DesktopBindingCheck.resolve(listed:[1],bound:1,same:==,
            retained:unexpected,inspect:{ .changed }),.changed)
    }

    func testDetachedLogOrSwitchedBotCannotSupplyBackgroundResults() {
        func verify(_ log:Bool?,_ heading:Bool?,_ bot:String?,_ active:String) -> DesktopBindingCheck {
            .retained(logAttached:log,headingAttached:heading,bot:bot,currentBot:active)
        }
        XCTAssertEqual(verify(true,nil,nil,""),.verified)
        XCTAssertEqual(verify(nil,true,"A","A"),.unavailable)
        XCTAssertEqual(verify(false,true,"A","A"),.changed)
        XCTAssertEqual(verify(true,false,"A","A"),.changed)
        XCTAssertEqual(verify(true,nil,"A","A"),.unavailable)
        XCTAssertEqual(verify(true,true,"A",""),.unavailable)
        XCTAssertEqual(verify(true,true,"A","B"),.changed)
        XCTAssertEqual(verify(true,true,"A","A"),.verified)
    }

    func testReadbackRequiresExactEchoThenStableReply() throws {
        let question = DesktopRequest(task:"A",text:"列出方案")
        for engine in [Engine.grokbot,.muse] {
            var turn = DesktopTurn<Int>()
            let rows:[(Int,DesktopRow)] = [(1,.sent(question.wire)),(2,.chrome),(3,.reply("未写完"))]
            XCTAssertThrowsError(try turn.observe(question,engine:engine,rows:[(1,.reply("旧回复"))],busy:false,now:0))
            XCTAssertTrue(try turn.observe(question,engine:engine,rows:rows,busy:false,now:1).update.echoed)
            XCTAssertNil(try turn.observe(question,engine:engine,rows:rows,busy:true,now:4).reply)
            XCTAssertNil(try turn.observe(question,engine:engine,rows:rows,busy:false,now:5).reply)
            let final = rows + [(4,DesktopRow.reply("完整回复"))]
            XCTAssertNil(try turn.observe(question,engine:engine,rows:final,busy:false,now:8).reply)
            turn.suspend()
            XCTAssertNil(try turn.observe(question,engine:engine,rows:final,busy:false,now:13).reply)
            let result = try turn.observe(question,engine:engine,rows:final,busy:false,now:16)
            XCTAssertEqual(result.reply,4)
            XCTAssertEqual(result.update.reply,"完整回复")
        }
    }

    func testPartialStreamResetsClockAndUnrelatedRowsFailClosed() throws {
        let q = DesktopRequest(task:"A",text:"问题")
        typealias Rows = [(Int,DesktopRow)]
        let open:Rows = [(1,.sent(q.wire))]
        let final:Rows = open + [(2,.reply("完成"))]
        var turn = DesktopTurn<Int>()
        XCTAssertNil(try turn.observe(q,engine:.muse,rows:open+[(2,.reply("完"))],busy:false,now:1).reply)
        XCTAssertNil(try turn.observe(q,engine:.muse,rows:final,busy:false,now:4).reply)
        XCTAssertNil(try turn.observe(q,engine:.muse,rows:final+[(3,.pending)],busy:false,now:7).reply)
        XCTAssertNil(try turn.observe(q,engine:.muse,rows:final,busy:false,now:11).reply)
        let bad:[Rows] = [[],[(9,.sent(q.wire))],[(1,.sent("别的任务"))],[(2,.reply(q.wire))],
                           final+[(3,.sent(q.wire))],final+[(3,.sent("用户的插话"))],final+[(3,.unknown)]]
        for sample in bad {
            XCTAssertThrowsError(try turn.observe(q,engine:.muse,rows:sample,busy:false,now:20))
        }
    }

    func testDraftPolicyPreservesAllVisibleCharactersAndAttachments() {
        for s in [""," ","\n","\u{00a0}","\u{200b}","\u{feff} \r\n"] { XCTAssertTrue(DesktopComposer.blank(s)) }
        for s in ["。","a"," 🦘 ","\u{fffc}","\u{200b}字","输入消息","1"] { XCTAssertFalse(DesktopComposer.blank(s)) }
        XCTAssertFalse(DesktopComposer.blank(nil))
    }

    func testHiddenWindowHasSeparateGraceAndOnlyOneProgressHint() throws {
        var wait = DesktopWait(start:0)
        XCTAssertNil(try wait.progress(now:1,unavailable:true,acknowledged:false))
        XCTAssertNil(try wait.progress(now:26,unavailable:true,acknowledged:false))
        XCTAssertTrue(try XCTUnwrap(wait.progress(now:43,unavailable:true,acknowledged:false)).contains("不会重发"))
        XCTAssertNil(try wait.progress(now:88,unavailable:true,acknowledged:false))
        XCTAssertThrowsError(try wait.progress(now:91,unavailable:true,acknowledged:false))
        var recovered = DesktopWait(start:0)
        XCTAssertNil(try recovered.progress(now:2,unavailable:true,acknowledged:false))
        XCTAssertNil(try recovered.progress(now:30,unavailable:false,acknowledged:false))
        XCTAssertNotNil(try recovered.progress(now:53,unavailable:false,acknowledged:false))
        XCTAssertThrowsError(try recovered.progress(now:55,unavailable:false,acknowledged:false))
        var acknowledged = DesktopWait(start:0)
        XCTAssertNotNil(try acknowledged.progress(now:43,unavailable:false,acknowledged:true))
        XCTAssertNil(try acknowledged.progress(now:899,unavailable:false,acknowledged:true))
        XCTAssertThrowsError(try acknowledged.progress(now:901,unavailable:false,acknowledged:true))
    }

    @MainActor func testHiddenThenReadableCompletesInBackgroundWithoutResending() async throws {
        for engine in [Engine.muse,.grokbot] {
            let local = LocalDesktop()
            var replies = [String](), started = 0
            local.next = { _ in DesktopUpdate(unavailable:true) }
            let chat = DesktopChat(engine:engine,transport:local,pollMS:3) { event in
                switch event {
                case .started: started += 1
                case .done(let text): replies.append(text)
                case .failed(let problem): XCTFail(problem)
                default: break
                }
            }
            defer { chat.close() }
            chat.start("只回复数字")
            try await waitUntil { local.polls > 1 }
            XCTAssertEqual(started,0)
            chat.start("重复")
            local.next = { _ in DesktopUpdate(echoed:true,reply:"42") }
            try await waitUntil { replies.count == 1 }
            XCTAssertEqual(replies,["42"])
            XCTAssertEqual(started,1)
            XCTAssertEqual(local.requests.count,1)
        }
    }

    func testOnlyExactPrimaryBotLinkPreviewCanBeAccepted() {
        let req=DesktopRequest(task:"A1",text:"多段落測試\n\n中文 English + &/%")
        XCTAssertFalse(req.linkText.contains("\n"))
        XCTAssertTrue(req.matchesInput(req.linkText+"\n",engine:.grokbot))
        XCTAssertFalse(req.matchesInput(req.linkText,engine:.muse))
        func allowed(_ title:String="要为测试助手添加消息吗？",source:String="此消息来自一个链接",
                     content:String?=nil,buttons:[String]=["取消","确认"],bot:String="测试助手") -> Bool {
            req.isPreview(title:title,source:source,preview:content ?? req.linkText,buttons:buttons,bot:bot)
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(bot:""))
        XCTAssertFalse(allowed(bot:"另一个"))
        XCTAssertFalse(allowed("确认执行吗？"))
        XCTAssertFalse(allowed(source:"此工具需要授权"))
        XCTAssertFalse(allowed(content:req.linkText+" 别的任务"))
        XCTAssertFalse(allowed(content:DesktopRequest(task:req.task,text:"多段落測試").linkText))
        XCTAssertFalse(allowed(buttons:["取消","确认","允许"]))
        XCTAssertFalse(allowed(buttons:["取消","发送"]))
    }
    func testPrimaryBotURLDoesNotAllowQueryInjection() throws {
        let r = DesktopRequest(task:"t",text:"中文🦘 +&id=other?x=#42%\nhttps://local.invalid/")
        let url = try XCTUnwrap(r.deepLink)
        XCTAssertEqual(url.scheme,"grokbot")
        XCTAssertEqual(url.host,"app")
        XCTAssertEqual(url.path,"/v1/prompt")
        XCTAssertEqual(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,[URLQueryItem(name:"text",value:r.linkText)])
        XCTAssertNil(url.fragment)
        XCTAssertNotNil(DesktopRequest(task:"t",text:String(repeating:"🦘",count:500)).deepLink)
        let long = String(repeating:"🦘",count:501)
        XCTAssertNil(DesktopRequest(task:"t",text:long).deepLink)
        XCTAssertNotNil(DesktopRequest.problem(long,for:.grokbot))
        XCTAssertNil(DesktopRequest.problem(long,for:.muse))
        XCTAssertNotNil(DesktopRequest.problem(" \n",for:.muse))
        XCTAssertNotNil(DesktopRequest.problem("abc\u{0}def",for:.grokbot))
    }
    @MainActor private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<200 where !ready() { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertTrue(ready())
    }
    @MainActor func testOrdinaryQuestionDoesNotBecomeAnApprovalAndFollowupContainsOnlyText() async throws {
        for engine in [Engine.muse,.grokbot] {
            let local = LocalDesktop()
            var replies = [String]()
            local.next = { _ in DesktopUpdate(reply:"尚未验证") }
            let chat = DesktopChat(engine:engine,transport:local,pollMS:3) { event in
                switch event {
                case .pending: XCTFail("No structured approvals in desktop chats")
                case .done(let value): replies.append(value)
                case .failed(let message): XCTFail(message)
                default: break
                }
            }
            defer { chat.close() }
            chat.start("查天气")
            try await waitUntil { local.polls > 1 }
            XCTAssertTrue(replies.isEmpty)
            local.next = { _ in DesktopUpdate(echoed:true,reply:"哪个城市？") }
            try await waitUntil { replies.count == 1 }
            chat.answer(id:"wrong",value:"允许")
            XCTAssertEqual(local.requests.count,1)
            local.next = { _ in DesktopUpdate(echoed:true,reply:"上海晴") }
            chat.send("上海")
            try await waitUntil { replies.count == 2 }
            XCTAssertEqual(replies,["哪个城市？","上海晴"])
            XCTAssertEqual(local.requests.map(\.wire),["查天气","上海"])
            XCTAssertEqual(local.requests.first?.task,local.requests.last?.task)
            XCTAssertNotEqual(local.requests.first?.tag,local.requests.last?.tag)
        }
    }

    @MainActor func testComposerBlockThenSpokenRetryOnlySubmitsTheAssignment() async throws {
        for engine in [Engine.muse,.grokbot] {
            let env = try DeskFixture()
            defer { env.cleanUp() }
            let chat = LocalDesktop()
            chat.problem = DesktopFailure("输入框有草稿", draftBlocked:true)
            chat.next = { _ in DesktopUpdate(echoed:true,reply:"已整理") }
            env.desk.sessionFactory = { target,_,emit in
                DesktopChat(engine:target,transport:chat,pollMS:3,emit:emit)
            }
            env.desk.voice.onState?("正在聆听",true)
            env.say("让 \(engine.name) 帮我把这周的例会整理下，嗯，就列三条，先别发邮件。")
            let body = "整理本周例会的三条要点，不发送邮件。"
            env.tool("start_job",["agent":engine.rawValue,"task":body])
            try await waitUntil { env.desk.jobs.first?.phase == .failed }
            XCTAssertTrue(chat.requests.isEmpty)
            chat.problem = nil
            env.say("那个已经处理好了，你把之前的再派一下。")
            env.tool("start_job",["agent":engine.rawValue,"retry_job":"1","task":body])
            try await waitUntil { env.desk.jobs.first?.phase == .done }
            XCTAssertEqual(chat.requests.map(\.wire),[body])
            let url = try XCTUnwrap(chat.requests.first?.deepLink)
            XCTAssertEqual(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first?.value,body)
            XCTAssertEqual(env.desk.jobs.first?.result,"已整理")
            env.say("再补充一下，让它用英文。")
            env.tool("send_message",["job":"2","message":"请用英文整理。"])
            try await waitUntil { chat.requests.count==2 }
            XCTAssertEqual(chat.requests.map(\.wire),[body,"请用英文整理。"])
        }
    }

    @MainActor func testUnconfirmedSendIsNeverRetriedAndStopIgnoresLateResult() async throws {
        let local = LocalDesktop()
        var started = 0, stopped = 0, finished = 0
        let chat = DesktopChat(engine:.grokbot,transport:local,pollMS:3) { event in
            switch event {
            case .started: started += 1
            case .stopped: stopped += 1
            case .done, .failed: finished += 1
            default: break
            }
        }
        chat.start("查天气")
        chat.start("重复")
        try await waitUntil { local.polls > 1 }
        XCTAssertEqual(started,0)
        local.next = { _ in DesktopUpdate(echoed:true) }
        try await waitUntil { started > 0 }
        chat.interrupt()
        local.next = { _ in DesktopUpdate(echoed:true,reply:"迟到") }
        chat.send("迟到的消息")
        try await Task.sleep(for:.milliseconds(25))
        XCTAssertEqual(local.requests.count,1)
        XCTAssertEqual(started,1)
        XCTAssertEqual(stopped,1)
        XCTAssertEqual(finished,0)
    }
}
