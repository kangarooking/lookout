import Foundation
import XCTest
@testable import Lookout

/// Test the actual newline-JSON interface, with no process, account or network.
@MainActor private final class ClaudeTestLink: RPCLink {
    var onMessage: ((Object) -> Void)?
    var onExit: ((String) -> Void)?
    var arguments = [String]()
    var sent = [Object]()
    var events = [AgentEvent]()
    var closed = false
    var pending: [Pending] { events.compactMap { if case .pending(let p) = $0 { return p }; return nil } }
    var resolved: [String] { events.compactMap { if case .resolved(let id) = $0 { return id }; return nil } }
    var done: [String] { events.compactMap { if case .done(let text) = $0 { return text }; return nil } }
    var failures: [String] { events.compactMap { if case .failed(let text) = $0 { return text }; return nil } }
    var files: [String] { events.compactMap { if case .file(let path) = $0 { return path }; return nil } }
    var deltas: String { events.compactMap { if case .delta(let text) = $0 { return text }; return nil }.joined() }
    var response: Object { sent.last?["response"] as? Object ?? [:] }
    var decision: Object { response["response"] as? Object ?? [:] }

    func launch(_ arguments: [String]) throws { self.arguments = arguments }
    func send(_ message: Object) {
        XCTAssertTrue(JSONSerialization.isValidJSONObject(message))
        sent.append(message)
    }
    func close() { closed = true }

    func receive(_ frame: Object) {
        let bytes = try! JSONSerialization.data(withJSONObject: frame)
        onMessage?(try! JSONSerialization.jsonObject(with: bytes) as! Object)
    }
    func start(handshake: Bool = true) -> ClaudeSession {
        let session = ClaudeSession(link: self, directory: "/fixture") { [weak self] in self?.events.append($0) }
        session.start("生成清单")
        if handshake {
            confirm()
            receive(["type": "system", "subtype": "init", "session_id": "A", "permissionMode": "default"])
        }
        return session
    }
    func confirm(_ payload: Object = [:]) {
        receive(["type": "control_response", "response": ["request_id": sent.last?["request_id"] ?? "",
                                                            "subtype": "success", "response": payload] as Object])
    }
    func request(_ id: String, _ name: String, _ input: Object) {
        receive(["type": "control_request", "request_id": id,
                 "request": ["subtype": "can_use_tool", "tool_name": name, "input": input, "tool_use_id": id + "-tool",
                             "permission_suggestions": [["type": "setMode", "mode": "acceptEdits"]]] as Object])
    }
    func blocks(_ content: [Object], role: String = "assistant") {
        receive(["type": role, "session_id": "A", "message": ["content": content]])
    }
    func stream(_ event: Object) { receive(["type": "stream_event", "event": event, "parent_tool_use_id": NSNull()]) }
    func finish(_ result: String, _ fields: Object = [:]) {
        let frame: Object = ["type": "result", "session_id": "A", "subtype": "success", "is_error": false,
                             "api_error_status": NSNull(), "result": result]
        receive(frame.merging(fields) { _, new in new })
    }
}

final class ClaudeSessionTests: XCTestCase {
    @MainActor func testDuplexHandshakeAndMergedCorrections() async throws {
        let link = ClaudeTestLink(), session = link.start(handshake: false)
        defer { session.close() }
        XCTAssertEqual(link.arguments, ["-p", "--verbose", "--input-format", "stream-json",
                                         "--output-format", "stream-json", "--include-partial-messages",
                                         "--permission-mode", "manual", "--permission-prompts", "host",
                                         "--permission-prompt-tool", "stdio", "--replay-user-messages"])
        XCTAssertEqual((link.sent.first?["request"] as? Object)?["subtype"] as? String, "initialize")
        session.send("仅两条")
        XCTAssertEqual(link.sent.count, 1)
        link.confirm()
        XCTAssertEqual((link.sent.last?["message"] as? Object)?["content"] as? String, "生成清单\n仅两条")
        XCTAssertEqual(link.sent.last?["client_composed"] as? Bool, true)
        let a = try XCTUnwrap(link.sent.last?["uuid"] as? String)
        link.receive(["type": "system", "subtype": "init", "session_id": "A", "permissionMode": "default"])
        session.send("改成三条")
        let b = try XCTUnwrap(link.sent.last?["uuid"] as? String)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(link.sent.last?["session_id"] as? String, "A")
        link.finish("其他会话", ["session_id": "B"])
        XCTAssertTrue(link.done.isEmpty)
        link.finish("三条", ["user_message_uuids": [a, b], "uuid": "result-1"])
        session.send("再加一条")
        link.finish("重复", ["uuid": "result-1"])
        XCTAssertEqual(link.done, ["三条"])
        link.finish("四条")
        XCTAssertEqual(link.done, ["三条", "四条"])
        XCTAssertEqual(link.sent.count, 4)
    }

    @MainActor func testSeparateFollowupOnEitherSideOfCompletion() async throws {
        for legacy in [false, true] {
            let link = ClaudeTestLink(), session = link.start()
            defer { session.close() }
            let a = try XCTUnwrap(link.sent.last?["uuid"] as? String)
            session.send("补充")
            let b = try XCTUnwrap(link.sent.last?["uuid"] as? String)
            link.finish("原回复", legacy ? ["queued_turn_count": 1] : ["user_message_uuid": a])
            XCTAssertTrue(link.done.isEmpty)
            link.receive(["type": "user", "isReplay": true, "uuid": b])
            link.finish("新回复", legacy ? ["queued_turn_count": 0] : ["user_message_uuid": b])
            XCTAssertEqual(link.done, ["新回复"])
            XCTAssertEqual(link.sent.count, 3)
        }
    }

    @MainActor func testLegacyResultRacingUnreadFollowupKeepsApprovalOpen() async throws {
        for fields: Object in [[:], ["queued_turn_count": 0]] {
            let link = ClaudeTestLink(), session = link.start()
            defer { session.close() }
            session.send("接着写测试")
            let followup = try XCTUnwrap(link.sent.last?["uuid"] as? String)
            link.finish("第一轮", fields)
            XCTAssertTrue(link.done.isEmpty)
            link.receive(["type": "user", "uuid": followup, "isReplay": true])
            link.request("followup-tool", "Bash", ["command": "pwd"])
            let ticket = try XCTUnwrap(link.pending.first)
            session.answer(id: ticket.id, value: "deny")
            link.finish("第二轮", fields)
            XCTAssertEqual(link.done, ["第二轮"])
        }
    }

    @MainActor func testLegacyMergedAcknowledgedPromptFinishesOnlyOnce() async throws {
        let link = ClaudeTestLink(), session = link.start()
        defer { session.close() }
        session.send("补充")
        let followup = try XCTUnwrap(link.sent.last?["uuid"] as? String)
        link.receive(["type": "user", "uuid": followup, "isReplay": true])
        link.finish("合并回复", ["queued_turn_count": 0])
        XCTAssertEqual(link.done, ["合并回复"])
    }

    @MainActor func testPartialMessageAndSnapshotAreNotSpokenTwice() async {
        let link = ClaudeTestLink(), session = link.start()
        defer { session.close() }
        link.stream(["type": "content_block_start", "content_block": ["type": "thinking"]])
        link.stream(["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "private"]])
        link.stream(["type": "content_block_start", "content_block": ["type": "text", "text": ""]])
        link.stream(["type": "content_block_delta", "delta": ["type": "text_delta", "text": "已"]])
        link.stream(["type": "content_block_delta", "delta": ["type": "text_delta", "text": "处理"]])
        link.blocks([["type": "text", "text": "已处理。"]])
        link.blocks([["type": "text", "text": "已处理。"]])
        link.receive(["type": "assistant", "parent_tool_use_id": "sub",
                      "message": ["content": [["type": "text", "text": "内部子任务"]]]])
        link.finish("已处理。")
        XCTAssertEqual(link.deltas, "已处理。")
        XCTAssertEqual(link.done, ["已处理。"])
    }

    @MainActor func testReportCompletedEditsOnly() async {
        let link = ClaudeTestLink(), session = link.start()
        defer { session.close() }
        for (id, name, path, error) in [("1","Read","secret.txt",false), ("2","Write","index.html",false),
                                        ("3","Edit","index.html",false), ("4","Write","failed.txt",true)] {
            link.stream(["type": "content_block_start", "content_block": ["type": "tool_use", "name": name, "id": id]])
            link.blocks([["type": "tool_use", "name": name, "id": id, "input": ["file_path": path]]])
            if id == "2" { XCTAssertTrue(link.files.isEmpty) }
            link.blocks([["type": "tool_result", "tool_use_id": id, "is_error": error]], role: "user")
        }
        link.finish("已写入")
        XCTAssertEqual(link.files, ["index.html"])
    }

    @MainActor func testOneTimeApprovalAndCancellationCannotBeReplayed() async throws {
        let link = ClaudeTestLink(), session = link.start()
        defer { session.close() }
        let input = ["command": "touch receipt.txt"]
        link.request("a", "Bash", input)
        link.request("a", "Bash", input)
        link.request("b", "Write", ["file_path": "/fixture/index.html", "content": "abc"])
        XCTAssertEqual(link.pending.count, 2)
        let a = try XCTUnwrap(link.pending.first), b = try XCTUnwrap(link.pending.last)
        XCTAssertFalse(a.voiceSafe)
        XCTAssertTrue(a.detail.contains("touch receipt.txt"))
        let count = link.sent.count
        session.answer(id: a.id, value: "always")
        XCTAssertEqual(link.sent.count, count)
        session.answer(id: a.id, value: "allow")
        XCTAssertEqual(link.response["request_id"] as? String, "a")
        XCTAssertEqual(link.decision["behavior"] as? String, "allow")
        XCTAssertEqual(link.decision["updatedInput"] as? [String:String], input)
        XCTAssertNil(link.decision["updatedPermissions"])
        link.receive(["type": "control_cancel_request", "request_id": "b"])
        link.blocks([["type": "tool_result", "tool_use_id": "b-tool"]], role: "user")
        XCTAssertTrue(link.files.isEmpty)
        session.answer(id: a.id, value: "allow")
        session.answer(id: b.id, value: "allow")
        XCTAssertEqual(link.sent.count, count + 1)
        XCTAssertEqual(link.resolved, [a.id, b.id])
        link.request("c", "Bash", input)
        session.answer(id: try XCTUnwrap(link.pending.last).id, value: "deny")
        XCTAssertEqual(link.decision["behavior"] as? String, "deny")
        XCTAssertNil(link.decision["updatedInput"])
        link.request("d", "Write", ["file_path": "approved.txt", "content": "abc"])
        session.answer(id: try XCTUnwrap(link.pending.last).id, value: "allow")
        XCTAssertTrue(link.files.isEmpty)
        link.blocks([["type": "tool_result", "tool_use_id": "d-tool"]], role: "user")
        XCTAssertEqual(link.files, ["approved.txt"])
    }

    @MainActor func testQuestionsAreGroupedByTextAndSecretPromptsAreDeclined() async throws {
        let link = ClaudeTestLink(), session = link.start()
        defer { session.close() }
        let fields: [Object] = [
            ["question": "风格？", "options": [["label": "简洁"], ["label": "复古"]]],
            ["question": "标题？", "options": []]
        ]
        link.request("q", "AskUserQuestion", ["questions": fields, "answers": ["风格？": "未知"]])
        XCTAssertEqual(link.pending.map(\.title), ["风格？", "标题？"])
        let style = try XCTUnwrap(link.pending.first), title = try XCTUnwrap(link.pending.last)
        XCTAssertEqual(style.kind, .question)
        XCTAssertEqual(style.options, ["简洁", "复古"])
        let n = link.sent.count
        session.answer(id: title.id, value: "明天")
        XCTAssertEqual(link.sent.count, n)
        session.answer(id: style.id, value: "复古")
        let updated = try XCTUnwrap(link.decision["updatedInput"] as? Object)
        XCTAssertEqual((updated["questions"] as? [Object])?.count, 2)
        XCTAssertEqual(updated["answers"] as? [String: String], ["标题？": "明天", "风格？": "复古"])
        link.request("hidden", "AskUserQuestion", ["questions": [["question": "请提供密码"]]])
        XCTAssertEqual(link.pending.count, 2)
        XCTAssertEqual(link.decision["behavior"] as? String, "deny")
    }

    @MainActor func testInterruptWithdrawsTicketsAndClosesQueuedWork() async throws {
        let link = ClaudeTestLink(), session = link.start()
        session.send("补充")
        link.request("a", "Bash", ["command": "pwd"])
        let prompt = try XCTUnwrap(link.pending.first)
        session.interrupt()
        XCTAssertEqual((link.sent.last?["request"] as? Object)?["subtype"] as? String, "interrupt")
        XCTAssertEqual(link.resolved, [prompt.id])
        let count = link.sent.count
        session.answer(id: prompt.id, value: "allow")
        link.confirm()
        link.finish("过期")
        session.send("已关闭")
        XCTAssertEqual(link.sent.count, count)
        XCTAssertTrue(link.closed)
        XCTAssertTrue(link.events.contains { if case .stopped = $0 { return true }; return false })
        XCTAssertTrue(link.done.isEmpty)
        let early = ClaudeTestLink(), connecting = early.start(handshake: false)
        connecting.interrupt()
        early.confirm()
        XCTAssertEqual(early.sent.count, 1)
        XCTAssertTrue(early.closed)
    }

    @MainActor func testLoginAndAPIErrorsAreNotReportedAsSuccess() async {
        for body: Object in [["is_error": true], ["api_error_status": 401], [:]] {
            let link = ClaudeTestLink(), session = link.start()
            defer { session.close() }
            if body.isEmpty { link.receive(["type": "assistant", "error": "authentication_error", "is_api_error_message": true]) }
            link.finish("Not logged in · Please run /login", body)
            XCTAssertTrue(link.done.isEmpty)
            XCTAssertTrue(link.closed)
            XCTAssertTrue(link.failures.first?.contains("claude auth login") == true)
        }
        let link = ClaudeTestLink(), session = link.start(handshake: false)
        defer { session.close() }
        link.confirm(["permissionMode": "acceptEdits"])
        XCTAssertTrue(link.closed)
        XCTAssertEqual(link.sent.count, 1)
    }
}
