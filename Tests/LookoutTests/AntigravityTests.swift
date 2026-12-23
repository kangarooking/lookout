import XCTest
@testable import Lookout

@MainActor private final class ACPProbe: RPCLink {
    var onMessage: ((Object) -> Void)?
    var onExit: ((String) -> Void)?
    var arguments = [String]()
    var events = [AgentEvent]()
    var frames = [Object]()
    var closed = false
    lazy var session = AntigravitySession(link: self, directory: "/tmp/site") { [weak self] event in
        self?.events.append(event)
    }
    func launch(_ arguments: [String]) throws { self.arguments = arguments }
    func send(_ message: Object) {
        XCTAssertTrue(JSONSerialization.isValidJSONObject(message))
        XCTAssertEqual(message["jsonrpc"] as? String, "2.0")
        frames.append(message)
    }
    func close() { closed = true }
    var last: Object { frames.last ?? [:] }
    var method: String? { last["method"] as? String }
    var params: Object { last["params"] as? Object ?? [:] }
    var result: Object { last["result"] as? Object ?? [:] }
    var outcome: Object { result["outcome"] as? Object ?? [:] }
    var pending: [Pending] { events.compactMap { if case .pending(let value) = $0 { return value }; return nil } }
    var done: [String] { events.compactMap { if case .done(let value) = $0 { return value }; return nil } }
    var failures: [String] { events.compactMap { if case .failed(let value) = $0 { return value }; return nil } }

    func response(_ id: Int, _ result: Object) { onMessage?(["id": id, "result": result]) }
    func begin(_ extra: Object = [:]) {
        session.start("检查项目")
        response(1, ["protocolVersion": 1])
        response(2, extra.merging(["sessionId": "abc"]) { _, new in new })
    }
    func update(_ update: Object, session: String = "abc") {
        onMessage?(["method": "session/update", "params": ["sessionId": session, "update": update] as Object])
    }
    func permission(_ id: Any, _ tool: Object, once: Bool = true, session: String = "abc") {
        var choices = [["kind": "allow_always", "optionId": "never"], ["kind": "reject_once", "optionId": "no"]]
        if once { choices.append(["kind": "allow_once", "optionId": "single"]) }
        let params: Object = ["sessionId": session, "toolCall": tool, "options": choices]
        onMessage?(["method": "session/request_permission", "id": id, "params": params])
    }
    func question(_ props: Object, message: String = "选择输出格式", mode: String = "form") {
        let schema: Object = ["type": "object", "required": Array(props.keys), "properties": props]
        let params: Object = ["sessionId": "abc", "mode": mode, "message": message, "requestedSchema": schema]
        onMessage?(["method": "elicitation/create", "id": 51, "params": params])
    }
}

final class AntigravityTests: XCTestCase {
    @MainActor func testHandshakeAndDefaultPermissionsBeforePrompt() async throws {
        let p = ACPProbe()
        p.session.start("写测试")
        XCTAssertEqual(p.arguments, ["acp", "--process-per-session"])
        XCTAssertEqual(p.method, "initialize")
        XCTAssertEqual(p.params["protocolVersion"] as? Int, 1)
        p.session.send("不要发布")
        p.response(1, ["protocolVersion": 1])
        XCTAssertEqual(p.method, "session/new")
        XCTAssertEqual(p.params["cwd"] as? String, "/tmp/site")
        XCTAssertEqual((p.params["mcpServers"] as? [Object])?.count, 0)
        p.response(2, ["sessionId": "abc", "modes": ["currentModeId": "auto"]])
        XCTAssertEqual(p.method, "session/set_mode")
        XCTAssertEqual(p.params["modeId"] as? String, "default")
        p.response(3, [:])
        XCTAssertEqual(p.method, "session/prompt")
        XCTAssertEqual((p.params["prompt"] as? [Object])?.first?["text"] as? String, "写测试\n不要发布")
        XCTAssertEqual(p.params["sessionId"] as? String, "abc")
    }

    @MainActor func testSteeringAndProgressStayInOneTurn() async {
        let p = ACPProbe()
        p.begin()
        p.update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "private"]])
        p.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "other"]], session: "xyz")
        p.update(["sessionUpdate": "tool_call", "toolCallId": "read", "kind": "read", "title": "Read",
                  "locations": [["path": "input"]], "status": "completed"])
        p.update(["sessionUpdate": "tool_call", "toolCallId": "edit", "kind": "edit", "title": "Edit",
                  "locations": [["path": "index.html"]]])
        p.session.send("只改标题")
        XCTAssertEqual(p.method, "session/prompt")
        XCTAssertEqual(p.params["sessionId"] as? String, "abc")
        p.response(4, ["stopReason": "end_turn"])
        XCTAssertTrue(p.done.isEmpty)
        p.update(["sessionUpdate": "tool_call_update", "toolCallId": "edit", "status": "completed",
                  "content": [["type": "diff", "path": "index.html"]]])
        p.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "已改"]])
        p.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "标题"]])
        p.response(3, ["stopReason": "end_turn"])
        let files = p.events.compactMap { if case .file(let value) = $0 { return value }; return nil }
        XCTAssertEqual(files, ["index.html"])
        XCTAssertEqual(p.done, ["已改标题"])
        p.session.send("下一步")
        p.response(5, ["stopReason": "max_tokens"])
        XCTAssertEqual(p.failures.count, 1)
        XCTAssertEqual(p.done.count, 1)
    }

    @MainActor func testPermissionsScopedAndSingleUse() async throws {
        let p = ACPProbe()
        p.begin()
        p.permission(4, [:], once: false)
        XCTAssertEqual(p.outcome["outcome"] as? String, "cancelled")
        p.permission("4", [:], session: "wrong")
        XCTAssertTrue(p.pending.isEmpty)
        p.update(["sessionUpdate": "tool_call", "toolCallId": "one", "kind": "execute", "name": "run_command",
                  "rawInput": ["Cwd": "/tmp/site", "CommandLine": "/bin/pwd"]])
        p.permission("4", ["toolCallId": "one"])
        p.permission("4", ["toolCallId": "one"]) // duplicate delivery
        p.permission(4, ["toolCallId": "two", "kind": "execute", "name": "run_command",
                         "rawInput": ["Cwd": "/tmp/site", "CommandLine": "/bin/pwd; echo other"]])
        XCTAssertEqual(p.pending.map(\.voiceSafe), [true, false])
        let allow = try XCTUnwrap(p.pending.first)
        XCTAssertTrue(allow.detail.hasPrefix("显示本任务的目录路径"))
        let deny = try XCTUnwrap(p.pending.last)
        let count = p.frames.count
        p.session.answer(id: allow.id, value: "yes")
        XCTAssertEqual(p.frames.count, count)
        p.session.answer(id: deny.id, value: "deny")
        XCTAssertEqual(p.outcome["optionId"] as? String, "no")
        XCTAssertEqual(p.last["id"] as? Int, 4)
        p.session.answer(id: allow.id, value: "allow")
        XCTAssertEqual(p.last["id"] as? String, "4")
        XCTAssertEqual(p.outcome["optionId"] as? String, "single")
        p.session.answer(id: allow.id, value: "allow")
        XCTAssertEqual(p.frames.count, count + 2)
    }

    @MainActor func testFailedSteeringIsNotReportedAsFullSuccess() async {
        let p = ACPProbe()
        p.begin()
        p.session.send("换成黑色")
        p.onMessage?(["id": 4, "error": ["code": -32602, "message": "steering failed"] as Object])
        XCTAssertTrue(p.failures.isEmpty)
        p.response(3, ["stopReason": "end_turn"])
        XCTAssertEqual(p.failures.count, 1)
        XCTAssertTrue(p.done.isEmpty)
    }

    @MainActor func testFormAcrossMultipleQuestions() async throws {
        let p = ACPProbe()
        p.begin()
        p.question(["format": ["type": "string", "oneOf": [["title": "网页", "const": "html"]]] as Object,
                    "title": ["type": "string"]])
        let first = try XCTUnwrap(p.pending.first)
        p.session.answer(id: first.id, value: "不存在")
        let retry = try XCTUnwrap(p.pending.last)
        XCTAssertNotEqual(retry.id, first.id)
        p.session.answer(id: retry.id, value: "网页")
        let second = try XCTUnwrap(p.pending.last)
        XCTAssertNotEqual(first.id, second.id)
        p.session.answer(id: first.id, value: "重复回答")
        XCTAssertTrue(p.result.isEmpty)
        p.session.answer(id: second.id, value: "演示")
        XCTAssertEqual(p.last["id"] as? Int, 51)
        XCTAssertEqual(p.result["action"] as? String, "accept")
        XCTAssertEqual(p.result["content"] as? [String: String], ["format": "html", "title": "演示"])
    }

    @MainActor func testNoURLOrSecretsAndExplicitDecline() async throws {
        let p = ACPProbe()
        p.begin()
        p.question(["password": ["type": "string"]])
        XCTAssertEqual(p.result["action"] as? String, "cancel")
        p.question([:], mode: "url")
        XCTAssertEqual((p.last["error"] as? Object)?["code"] as? Int, -32602)
        XCTAssertTrue(p.pending.isEmpty)
        p.question(["choice": ["type": "boolean"]])
        p.session.answer(id: try XCTUnwrap(p.pending.first).id, value: "拒绝回答")
        XCTAssertEqual(p.result["action"] as? String, "decline")
    }

    @MainActor func testCancellationResolvesAllPendingAndRejectsLateReplies() async throws {
        let p = ACPProbe()
        p.begin()
        p.permission(102, ["title": "请求"])
        p.question(["style": ["type": "string"]])
        let count = p.frames.count
        p.session.interrupt()
        let sent = Array(p.frames.dropFirst(count))
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.first?["method"] as? String, "session/cancel")
        XCTAssertNil(sent.first?["id"])
        let results = sent.compactMap { $0["result"] as? Object }
        XCTAssertTrue(results.contains { ($0["outcome"] as? Object)?["outcome"] as? String == "cancelled" })
        XCTAssertTrue(results.contains { $0["action"] as? String == "cancel" })
        p.response(3, ["stopReason": "cancelled"])
        XCTAssertTrue(p.events.contains { if case .stopped = $0 { return true }; return false })
        p.session.answer(id: try XCTUnwrap(p.pending.first).id, value: "allow")
        XCTAssertEqual(p.frames.count, count + 3)
        XCTAssertTrue(p.done.isEmpty)
        p.session.close()
        XCTAssertTrue(p.closed)
    }

    @MainActor func testAuthenticationFailureEndsWithoutCallingModel() async {
        let p = ACPProbe()
        p.session.start("检查")
        p.response(1, ["protocolVersion": 1])
        p.onMessage?(["id": 2, "error": ["code": -32000, "message": "Authentication required"] as Object])
        XCTAssertTrue(p.closed)
        XCTAssertEqual(p.method, "session/new")
        XCTAssertTrue(p.failures.first?.contains("登录") == true)
    }
}
