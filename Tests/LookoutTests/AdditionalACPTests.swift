import XCTest
@testable import Lookout

/// Protocol replay only. No engine, credentials, network, workspace or microphone.
@MainActor private final class AdditionalACPProbe: RPCLink {
    var onMessage: ((Object) -> Void)?
    var onExit: ((String) -> Void)?
    var arguments = [String]()
    var frames = [Object]()
    var events = [AgentEvent]()
    var closed = false
    let engine: Engine
    init(_ engine: Engine) { self.engine = engine }
    lazy var session = AntigravitySession(link: self, directory: "/tmp/site", engine: engine) { [weak self] event in
        self?.events.append(event)
    }
    func launch(_ arguments: [String]) throws { self.arguments = arguments }
    func send(_ message: Object) {
        XCTAssertEqual(message["jsonrpc"] as? String, "2.0")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(message))
        frames.append(message)
    }
    func close() { closed = true }

    var last: Object { frames.last ?? [:] }
    var method: String? { last["method"] as? String }
    var params: Object { last["params"] as? Object ?? [:] }
    var result: Object { last["result"] as? Object ?? [:] }
    var outcome: Object { result["outcome"] as? Object ?? [:] }
    var prompts: [String] {
        frames.filter { $0["method"] as? String == "session/prompt" }.compactMap {
            (($0["params"] as? Object)?["prompt"] as? [Object])?.first?["text"] as? String
        }
    }
    var pending: [Pending] { events.compactMap { if case .pending(let v) = $0 { return v }; return nil } }
    var done: [String] { events.compactMap { if case .done(let v) = $0 { return v }; return nil } }
    var failures: [String] { events.compactMap { if case .failed(let v) = $0 { return v }; return nil } }
    var progress: [String] { events.compactMap { if case .progress(let v) = $0 { return v }; return nil } }
    func response(_ id: Int, _ result: Object) { onMessage?(["id": id, "result": result]) }
    func start(_ mode: String? = nil) {
        session.start("检查")
        XCTAssertEqual(arguments, ["acp"])
        XCTAssertEqual(method, "initialize")
        XCTAssertEqual((params["clientInfo"] as? Object)?["version"] as? String, Engine.version)
        let methods = [["id": engine == .cursor ? "cursor_login" : "opencode-login"]]
        response(1, ["protocolVersion": 1, "authMethods": methods])
        if engine == .cursor {
            XCTAssertEqual(method, "authenticate")
            XCTAssertEqual(params as? [String: String], ["methodId": "cursor_login"])
            response(2, [:])
        }
        XCTAssertEqual(method, "session/new")
        XCTAssertEqual(params["cwd"] as? String, "/tmp/site")
        XCTAssertEqual((params["mcpServers"] as? [Object])?.count, 0)
        if engine == .cursor {
            response(3, ["sessionId": "sid", "modes": ["currentModeId": mode ?? "agent"]])
        } else {
            response(2, ["sessionId": "sid", "configOptions": [["id": "mode", "currentValue": mode ?? "build"]]])
        }
    }
    func update(_ payload: Object) {
        onMessage?(["method": "session/update", "params": ["sessionId": "sid", "update": payload] as Object])
    }
    func message(_ text: String) { update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]) }
    func permission(_ id: Any, _ options: [Object], _ tool: Object = ["toolCallId": "tool", "title": "运行命令"]) {
        let params: Object = ["sessionId": "sid", "options": options, "toolCall": tool]
        onMessage?(["id": id, "method": "session/request_permission", "params": params])
    }
}

final class AdditionalACPTests: XCTestCase {
    @MainActor func testFollowupsAreSerialAndCompletionWaitsForLastReply() async {
        for engine in [Engine.opencode, .cursor] {
            let p = AdditionalACPProbe(engine)
            p.start(engine == .cursor ? "ask" : "plan")
            let first = engine == .cursor ? 4 : 3
            XCTAssertEqual(p.method, "session/prompt")
            p.session.send("补充一")
            p.session.send("补充二")
            XCTAssertEqual(p.prompts, ["检查"])
            p.message("首轮")
            p.response(first, ["stopReason": "end_turn"])
            XCTAssertEqual(p.prompts, ["检查", "补充一"])
            p.response(first + 1, ["stopReason": "end_turn"])
            XCTAssertEqual(p.prompts, ["检查", "补充一", "补充二"])
            XCTAssertEqual(p.params["sessionId"] as? String, "sid")
            XCTAssertTrue(p.done.isEmpty)
            p.message("最终")
            p.response(first + 2, ["stopReason": "end_turn"])
            XCTAssertEqual(p.done, ["最终"])
            XCTAssertTrue(p.failures.isEmpty)
        }
    }

    @MainActor func testAuthFailuresDoNotPromptOrStartBrowserLogin() async {
        let cursor = AdditionalACPProbe(.cursor)
        cursor.session.start("检查")
        cursor.response(1, ["protocolVersion": 1, "authMethods": [["id": "cursor_login"]]])
        cursor.onMessage?(["id": 2, "error": ["code": -32000, "message": "Authentication required"] as Object])
        XCTAssertTrue(cursor.closed)
        XCTAssertEqual(cursor.method, "authenticate")
        XCTAssertTrue(cursor.failures.first?.contains("复制登录命令") == true)

        let open = AdditionalACPProbe(.opencode)
        open.start()
        open.session.send("排队")
        open.onMessage?(["id": 3, "error": ["code": -32603, "data": ["status": 401]] as Object])
        XCTAssertEqual(open.prompts, ["检查"])
        XCTAssertTrue(open.closed)
        XCTAssertTrue(open.failures.first?.contains("复制登录命令") == true)
    }

    @MainActor func testStaleCursorLoginIsNotSuccessfulCompletion() async {
        let p = AdditionalACPProbe(.cursor)
        p.start()
        p.message("Please sign ")
        p.message("in to continue\n")
        p.response(4, ["stopReason": "end_turn"])
        XCTAssertTrue(p.done.isEmpty)
        XCTAssertTrue(p.closed)
        XCTAssertTrue(p.failures.first?.contains("登录") == true)
    }

    @MainActor func testUnsafeModesNeverStartWork() async {
        for engine in [Engine.opencode, .cursor] {
            let p = AdditionalACPProbe(engine)
            p.start("auto-approve")
            XCTAssertTrue(p.closed)
            XCTAssertTrue(p.prompts.isEmpty)
            XCTAssertTrue(p.failures.first?.contains(engine.name) == true)
        }
        let p = AdditionalACPProbe(.cursor)
        p.start()
        p.response(4, ["stopReason": "end_turn"])
        p.update(["sessionUpdate": "current_mode_update", "currentModeId": "yolo"])
        p.session.send("追问")
        XCTAssertTrue(p.closed)
        XCTAssertEqual(p.prompts, ["检查"])
    }

    @MainActor func testOneTimePermissionsAreExplicitAndLocalOnly() async throws {
        for engine in [Engine.opencode, .cursor] {
            let p = AdditionalACPProbe(engine)
            p.start()
            let yes = engine == .opencode ? "once" : "allow-once"
            let no = engine == .opencode ? "reject" : "reject-once"
            let options = [["optionId": "always", "kind": "allow_always"],
                           ["optionId": yes, "kind": "allow_once"], ["optionId": no, "kind": "reject_once"]]
            let count = p.frames.count
            p.permission("one", options, ["toolCallId": "command", "kind": "execute", "name": "run_command",
                                          "rawInput": ["Cwd": "/tmp/site", "CommandLine": "/bin/pwd"]])
            let pending = try XCTUnwrap(p.pending.last)
            XCTAssertFalse(pending.voiceSafe)
            XCTAssertTrue(pending.title.contains(engine.name))
            XCTAssertTrue(pending.detail.contains("/bin/pwd"))
            XCTAssertEqual(count, p.frames.count)
            p.session.answer(id: pending.id, value: "allow")
            XCTAssertEqual(p.outcome["optionId"] as? String, yes)
            p.permission("two", options)
            p.session.answer(id: try XCTUnwrap(p.pending.last?.id), value: "deny")
            XCTAssertEqual(p.outcome["optionId"] as? String, no)
            p.permission("three", options + [["optionId": yes, "kind": "allow_always"]])
            XCTAssertEqual(p.outcome["outcome"] as? String, "cancelled")
            XCTAssertEqual(p.pending.count, 2)
        }
    }

    @MainActor func testOpenCodeDiffAndBackgroundUpdates() async throws {
        let p = AdditionalACPProbe(.opencode)
        p.start()
        p.update(["sessionUpdate": "session_info_update", "_meta": ["opencode/retry": ["attempt": 2]]])
        XCTAssertTrue(p.progress.last?.contains("第 2 次重试") == true)
        p.update(["sessionUpdate": "agent_message_chunk", "_meta": ["opencode/child-session": ["id": "child"]],
                  "content": ["type": "text", "text": "子任务内部消息"]])
        p.permission("change", [["kind": "allow_once", "optionId": "once"]],
                     ["kind": "edit", "toolCallId": "update", "content": [
                        ["type": "diff", "path": "page.html", "oldText": "旧", "newText": "新"]]])
        let ticket = try XCTUnwrap(p.pending.last)
        XCTAssertTrue(["page.html", "旧", "新"].allSatisfy(ticket.detail.contains))
        XCTAssertFalse(p.events.contains { if case .file = $0 { return true }; return false })
        p.session.answer(id: ticket.id, value: "allow")
        p.update(["sessionUpdate": "tool_call_update", "toolCallId": "update", "status": "completed"])
        XCTAssertTrue(p.events.contains { if case .file("page.html") = $0 { return true }; return false })
        p.message("已更新")
        p.response(3, ["stopReason": "end_turn"])
        XCTAssertEqual(p.done, ["已更新"])
    }

    @MainActor func testOpenCodeForm() async throws {
        let p = AdditionalACPProbe(.opencode)
        p.start()
        let spec: Object = ["type": "string", "oneOf": [["const": "bun", "title": "Bun"]]]
        let schema: Object = ["type": "object", "properties": ["pm": spec], "required": ["pm"]]
        let params: Object = ["sessionId": "sid", "mode": "form", "message": "选择包管理器", "requestedSchema": schema]
        p.onMessage?(["method": "elicitation/create", "id": "ask", "params": params])
        p.session.answer(id: try XCTUnwrap(p.pending.last?.id), value: "Bun")
        XCTAssertEqual(p.result["content"] as? [String: String], ["pm": "bun"])
    }

    @MainActor func testRequestRetractionAndPromptCancellationDiscardLateResponsesAndQueue() async throws {
        let p = AdditionalACPProbe(.opencode)
        p.start()
        p.session.send("排队")
        let choices = [["optionId": "once", "kind": "allow_once"]]
        p.permission(12, choices)
        let id = try XCTUnwrap(p.pending.last?.id)
        p.onMessage?(["method": "$/cancel_request", "params": ["requestId": 12]])
        XCTAssertEqual(p.outcome["outcome"] as? String, "cancelled")
        XCTAssertTrue(p.events.contains { if case .resolved(id) = $0 { return true }; return false })
        p.session.answer(id: id, value: "allow")
        XCTAssertEqual(p.outcome["outcome"] as? String, "cancelled")
        p.session.interrupt()
        XCTAssertEqual(p.method, "session/cancel")
        XCTAssertNil(p.last["id"])
        p.permission("late", choices)
        XCTAssertEqual(p.outcome["outcome"] as? String, "cancelled")
        p.onMessage?(["id": 3, "error": ["code": -32800, "message": "Request cancelled"] as Object])
        XCTAssertTrue(p.events.contains { if case .stopped = $0 { return true }; return false })
        XCTAssertEqual(p.prompts, ["检查"])
        XCTAssertTrue(p.done.isEmpty)
        XCTAssertTrue(p.failures.isEmpty)
    }

    @MainActor func testCursorPlanIsNotAnAutomaticApproval() async throws {
        let p = AdditionalACPProbe(.cursor)
        p.start()
        let todos = [["id": "t", "status": "in_progress", "content": "更改标题"]]
        p.onMessage?(["method": "cursor/update_todos", "params": ["todos": todos]])
        XCTAssertEqual(p.progress.last, "更改标题")
        let params: Object = ["toolCallId": "plan", "plan": "更新首页", "todos": todos]
        p.onMessage?(["method": "cursor/create_plan", "id": 5, "params": params])
        let plan = try XCTUnwrap(p.pending.last)
        XCTAssertEqual(plan.kind, .permission)
        XCTAssertFalse(plan.voiceSafe)
        XCTAssertTrue(plan.detail.contains("更新首页"))
        XCTAssertTrue(plan.detail.contains("更改标题"))
        XCTAssertTrue(p.outcome.isEmpty)
        p.session.answer(id: plan.id, value: "deny")
        XCTAssertEqual(p.outcome["outcome"] as? String, "rejected")
        p.onMessage?(["method": "cursor/create_plan", "id": 6, "params": params])
        p.session.interrupt()
        XCTAssertEqual(p.outcome["outcome"] as? String, "cancelled")
    }

    @MainActor func testCursorQuestionsRequireExplicitSelectionsAndNoPartialAnswers() async throws {
        let p = AdditionalACPProbe(.cursor)
        p.start()
        let questions: [Object] = [
            ["id": "color", "prompt": "主题", "options": [["id": "A", "label": "蓝色"]]],
            ["id": "format", "prompt": "格式", "allowMultiple": true,
             "options": [["id": "B", "label": "网页"], ["id": "C", "label": "文档"]]]
        ]
        let params: Object = ["toolCallId": "options", "questions": questions]
        p.onMessage?(["method": "cursor/ask_question", "id": "q", "params": params])
        let first = try XCTUnwrap(p.pending.last)
        p.session.answer(id: first.id, value: "A")
        XCTAssertNotEqual(first.id, p.pending.last?.id)
        for label in ["蓝色", "网页", "文档", "确认选择"] {
            XCTAssertTrue(p.outcome.isEmpty)
            let next = try XCTUnwrap(p.pending.last)
            XCTAssertTrue(next.options.contains(label))
            p.session.answer(id: next.id, value: label)
        }
        XCTAssertEqual(p.outcome["outcome"] as? String, "answered")
        let answers = try XCTUnwrap(p.outcome["answers"] as? [Object])
        XCTAssertEqual(answers.compactMap { $0["questionId"] as? String }, ["color", "format"])
        XCTAssertEqual(answers.compactMap { $0["selectedOptionIds"] as? [String] }, [["A"], ["B", "C"]])
    }
}
