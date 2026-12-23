import Foundation
import XCTest
@testable import Lookout

@MainActor private final class LocalDesktop: DesktopTransport {
    var requests = [DesktopRequest]()
    var next: (DesktopRequest) throws -> DesktopUpdate = { _ in DesktopUpdate() }
    var polls = 0
    func submit(_ request: DesktopRequest) async throws { requests.append(request) }
    func poll(_ request: DesktopRequest) async throws -> DesktopUpdate {
        polls += 1
        return try next(request)
    }
}

final class DesktopChatTests: XCTestCase {
    func testShortAnswersKeepMarkersAndGrokLinkStillFitsExactlyAtTheLimit() throws {
        let text = "请计算 2 + 3，只回复数字。"
        let request = DesktopRequest(task:"000000",text:text)
        let rule = "回复格式限制（如只写结果）只适用于两行标记之间的正文，两行标记必须保留。"
        XCTAssertTrue(request.wire.contains(rule))
        XCTAssertTrue(request.linkText.contains(rule))
        XCTAssertNil(request.parse("5"))
        XCTAssertEqual(request.parse("\(request.token)\n5\n\(request.end)"),.answer("5"))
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

    func testReadbackSkipsPreviousRowsAndBindsTheExactNewReply() {
        let first = DesktopRequest(task:"one",text:"上一轮",nonce:"00000001")
        let current = DesktopRequest(task:"one",text:"这次",nonce:"00000002")
        let old = "\(first.token)\n上一轮的回答\n\(first.end)"
        let valid = "\(current.token)\n这次的回答\n\(current.end)"
        let rows = [valid,old,current.wire,"\(current.token)\n未完成",valid]
        var reads:[Int] = []
        let scanned = DesktopUpdate.scan(current,rows:Array(rows.indices),existed:{ $0 == 0 },text:{
            reads.append($0)
            return rows[$0]
        })
        XCTAssertEqual(reads,[1,2,3,4])
        XCTAssertTrue(scanned.update.echoed)
        XCTAssertEqual(scanned.update.messages,[valid])
        XCTAssertEqual(scanned.reply,4)
        let stale = DesktopUpdate.scan(current,rows:[old],existed:{ _ in false },text:{ $0 })
        XCTAssertFalse(stale.update.echoed)
        XCTAssertNil(stale.reply)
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
            local.next = { request in DesktopUpdate(messages:["\(request.token)\n42\n\(request.end)"]) }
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
    func testReplyIsScopedAndEchoIsNeverAResult() {
        let r = DesktopRequest(task:"task", text:"查新闻", nonce:"1234")
        XCTAssertNil(r.parse(r.wire))
        XCTAssertEqual(r.parse("Muse  \(r.token) 测试成功 \(r.end)  12:00"),.answer("测试成功"))
        XCTAssertNil(r.parse("前缀\(r.token) 测试成功 \(r.end)"))
        XCTAssertNil(r.parse("\(r.token) 测试成功 \(r.end)尾部"))
        XCTAssertNil(r.parse("\(r.end) 顺序错误 \(r.token)"))
        XCTAssertNil(r.parse("LK0000A\n外部消息\nLK0000Z"))
        XCTAssertNil(r.parse("\(r.token)\n不完整"))
        XCTAssertNil(r.parse("\(r.token)\n\(r.end)"))
        XCTAssertNil(r.parse("\(r.token)\n正文\n\(r.questionToken)\n\(r.end)"))
        XCTAssertEqual(r.parse("助手\r\n\(r.token)\r\n 第一行 \n第二行\n\(r.end)\n12:00"),.answer("第一行\n第二行"))
        XCTAssertEqual(r.parse("\(r.questionToken)\n哪个城市？\n\(r.end)"),.question("哪个城市？"))
    }
    func testPrimaryBotURLDoesNotAllowQueryInjection() throws {
        let r = DesktopRequest(task:"t",text:"中文🦘 +&id=other?x=#42%\nhttps://local.invalid/")
        let url = try XCTUnwrap(r.deepLink)
        XCTAssertEqual(url.scheme,"grokbot")
        XCTAssertEqual(url.host,"app")
        XCTAssertEqual(url.path,"/v1/prompt")
        XCTAssertEqual(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,[URLQueryItem(name:"text",value:r.linkText)])
        XCTAssertNil(url.fragment)
        let long = String(repeating:"🦘",count:500)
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
    @MainActor func testOnlyMatchingQuestionCanContinueTheSameTask() async throws {
        let local = LocalDesktop()
        var question = "", answer = "", resolved = "", started = 0
        local.next = { r in DesktopUpdate(messages:["\(r.questionToken)\n哪个城市？\n\(r.end)"]) }
        let chat = DesktopChat(engine:.muse,transport:local,pollMS:5) { event in
            switch event {
            case .started: started += 1
            case .pending(let p): question = p.id
            case .resolved(let id): resolved = id
            case .done(let value): answer = value
            case .failed(let message): XCTFail(message)
            default: break
            }
        }
        defer { chat.close() }
        chat.start("查天气")
        try await waitUntil { !question.isEmpty }
        chat.answer(id:"wrong",value:"广州")
        chat.send("不应发送")
        XCTAssertEqual(local.requests.count,1)
        XCTAssertTrue(resolved.isEmpty)
        local.next = { r in DesktopUpdate(echoed:true,messages:[r.wire,"\(r.token)\n上海晴\n\(r.end)"]) }
        chat.answer(id:question,value:"上海")
        try await waitUntil { !answer.isEmpty }
        XCTAssertEqual(started,2)
        XCTAssertEqual(resolved,question)
        XCTAssertEqual(answer,"上海晴")
        XCTAssertEqual(local.requests.count,2)
        XCTAssertEqual(local.requests.first?.task,local.requests.last?.task)
        XCTAssertNotEqual(local.requests.first?.tag,local.requests.last?.tag)
        XCTAssertTrue(local.requests.last?.wire.contains("上海") == true)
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
        local.next = { r in DesktopUpdate(messages:["\(r.token)\n迟到\n\(r.end)"]) }
        chat.send("迟到的消息")
        try await Task.sleep(for:.milliseconds(25))
        XCTAssertEqual(local.requests.count,1)
        XCTAssertEqual(started,1)
        XCTAssertEqual(stopped,1)
        XCTAssertEqual(finished,0)
    }
}
