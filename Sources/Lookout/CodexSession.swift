// Protocol flow adapted from TapQ's CodexDelegate and CodexMapper
// (Apache-2.0, Copyright 2026 spaceamoeba_t). Lookout uses its own RPCLink,
// scoped approval UI, live text stream, and one new thread per session.
import Foundation

@MainActor
final class CodexSession: AgentSession {
    private enum Call {
        case initialize, models, create, start
        case steer(turn: String, text: String)
        case interrupt(turn: String)
    }

    private let link: RPCLink
    private let directory: String
    private let emit: (AgentEvent) -> Void
    private var launched = false
    private var closed = false
    private var serial = 0
    private var calls: [Int: Call] = [:]
    private var requests: [String: CodexRequest] = [:]
    private var thread: String?
    private var turn: String?
    private var starting: Int?
    private var waiting: [String] = []
    private var stopping = false
    private var textItem: String?
    private var text = ""
    private var changedPaths: [String: [String]] = [:]

    init(link: RPCLink, directory: String, emit: @escaping (AgentEvent) -> Void) {
        self.link = link
        self.directory = directory
        self.emit = emit
    }

    func start(_ prompt: String) {
        guard !launched, !closed else { return }
        guard directory.hasPrefix("/") else {
            fail("Codex 工作目录需要使用绝对路径。")
            return
        }
        launched = true
        waiting = [prompt]
        link.onMessage = { [weak self] in self?.receive($0) }
        link.onExit = { [weak self] reason in
            self?.fail("Codex App Server 已退出。\(reason)")
        }
        do {
            try link.launch(["app-server", "--stdio"])
            call(.initialize, "initialize", [
                "clientInfo": ["name": "lookout", "title": "Lookout", "version": Engine.version],
                "capabilities": ["experimentalApi": true, "requiredHumanApproval": true,
                                 "optOutNotificationMethods": [
                                    "rawResponseItem/completed", "item/commandExecution/outputDelta",
                                    "item/fileChange/outputDelta", "item/reasoning/textDelta",
                                    "item/reasoning/summaryTextDelta", "turn/diff/updated"]]
            ])
        } catch {
            fail("无法启动 Codex。\(error.localizedDescription)")
        }
    }

    func send(_ value: String) {
        guard launched, !closed, !stopping, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        waiting.append(value)
        pump()
    }

    /// Wait for the thread and turn identifiers before steering. One steering
    /// request at a time keeps corrections in order even when a turn finishes.
    private func pump() {
        guard !closed, let thread, !stopping, !waiting.isEmpty, starting == nil,
              !calls.values.contains(where: { if case .steer = $0 { return true }; return false }) else { return }
        let value = waiting.removeFirst()
        var args: Object = ["threadId": thread, "input": [
            ["type": "text", "text": value, "text_elements": [String]()] as Object
        ]]
        if let turn {
            args["expectedTurnId"] = turn
            call(.steer(turn: turn, text: value), "turn/steer", args)
        } else {
            call(.start, "turn/start", args)
        }
    }

    func interrupt() {
        guard launched, !closed, !stopping else { return }
        waiting.removeAll()
        // A late "no active turn" response to a cancelled correction must
        // never start a new turn after the operator pressed Stop.
        calls = calls.filter { if case .steer = $0.value { return false }; return true }
        guard turn != nil || starting != nil else {
            emit(.stopped)
            return
        }
        stopping = true
        if turn != nil { interruptTurn() }
    }

    private func interruptTurn() {
        guard let thread, let turn else { return }
        call(.interrupt(turn: turn), "turn/interrupt", ["threadId": thread, "turnId": turn])
    }

    func close() {
        guard !closed else { return }
        closed = true
        link.onMessage = nil
        link.onExit = nil
        withdrawAll()
        calls.removeAll()
        waiting.removeAll()
        link.close()
    }

    private func fail(_ reason: String) {
        guard !closed else { return }
        close()
        emit(.failed(reason))
    }

    private func call(_ call: Call, _ method: String, _ params: Object) {
        guard !closed else { return }
        serial += 1
        if case .start = call { starting = serial }
        calls[serial] = call
        link.send(["id": serial, "method": method, "params": params])
    }

    private func receive(_ msg: Object) {
        guard !closed else { return }
        if let method = msg["method"] as? String {
            let params = msg["params"] as? Object ?? [:]
            if let id = msg["id"] {
                handleRequest(id: id, method: method, params: params)
            } else {
                notify(method, params)
            }
        } else if let id = msg["id"] as? Int, let call = calls.removeValue(forKey: id) {
            if let error = msg["error"] as? Object {
                rejected(call, id: id, error: error)
            } else {
                succeeded(call, id: id, result: msg["result"] as? Object ?? [:])
            }
        }
    }

    private func succeeded(_ callType: Call, id: Int, result: Object) {
        switch callType {
        case .initialize:
            link.send(["method": "initialized", "params": Object()])
            call(.models, "model/list", ["limit": 100])
        case .models:
            let visible = (result["data"] as? [Object] ?? []).filter { ($0["hidden"] as? Bool) != true }
            let preferred = visible.first { $0["isDefault"] as? Bool == true }
            createThread(model: preferred?["model"] as? String ?? preferred?["id"] as? String)
        case .create:
            guard let threadID = (result["thread"] as? Object)?["id"] as? String, !threadID.isEmpty,
                  result["approvalPolicy"] as? String == "on-request",
                  result["approvalsReviewer"] as? String == "user",
                  let sandbox = result["sandbox"] as? Object,
                  sandbox["type"] as? String == "workspaceWrite",
                  sandbox["networkAccess"] as? Bool == false,
                  (sandbox["writableRoots"] as? [String])?.isEmpty == true,
                  sandbox["excludeSlashTmp"] as? Bool == true,
                  sandbox["excludeTmpdirEnvVar"] as? Bool == true else {
                fail("Codex 没有确认工作区沙盒与人工审批设置，未发送任务。")
                return
            }
            thread = threadID
            emit(.ready(threadID))
            pump()
        case .start:
            // turn/started may have arrived ahead of the response. A late
            // response must not reopen an already finished turn.
            guard starting == id else { return }
            guard let token = (result["turn"] as? Object)?["id"] as? String, !token.isEmpty else {
                fail("Codex 未提供回合编号。")
                return
            }
            adopt(token)
        case .steer, .interrupt:
            pump()
        }
    }

    // Respect the current account's advertised default, even if the global
    // config still points at an unavailable model. Never edit config.toml.
    private func createThread(model: String?) {
        var params: Object = [
            "cwd": directory, "sandbox": "workspace-write",
            "approvalPolicy": "on-request", "approvalsReviewer": "user",
            "config": ["sandbox_workspace_write": [
                "writable_roots": [String](), "network_access": false,
                "exclude_tmpdir_env_var": true, "exclude_slash_tmp": true
            ] as Object]
        ]
        if let model, !model.isEmpty { params["model"] = model }
        call(.create, "thread/start", params)
    }

    private func rejected(_ call: Call, id: Int, error: Object) {
        let reason = error["message"] as? String ?? "请求未成功"
        switch call {
        case .models:
            createThread(model: nil)
        case .initialize, .create:
            fail("无法连接 Codex。\(reason)")
        case .start:
            guard starting == id else { return }
            starting = nil
            waiting.removeAll()
            stopping = false
            emit(.failed(reason))
        case .steer(let token, let value):
            // Only retry a known no-active-turn race. Never replay a request
            // when its acceptance is ambiguous or the user has interrupted.
            let ended = error["code"] as? Int == -32600 && reason.lowercased().hasPrefix("no active turn")
            if ended && !stopping && (turn == nil || turn == token) {
                waiting.insert(value, at: 0)
                if turn == token { return }  // turn/completed will drive pump()
            } else if !stopping {
                emit(.progress("Codex 未接收这条补充。\(reason)"))
            }
            pump()
        case .interrupt(let token):
            guard turn == token else { return }
            stopping = false
            emit(.progress("Codex 未能中断本轮。\(reason)"))
            pump()
        }
    }

    private func adopt(_ id: String) {
        guard starting != nil, turn == nil else { return }
        starting = nil
        turn = id
        text = ""
        textItem = nil
        if stopping {
            interruptTurn()
        } else {
            emit(.started)
            pump()
        }
    }

    // MARK: Approvals and questions

    private func handleRequest(id: Any, method: String, params: Object) {
        guard let key = CodexRequest.key(id), requests[key] == nil else { return }
        if method == "mcpServer/elicitation/request" {
            link.send(["id": id, "result": ["action": "decline", "content": NSNull(), "_meta": NSNull()] as Object])
            emit(.progress("已拒绝外部 MCP 表单。"))
            return
        }
        guard matches(params), !stopping else {
            link.send(["id": id, "error": ["code": -32600, "message": "No matching active turn"] as Object])
            return
        }
        let paths = (params["itemId"] as? String).flatMap { changedPaths[$0] } ?? []
        guard let request = CodexRequest.parse(id: id, method: method, params: params,
                                              paths: paths, directory: directory) else {
            link.send(["id": id, "error": ["code": -32601, "message": "Unsupported RPC request"] as Object])
            return
        }
        if case .decision(allowOnce: false) = request.form {
            link.send(["id": id, "result": ["decision": "decline"]])
            emit(.progress("缺少操作详情或单次授权选项，已拒绝该请求。"))
            return
        }
        if !request.answers.isEmpty { emit(.progress("已跳过敏感输入，请勿口述密码或密钥。")) }
        if request.pending.isEmpty {
            link.send(["id": id, "result": ["answers": request.answers]])
            return
        }
        requests[key] = request
        for prompt in request.pending where requests[key] != nil { emit(.pending(prompt)) }
    }

    func answer(id: String, value: String) {
        guard !closed, !stopping, let key = requests.first(where: {
            $0.value.pending.contains(where: { $0.id == id })
        })?.key, var request = requests[key],
           let prompt = request.pending.first(where: { $0.id == id }) else { return }
        if prompt.kind == .permission && value != "allow" && value != "deny" { return }
        let response = request.accept(id, value: value)
        requests[key] = request.pending.isEmpty ? nil : request
        emit(.resolved(id))
        if let response { link.send(["id": request.id, "result": response]) }
    }

    private func withdrawAll() {
        let prompts = requests.values.flatMap(\.pending)
        requests.removeAll()
        for prompt in prompts { emit(.resolved(prompt.id)) }
    }

    // MARK: Thread and turn-scoped events

    private func matches(_ params: Object) -> Bool {
        guard let thread, let turn, params["threadId"] as? String == thread else { return false }
        return (params["turnId"] as? String ?? turn) == turn
    }

    private func notify(_ method: String, _ params: Object) {
        guard let thread, params["threadId"] as? String == thread else { return }
        if method == "turn/started", let token = (params["turn"] as? Object)?["id"] as? String {
            adopt(token)
            return
        }
        guard matches(params) else { return }
        switch method {
        case "serverRequest/resolved":
            if let id = params["requestId"], let key = CodexRequest.key(id),
               let request = requests.removeValue(forKey: key) {
                for prompt in request.pending { emit(.resolved(prompt.id)) }
            }
        case "turn/completed":
            guard let info = params["turn"] as? Object, info["id"] as? String == turn else { return }
            turn = nil
            stopping = false
            changedPaths.removeAll()
            withdrawAll()
            switch info["status"] as? String {
            case "interrupted": emit(.stopped)
            case "completed": emit(.done(text))
            default:
                let error = info["error"] as? Object
                emit(.failed(error?["message"] as? String ?? "Codex 执行失败。"))
            }
            pump()
        case "item/agentMessage/delta":
            if let id = params["itemId"] as? String, let delta = params["delta"] as? String {
                appendText(id: id, value: delta, snapshot: false)
            }
        case "item/started", "item/completed":
            if let item = params["item"] as? Object { receiveItem(item, complete: method == "item/completed") }
        case "turn/plan/updated":
            if let step = (params["plan"] as? [Object])?.first(where: { $0["status"] as? String == "inProgress" }),
               let title = step["step"] as? String { emit(.progress(title)) }
        case "error" where params["willRetry"] as? Bool == true:
            emit(.progress("Codex 正在重试连接。"))
        default:
            break
        }
    }

    private func appendText(id: String, value: String, snapshot: Bool) {
        guard !value.isEmpty else { return }
        if textItem != id {
            if textItem != nil { emit(.delta("\n\n")) }
            textItem = id
            text = ""
        }
        if snapshot {
            if value.hasPrefix(text) {
                let tail = String(value.dropFirst(text.count))
                if !tail.isEmpty { emit(.delta(tail)) }
            }
            text = value
        } else {
            text += value
            emit(.delta(value))
        }
    }

    private func receiveItem(_ item: Object, complete: Bool) {
        guard let id = item["id"] as? String else { return }
        switch item["type"] as? String {
        case "agentMessage" where complete:
            if let value = item["text"] as? String { appendText(id: id, value: value, snapshot: true) }
        case "commandExecution":
            if !complete {
                let action = (item["commandActions"] as? [Object])?.first?["type"] as? String
                let summary = ["read": "正在读取文件", "listFiles": "正在查看目录", "search": "正在搜索项目"]
                emit(.progress(summary[action ?? ""] ?? "正在处理命令"))
            } else if item["status"] as? String == "declined" {
                emit(.progress("命令已拒绝。"))
            } else if item["status"] as? String == "failed" || (item["exitCode"] as? Int ?? 0) != 0 {
                emit(.progress("命令未成功，等待 Codex 处理。"))
            }
        case "fileChange":
            let paths = (item["changes"] as? [Object])?.compactMap { $0["path"] as? String } ?? changedPaths[id] ?? []
            if !complete {
                changedPaths[id] = paths
                emit(.progress("正在准备文件修改"))
            } else {
                changedPaths.removeValue(forKey: id)
                if item["status"] as? String == "completed" { paths.forEach { emit(.file($0)) } }
            }
        case "webSearch" where !complete: emit(.progress("正在检索网页"))
        case "mcpToolCall" where !complete: emit(.progress("正在调用 MCP 工具"))
        case "reasoning" where !complete: emit(.progress("正在分析任务"))
        default: break
        }
    }
}
