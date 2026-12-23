import Foundation
import XCTest
@testable import Lookout

/// Exercise the adapter through its public interface, without reading Codex
/// configuration, spawning a model or touching the real workspace.
@MainActor private final class CodexTestLink: RPCLink {
    var onMessage: ((Object) -> Void)?
    var onExit: ((String) -> Void)?
    var arguments: [String] = []
    var sent: [Object] = []
    var closed = false
    var events: [AgentEvent] = []
    var method: String? { sent.last?["method"] as? String }
    var params: Object { sent.last?["params"] as? Object ?? [:] }
    var result: Object { sent.last?["result"] as? Object ?? [:] }
    var prompts: [Pending] { events.compactMap { if case .pending(let p) = $0 { return p }; return nil } }
    var resolved: [String] { events.compactMap { if case .resolved(let p) = $0 { return p }; return nil } }
    var deltas: String { events.compactMap { if case .delta(let s) = $0 { return s }; return nil }.joined() }
    var done: [String] { events.compactMap { if case .done(let s) = $0 { return s }; return nil } }

    func launch(_ arguments: [String]) throws { self.arguments = arguments }
    func send(_ message: Object) {
        XCTAssertTrue(JSONSerialization.isValidJSONObject(message))
        sent.append(message)
    }
    func close() { closed = true }

    func connect(_ name: String = "project", sandbox: String = "workspaceWrite") -> CodexSession {
        let session = CodexSession(link: self, directory: "/fixture/" + name) { [weak self] in self?.events.append($0) }
        session.start("启动")
        XCTAssertEqual(arguments, ["app-server", "--stdio"])
        XCTAssertEqual(method, "initialize")
        resultFor(1, [:])
        XCTAssertEqual(sent[1]["method"] as? String, "initialized")
        XCTAssertEqual(method, "model/list")
        resultFor(2, ["data": [["model": "stale", "isDefault": false] as Object,
                               ["model": "available", "isDefault": true] as Object]])
        XCTAssertEqual(method, "thread/start")
        XCTAssertEqual(params["model"] as? String, "available")
        XCTAssertEqual(params["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual(params["approvalsReviewer"] as? String, "user")
        XCTAssertEqual(params["sandbox"] as? String, "workspace-write")
        XCTAssertEqual(params["cwd"] as? String, "/fixture/" + name)
        resultFor(3, ["thread": ["id": "thread"], "approvalPolicy": "on-request",
                      "approvalsReviewer": "user", "sandbox": ["type": sandbox, "networkAccess": false,
                      "writableRoots": [String](), "excludeSlashTmp": true, "excludeTmpdirEnvVar": true] as Object])
        return session
    }

    func resultFor(_ id: Int, _ result: Object) { onMessage?(["id": id, "result": result]) }
    func begin(_ id: Int = 4, turn: String = "turn") {
        resultFor(id, ["turn": ["id": turn]])
        receive("turn/started", ["turn": ["id": turn]])
    }
    func receive(_ method: String, _ fields: Object = [:], request id: Any? = nil) {
        var params: Object = ["threadId": "thread"]
        params.merge(fields, uniquingKeysWith: { _, v in v })
        var message: Object = ["method": method, "params": params]
        if let id { message["id"] = id }
        // Simulate Foundation's actual NSNumber, string and null conversions.
        let bytes = try! JSONSerialization.data(withJSONObject: message)
        onMessage?(try! JSONSerialization.jsonObject(with: bytes) as! Object)
    }
    func finish(_ status: String = "completed", turn: String = "turn") {
        receive("turn/completed", ["turn": ["id": turn, "status": status]])
    }
}

final class CodexSessionTests: XCTestCase {
    @MainActor func testSimultaneousApprovalsAndCorrectionAreIsolated() async throws {
        let a = CodexTestLink(), b = CodexTestLink()
        let first = a.connect("A"), second = b.connect("B")
        defer { first.close(); second.close() }
        a.begin()
        b.begin()
        a.receive("item/commandExecution/requestApproval", ["kind": "command", "cwd": "/fixture/A",
                                                            "command": "/bin/zsh -lc pwd"], request: 3)
        let prompt = try XCTUnwrap(a.prompts.first)
        XCTAssertTrue(prompt.voiceSafe)
        let count = a.sent.count
        second.send("改用蓝色")
        XCTAssertEqual(b.method, "turn/steer")
        XCTAssertEqual(b.params["expectedTurnId"] as? String, "turn")
        XCTAssertEqual((b.params["input"] as? [Object])?.first?["text"] as? String, "改用蓝色")
        b.resultFor(5, ["turnId": "turn"])
        b.receive("item/agentMessage/delta", ["itemId": "m", "delta": "已改"])
        b.receive("item/completed", ["item": ["type": "agentMessage", "id": "m", "text": "已改成蓝色"]])
        b.finish()
        XCTAssertEqual(b.deltas, "已改成蓝色")
        XCTAssertEqual(b.done, ["已改成蓝色"])
        XCTAssertEqual(a.sent.count, count)
        first.answer(id: prompt.id, value: "deny")
        XCTAssertEqual(a.sent.last?["id"] as? Int, 3)
        XCTAssertEqual(a.result["decision"] as? String, "decline")
        first.answer(id: prompt.id, value: "allow")
        XCTAssertEqual(a.sent.count, count + 1)
        XCTAssertEqual(a.resolved, [prompt.id])
        a.finish()
        second.send("再加个底色")
        XCTAssertEqual(b.method, "turn/start")
        XCTAssertEqual(b.params["threadId"] as? String, "thread")
    }

    @MainActor func testNoPrivilegeEscalationAndOnlyExactReadOnlyVoiceApproval() async throws {
        let link = CodexTestLink()
        let session = link.connect()
        defer { session.close() }
        link.begin()
        var n = 0
        for var params: Object in [
            ["command": "pwd && touch bad", "kind": "command"],
            ["command": "pwd", "kind": "humanCommand"],
            ["command": "pwd", "kind": "command", "networkApprovalContext": ["host": "test.invalid"]],
            ["command": "pwd", "kind": "command", "additionalPermissions": ["network": ["enabled": true]]],
            ["command": "pwd", "kind": "command", "cwd": "/different"]
        ] {
            n += 1
            if params["cwd"] == nil { params["cwd"] = "/fixture/project" }
            link.receive("item/commandExecution/requestApproval", params, request: "approval-\(n)")
            let prompt = try XCTUnwrap(link.prompts.last)
            XCTAssertFalse(prompt.voiceSafe)
            session.answer(id: prompt.id, value: "allow")
            XCTAssertEqual(link.result["decision"] as? String, "accept")
            XCTAssertEqual(link.sent.last?["id"] as? String, "approval-\(n)")
        }
        link.receive("item/commandExecution/requestApproval",
                     ["command": "pwd", "availableDecisions": ["acceptForSession", "cancel"]], request: 79)
        XCTAssertEqual(link.prompts.count, n)
        XCTAssertEqual(link.result["decision"] as? String, "decline")
        link.receive("item/permissions/requestApproval", ["permissions": ["network": ["enabled": true]]], request: 80)
        let request = try XCTUnwrap(link.prompts.last)
        XCTAssertFalse(request.voiceSafe)
        session.answer(id: request.id, value: "deny")
        XCTAssertEqual(link.result["scope"] as? String, "turn")
        XCTAssertEqual((link.result["permissions"] as? Object)?.count, 0)
    }

    @MainActor func testQuestionFormNeverExposesSecretsAndPreservesQuestionIDs() async throws {
        let link = CodexTestLink()
        let session = link.connect()
        defer { session.close() }
        link.begin()
        let questions: [Object] = [
            ["id": "token", "question": "hidden", "isSecret": true],
            ["id": "style", "question": "哪种风格", "options": [["label": "黑白"], ["label": "彩色"]]],
            ["id": "name", "question": "标题", "options": NSNull()]
        ]
        link.receive("item/tool/requestUserInput", ["questions": questions], request: "q")
        XCTAssertEqual(link.prompts.map(\.title), ["哪种风格", "标题"])
        guard link.prompts.count == 2 else { return }
        XCTAssertEqual(link.prompts[0].options, ["黑白", "彩色"])
        let count = link.sent.count
        session.answer(id: link.prompts[1].id, value: "海上")
        XCTAssertEqual(link.sent.count, count)
        session.answer(id: link.prompts[0].id, value: "彩色")
        XCTAssertEqual(link.sent.last?["id"] as? String, "q")
        let map = try XCTUnwrap(link.result["answers"] as? [String: [String: [String]]])
        XCTAssertEqual(map["style"]?["answers"], ["彩色"])
        XCTAssertEqual(map["name"]?["answers"], ["海上"])
        XCTAssertEqual(map["token"]?["answers"], [])
        link.receive("item/tool/requestUserInput", ["questions": [questions[0]]], request: "q2")
        XCTAssertEqual(link.prompts.count, 2)
        XCTAssertEqual(link.sent.last?["id"] as? String, "q2")
    }

    @MainActor func testSupersededApprovalsCannotBeAnsweredAndFilesAreTracked() async throws {
        let link = CodexTestLink()
        let session = link.connect()
        defer { session.close() }
        link.begin()
        let item: Object = ["type": "fileChange", "id": "f", "changes": [["path": "index.html"]]]
        link.receive("item/started", ["item": item])
        link.receive("item/fileChange/requestApproval", ["itemId": "f"], request: 7)
        let file = try XCTUnwrap(link.prompts.last)
        XCTAssertTrue(file.detail.contains("index.html"))
        XCTAssertFalse(file.voiceSafe)
        link.receive("serverRequest/resolved", ["requestId": 7])
        XCTAssertEqual(link.resolved, [file.id])
        let count = link.sent.count
        session.answer(id: file.id, value: "allow")
        XCTAssertEqual(link.sent.count, count)
        link.receive("item/completed", ["item": item.merging(["status": "completed"]) { _, v in v }])
        XCTAssertTrue(link.events.contains { if case .file("index.html") = $0 { return true }; return false })
        link.receive("item/commandExecution/requestApproval", ["command": "pwd"], request: "7")
        link.finish()
        XCTAssertEqual(link.resolved.count, 2)
    }

    @MainActor func testInterruptAndLateResponsesDoNotReopenTurns() async {
        let link = CodexTestLink()
        let session = link.connect()
        defer { session.close() }
        session.send("这一条应被取消")
        session.interrupt()
        link.receive("turn/started", ["turn": ["id": "turn"]])
        XCTAssertEqual(link.method, "turn/interrupt")
        XCTAssertEqual(link.params["turnId"] as? String, "turn")
        link.finish("interrupted")
        link.resultFor(4, ["turn": ["id": "turn"]])
        link.resultFor(5, [:])
        session.send("新任务")
        XCTAssertEqual(link.method, "turn/start")
        XCTAssertTrue(link.events.contains { if case .stopped = $0 { return true }; return false })
    }

    @MainActor func testOnlyRetryWhenSteerExplicitlyCrossesCompletion() async {
        let link = CodexTestLink()
        let session = link.connect()
        defer { session.close() }
        session.send("补充")
        link.begin()
        XCTAssertEqual(link.method, "turn/steer")
        link.receive("turn/completed", ["threadId": "different", "turn": ["id": "turn", "status": "completed"]])
        link.finish(turn: "different")
        XCTAssertTrue(link.done.isEmpty)
        link.finish()
        link.onMessage?(["id": 5, "error": ["code": -32600, "message": "no active turn to steer"] as Object])
        XCTAssertEqual(link.method, "turn/start")
        XCTAssertEqual((link.params["input"] as? [Object])?.first?["text"] as? String, "补充")
    }

    @MainActor func testUnsafeHandshakeFailsBeforeSendingTheUsersPrompt() async {
        let link = CodexTestLink()
        let session = link.connect(sandbox: "dangerFullAccess")
        XCTAssertTrue(link.closed)
        XCTAssertEqual(link.method, "thread/start")
        XCTAssertTrue(link.events.contains { if case .failed = $0 { return true }; return false })
        session.send("不能发送")
        XCTAssertEqual(link.method, "thread/start")
    }

    @MainActor func testUserStopCancelsAnyLateSteerRetry() async {
        let link = CodexTestLink()
        let session = link.connect()
        defer { session.close() }
        link.begin()
        session.send("即将被取消的追加")
        session.interrupt()
        link.finish("interrupted")
        link.onMessage?(["id": 5, "error": ["code": -32600, "message": "no active turn to steer"] as Object])
        XCTAssertEqual(link.method, "turn/interrupt")
    }
}
