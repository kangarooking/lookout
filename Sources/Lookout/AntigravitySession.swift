import Foundation

/// One ACP v1 connection and one session per managed CLI process.
/// https://antigravity.google/docs/ide/extensions/acp/
/// https://opencode.ai/docs/cli/acp/
/// https://cursor.com/docs/cli/acp
/// https://agentclientprotocol.com/protocol/v1/prompt-turn
@MainActor
final class AntigravitySession: AgentSession {
    private enum Request { case initialize, authenticate, create, setMode, prompt }
    private enum Decision {
        case permission(allow: String, deny: String?)
        case question(AntigravityForm)
        case cursorPlan
        case cursorQuestions(CursorQuestions)
        var cancelled: Object {
            switch self {
            case .permission, .cursorPlan, .cursorQuestions: return ["outcome": ["outcome": "cancelled"]]
            case .question: return ["action": "cancel"]
            }
        }
    }
    private struct Waiting {
        let rpcID: Any
        let decision: Decision
        func matches(_ id: Any) -> Bool {
            if let string = rpcID as? String { return id as? String == string }
            if let number = rpcID as? Int { return id as? Int == number }
            return false
        }
    }

    private let link: RPCLink
    private let directory: String
    private let engine: Engine
    private let emit: (AgentEvent) -> Void
    private var open = false
    private var sessionID: String?
    private var queued: [String] = []
    private var serial = 0
    private var requests: [Int: Request] = [:]
    private var waiting: [String: Waiting] = [:]
    private var tools: [String: Object] = [:]
    private var reportedFiles = Set<String>()
    private var text = ""
    private var stopping = false
    private var turnIssue: String?
    private var inTurn: Bool { requests.values.contains(.prompt) }

    init(link: RPCLink, directory: String, engine: Engine = .antigravity, emit: @escaping (AgentEvent) -> Void) {
        self.link = link
        self.directory = directory
        self.engine = engine
        self.emit = emit
    }

    private var loginHint: String {
        switch engine {
        case .opencode: return "OpenCode 的模型服务需要登录。请在「设置」中点 OpenCode 的「复制登录命令」，到终端运行后重试。"
        case .cursor: return "Cursor 登录已失效或尚未登录。请在「设置」中点 Cursor 的「复制登录命令」，到终端运行后重试。"
        default: return "Antigravity 未登录。请先在终端运行 agy 登录，再重试。"
        }
    }

    func start(_ prompt: String) {
        guard !open else { return }
        guard [.antigravity, .opencode, .cursor].contains(engine) else {
            emit(.failed("\(engine.name) 不使用这个 ACP 适配器"))
            return
        }
        guard directory.hasPrefix("/") else {
            emit(.failed("\(engine.name) 需要绝对路径作为工作目录"))
            return
        }
        open = true
        queued = [prompt]
        link.onMessage = { [weak self] message in self?.receive(message) }
        link.onExit = { [weak self] reason in
            guard let self, self.open else { return }
            self.fail("\(self.engine.name) 已断开。\(reason)")
        }
        do { try link.launch(engine == .antigravity ? ["acp", "--process-per-session"] : ["acp"]) }
        catch { fail("无法启动 \(engine.name)。\(error.localizedDescription)"); return }
        request(.initialize, "initialize", [
            "protocolVersion": 1,
            "clientInfo": ["name": "lookout", "version": Engine.version],
            "clientCapabilities": ["elicitation": ["form": Object()]]
        ])
    }

    func send(_ input: String) {
        guard open, !stopping, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let sessionID, !requests.values.contains(.setMode) else {
            queued.append(input)
            return
        }
        // Only agy supports steering. In particular, OpenCode rejects a second
        // session/prompt until the first response has arrived.
        if inTurn, engine != .antigravity {
            queued.append(input)
            emit(.progress("补充要求已排队，当前轮结束后依次发送"))
            return
        }
        if !inTurn {
            tools.removeAll()
            reportedFiles.removeAll()
            text = ""
            turnIssue = nil
            emit(.started)
        } else {
            emit(.progress("正在追加指令"))
        }
        request(.prompt, "session/prompt", [
            "sessionId": sessionID,
            "prompt": [["type": "text", "text": input]]
        ])
    }

    func answer(id: String, value: String) {
        guard open, !stopping, let item = waiting[id] else { return }
        let result: Object
        switch item.decision {
        case let .permission(allow, deny):
            guard value == "allow" || value == "deny" else { return }
            if let option = value == "allow" ? allow : deny {
                result = ["outcome": ["outcome": "selected", "optionId": option]]
            } else {
                result = item.decision.cancelled
            }
        case .cursorPlan:
            guard value == "allow" || value == "deny" else { return }
            result = ["outcome": ["outcome": value == "allow" ? "accepted" : "rejected"]]
        case .cursorQuestions(var questions):
            if let response = questions.receive(value) {
                result = response
            } else {
                waiting.removeValue(forKey: id)
                emit(.resolved(id))
                present(questions, id: item.rpcID)
                return
            }
        case .question(var form):
            switch form.receive(value) {
            case .next:
                // A distinct token per field prevents a duplicate answer reaching the next question.
                waiting.removeValue(forKey: id)
                emit(.resolved(id))
                present(form, id: item.rpcID)
                return
            case .invalid(let reason):
                // The host already marked the answer as submitted. Reopen this
                // field under a fresh token so the user can correct the value.
                waiting.removeValue(forKey: id)
                emit(.resolved(id))
                emit(.progress(reason))
                present(form, id: item.rpcID)
                return
            case .finish(let response):
                result = response
            }
        }
        waiting.removeValue(forKey: id)
        reply(item.rpcID, result)
        emit(.resolved(id))
    }

    func interrupt() {
        guard open, !stopping else { return }
        queued.removeAll()
        guard let sessionID, inTurn else {
            if !requests.isEmpty {
                close()
                emit(.stopped)
            }
            return
        }
        stopping = true
        link.send(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionID]])
        cancelWaiting()
    }

    func close() {
        guard open else { return }
        if inTurn { interrupt() }
        open = false
        cancelWaiting()
        link.onMessage = nil
        link.onExit = nil
        link.close()
        sessionID = nil
        requests.removeAll()
        queued.removeAll()
        stopping = false
    }

    private func cancelWaiting() {
        let items = waiting
        waiting.removeAll()
        for (token, item) in items {
            reply(item.rpcID, item.decision.cancelled)
            emit(.resolved(token))
        }
    }

    private func fail(_ reason: String) {
        close()
        emit(.failed(reason))
    }

    private func request(_ kind: Request, _ method: String, _ params: Object) {
        guard open else { return }
        serial += 1
        requests[serial] = kind
        link.send(["jsonrpc": "2.0", "id": serial, "method": method, "params": params])
    }

    private func reply(_ id: Any, _ result: Object) {
        link.send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func rpcError(_ id: Any, _ code: Int, _ message: String) {
        link.send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as Object])
    }

    private func receive(_ frame: Object) {
        guard open else { return }
        if let method = frame["method"] as? String {
            let params = frame["params"] as? Object ?? [:]
            if let id = frame["id"] {
                serverRequest(method, id, params)
            } else if method == "$/cancel_request", let id = params["requestId"],
                      let (token, item) = waiting.first(where: { $0.value.matches(id) }) {
                waiting.removeValue(forKey: token)
                reply(item.rpcID, item.decision.cancelled)
                emit(.resolved(token))
            } else if method == "session/update", !stopping, let sessionID,
                      params["sessionId"] as? String == sessionID,
                      let update = params["update"] as? Object {
                // Config changes can also arrive between two prompts.
                if !requests.values.contains(.setMode),
                   ["current_mode_update", "config_option_update"].contains(update["sessionUpdate"] as? String ?? "") {
                    _ = checkMode(update)
                } else if inTurn {
                    observe(update)
                }
            } else if engine == .cursor, inTurn, !stopping, let sessionID,
                      params["sessionId"] == nil || params["sessionId"] as? String == sessionID {
                cursorNotification(method, params)
            }
            return
        }

        guard let id = frame["id"] as? Int, let kind = requests.removeValue(forKey: id) else { return }
        if let error = frame["error"] as? Object {
            let code = error["code"] as? Int
            let data = error["data"] as? Object
            let message = error["message"] as? String ?? "未知 ACP 错误"
            if kind == .prompt && (stopping || code == -32800) {
                finish("cancelled")
            } else if code == -32000 || kind == .authenticate || data?["status"] as? Int == 401 ||
                        message.localizedCaseInsensitiveContains("authentication required") {
                fail(loginHint)
            } else if kind == .prompt && inTurn {
                turnIssue = message
                emit(.progress("一条指令未执行。\(message)"))
            } else {
                fail("\(engine.name) 请求失败。\(message)")
            }
            return
        }

        guard let result = frame["result"] as? Object else {
            fail("\(engine.name) 返回的 ACP 响应格式无效")
            return
        }
        switch kind {
        case .initialize:
            guard result["protocolVersion"] as? Int == 1 else {
                fail("请使用支持 ACP v1 的 \(engine.name) 命令行工具")
                return
            }
            // Cursor verifies its existing CLI login. Never pass credentials or
            // launch terminal/browser auth methods supplied by a server.
            let methods = result["authMethods"] as? [Object] ?? []
            if engine == .cursor, methods.contains(where: { $0["id"] as? String == "cursor_login" && ($0["type"] as? String ?? "agent") == "agent" }) {
                request(.authenticate, "authenticate", ["methodId": "cursor_login"])
            } else {
                createSession()
            }
        case .authenticate:
            createSession()
        case .create:
            guard let session = result["sessionId"] as? String, !session.isEmpty else {
                fail("\(engine.name) 没有返回会话 ID")
                return
            }
            sessionID = session
            if let mode = currentMode(result), engine == .antigravity, mode != "default", mode != "plan" {
                request(.setMode, "session/set_mode", ["sessionId": session, "modeId": "default"])
            } else if checkMode(result) {
                begin()
            }
        case .setMode:
            begin()
        case .prompt:
            finish(result["stopReason"] as? String ?? "")
        }
    }

    private func createSession() {
        request(.create, "session/new", ["cwd": directory, "mcpServers": [Object]()])
    }

    private func currentMode(_ state: Object) -> String? {
        let modes = state["modes"] as? Object
        let config = (state["configOptions"] as? [Object])?.first { $0["id"] as? String == "mode" }
        return state["currentModeId"] as? String ?? modes?["currentModeId"] as? String ?? config?["currentValue"] as? String
    }

    // OpenCode's mode is a configurable primary agent. Never switch it or
    // Cursor's ask/plan modes to agy's "default", or opt into unattended modes.
    private func checkMode(_ state: Object) -> Bool {
        guard let mode = currentMode(state) else { return true }
        let normalized = mode.lowercased().filter(\.isLetter)
        if ["auto", "autoapprove", "allowall", "bypasspermissions", "yolo", "unattended",
            "runeverything", "dangerfullaccess"].contains(normalized) {
            fail("\(engine.name) 当前使用自动批准模式，请在命令行工具中关闭后重试。")
            return false
        }
        return true
    }

    private func begin() {
        guard let sessionID else { return }
        let input = queued.joined(separator: "\n")
        queued.removeAll()
        emit(.ready(sessionID))
        send(input)
    }

    private func finish(_ reason: String) {
        // The primary request and any concurrent steering requests can finish in either order.
        if reason == "cancelled" { stopping = true }
        guard !inTurn else {
            if !reason.isEmpty, reason != "end_turn", !stopping {
                turnIssue = reason
                emit(.progress("一条指令未完成。\(reason)"))
            }
            return
        }
        cancelWaiting()
        guard open else { return }
        if stopping {
            queued.removeAll()
            stopping = false
            emit(.stopped)
            return
        }
        if reason != "end_turn" { queued.removeAll() }
        switch reason {
        case "end_turn":
            let response = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let turnIssue {
                emit(.failed("本轮有指令未完成，请核对结果。\(turnIssue)"))
            } else if engine == .cursor, response == "Please sign in to continue" {
                // Some Cursor builds return an expired login as a normal reply.
                fail(loginHint)
            } else if !queued.isEmpty {
                // Keep the job running. An intermediate .done would tell the
                // host to announce completion and release the directory.
                let input = queued.removeFirst()
                emit(.progress("上一轮结束，正在发送已排队的补充要求"))
                send(input)
            } else {
                emit(.done(response))
            }
        case "max_tokens", "max_turn_requests":
            emit(.failed("\(engine.name) 达到本轮用量上限，任务可能未完成"))
        case "refusal":
            emit(.failed("\(engine.name) 拒绝执行本轮请求"))
        default:
            emit(.failed("\(engine.name) 没有确认本轮完成。\(reason)"))
        }
    }

    private func observe(_ update: Object) {
        let meta = update["_meta"] as? Object
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            // A child's messages aren't the parent agent's final answer.
            if engine == .opencode, meta?["opencode/child-session"] is Object { return }
            guard let content = update["content"] as? Object, content["type"] as? String == "text",
                  let delta = content["text"] as? String else { return }
            text += delta
            emit(.delta(delta))
        case "session_info_update" where engine == .opencode:
            if let retry = meta?["opencode/retry"] as? Object, let attempt = retry["attempt"] as? Int {
                emit(.progress("OpenCode 正在等待第 \(attempt) 次重试"))
            } else if meta?["opencode/retry"] is NSNull {
                emit(.progress("OpenCode 正在重试"))
            } else if let marker = meta?["opencode/compaction"] as? Object,
                      let status = marker["status"] as? String,
                      let label = ["started": "正在压缩上下文", "completed": "已压缩上下文", "failed": "上下文压缩失败"][status] {
                emit(.progress("OpenCode \(label)"))
            }
        case "plan":
            let entries = update["entries"] as? [Object] ?? []
            if let step = entries.first(where: { $0["status"] as? String == "in_progress" })?["content"] as? String {
                emit(.progress(step))
            }
        case "tool_call", "tool_call_update":
            let call = mergeTool(update)
            let name = (call["title"] as? String) ?? (call["name"] as? String) ?? "调用工具"
            if let status = update["status"] as? String {
                let label = ["completed": "已完成", "failed": "失败", "cancelled": "已取消", "pending": "准备"]
                emit(.progress("\(label[status] ?? "进行中") · \(name)"))
            } else if update["sessionUpdate"] as? String == "tool_call" {
                emit(.progress(name))
            }
            guard call["status"] as? String == "completed" else { return }
            // Do not present files merely read by the agent as changed output.
            if ["edit", "move", "delete"].contains(call["kind"] as? String ?? "") {
                for location in call["locations"] as? [Object] ?? [] {
                    report(location["path"] as? String)
                }
            }
            for block in call["content"] as? [Object] ?? [] where block["type"] as? String == "diff" {
                report(block["path"] as? String)
            }
        default:
            break // Includes private thought chunks and user-message echoes.
        }
    }

    private func mergeTool(_ update: Object) -> Object {
        guard let id = update["toolCallId"] as? String else { return update }
        let current = (tools[id] ?? [:]).merging(update) { old, new in new is NSNull ? old : new }
        tools[id] = current
        return current
    }

    private func report(_ path: String?) {
        if let path, !path.isEmpty, reportedFiles.insert(path).inserted { emit(.file(path)) }
    }

    private func serverRequest(_ method: String, _ id: Any, _ params: Object) {
        guard id is String || id is Int else {
            rpcError(NSNull(), -32600, "Invalid RPC id")
            return
        }
        guard !waiting.values.contains(where: { $0.matches(id) }) else { return }
        if engine == .cursor, method == "cursor/ask_question" || method == "cursor/create_plan" {
            cursorRequest(method, id, params)
            return
        }
        guard method == "session/request_permission" || method == "elicitation/create" else {
            rpcError(id, -32601, "Unsupported client method")
            return
        }
        guard let sessionID, params["sessionId"] as? String == sessionID, inTurn, !stopping else {
            if method == "session/request_permission" { reply(id, ["outcome": ["outcome": "cancelled"]]) }
            else { reply(id, ["action": "cancel"]) }
            return
        }

        if method == "elicitation/create" {
            guard params["mode"] as? String == "form" else {
                rpcError(id, -32602, "Only session-scoped forms are supported")
                return
            }
            guard let form = AntigravityForm(params) else {
                reply(id, ["action": "cancel"])
                emit(.progress("无法安全展示这个表单，已取消。可以让 \(engine.name) 在聊天中分开提问。"))
                return
            }
            present(form, id: id)
            return
        }

        guard let update = params["toolCall"] as? Object, let options = params["options"] as? [Object] else {
            rpcError(id, -32602, "Invalid permission request")
            return
        }
        func option(_ kind: String) -> String? {
            let matching = options.filter { $0["kind"] as? String == kind }
            guard matching.count == 1, let key = matching[0]["optionId"] as? String, !key.isEmpty,
                  options.filter({ $0["optionId"] as? String == key }).count == 1 else { return nil }
            return key
        }
        guard let allow = option("allow_once") else {
            reply(id, ["outcome": ["outcome": "cancelled"]])
            emit(.progress("未提供仅允许一次的选项，已取消授权请求"))
            return
        }
        let tool = mergeTool(update)
        let raw = tool["rawInput"]
        let safe = engine == .antigravity && safeRead(tool)
        // The voice channel speaks the first line. Describe the verified
        // command itself, never a free-form title, for spoken approvals.
        var detail = tool["title"] as? String ?? tool["name"] as? String ?? "工具请求"
        if safe, let args = raw as? Object {
            detail = args["CommandLine"] as? String == "/bin/pwd" ? "显示本任务的目录路径" : "列出本任务目录下的文件名"
        }
        if let raw, let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) {
            detail += "\n" + String(decoding: data, as: UTF8.self)
        }
        if engine != .antigravity {
            // When no raw tool arguments are sent, the preview may be the only
            // place where the agent identifies the actual file or command.
            for location in tool["locations"] as? [Object] ?? [] {
                if let path = location["path"] as? String { detail += "\n" + path }
            }
            for block in tool["content"] as? [Object] ?? [] {
                if block["type"] as? String == "diff", let path = block["path"] as? String {
                    detail += "\n" + path
                    if let old = block["oldText"] as? String { detail += "\n修改前\n" + old }
                    if let new = block["newText"] as? String { detail += "\n修改后\n" + new }
                } else if let content = block["content"] as? Object, let line = content["text"] as? String {
                    detail += "\n" + line
                }
            }
        }
        let token = UUID().uuidString
        waiting[token] = Waiting(rpcID: id, decision: .permission(allow: allow, deny: option("reject_once")))
        emit(.pending(Pending(id: token, kind: .permission, title: "\(engine.name) 请求授权",
                              detail: detail, options: [], voiceSafe: safe)))
    }

    private func present(_ form: AntigravityForm, id: Any) {
        let token = UUID().uuidString
        waiting[token] = Waiting(rpcID: id, decision: .question(form))
        emit(.pending(form.question(id: token)))
    }

    /// A heading, tool kind or 'safe' label alone is never enough to grant a voice approval.
    private func safeRead(_ call: Object) -> Bool {
        guard call["kind"] as? String == "execute", call["name"] as? String == "run_command",
              let args = call["rawInput"] as? Object,
              Set(args.keys) == ["Cwd", "CommandLine"],
              args["Cwd"] as? String == directory,
              let line = args["CommandLine"] as? String else { return false }
        return ["/bin/pwd", "/bin/ls"].contains(line)
    }
}

// MARK: - Cursor ACP extensions

private extension AntigravitySession {
    func cursorNotification(_ method: String, _ params: Object) {
        switch method {
        case "cursor/update_todos":
            let todos = params["todos"] as? [Object] ?? []
            if let step = todos.first(where: { $0["status"] as? String == "in_progress" })?["content"] as? String {
                emit(.progress(step))
            }
        case "cursor/task":
            if let description = params["description"] as? String { emit(.progress("Cursor 子任务 · \(description)")) }
        case "cursor/generate_image":
            // filePath is only a suggested path. Don't report it as a produced file.
            emit(.progress("Cursor 正在生成图片"))
        default: break
        }
    }

    func cursorRequest(_ method: String, _ id: Any, _ params: Object) {
        // These two extensions identify the tool, not the session. Only accept
        // them on the dedicated Cursor connection while its one prompt is live.
        guard inTurn, !stopping, let sessionID,
              params["sessionId"] == nil || params["sessionId"] as? String == sessionID,
              let callID = params["toolCallId"] as? String, !callID.isEmpty else {
            reply(id, ["outcome": ["outcome": "cancelled"]])
            return
        }
        if method == "cursor/ask_question" {
            guard let questions = CursorQuestions(params) else {
                reply(id, ["outcome": ["outcome": "cancelled"]])
                emit(.progress("无法展示这组选择题，请让 Cursor 在聊天中分开提问。"))
                return
            }
            present(questions, id: id)
        } else {
            guard let plan = params["plan"] as? String, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                reply(id, ["outcome": ["outcome": "cancelled"]])
                return
            }
            var detail = [params["name"] as? String, params["overview"] as? String, plan]
                .compactMap { $0 }.joined(separator: "\n\n")
            let phases = (params["phases"] as? [Object]) ?? []
            for section in [params] + phases {
                let steps = (section["todos"] as? [Object] ?? []).compactMap { $0["content"] as? String }
                if !steps.isEmpty {
                    detail += "\n\n" + (section["name"] as? String ?? "待办") + "\n• " + steps.joined(separator: "\n• ")
                }
            }
            let token = UUID().uuidString
            waiting[token] = Waiting(rpcID: id, decision: .cursorPlan)
            emit(.pending(Pending(id: token, kind: .permission, title: "Cursor 请求批准计划", detail: detail, options: [])))
        }
    }

    func present(_ questions: CursorQuestions, id: Any) {
        let token = UUID().uuidString
        waiting[token] = Waiting(rpcID: id, decision: .cursorQuestions(questions))
        emit(.pending(questions.question(id: token)))
    }
}

/// Each click or spoken choice consumes one ticket. Never send a partial answer
/// upstream or mistake arbitrary typed text for an option ID.
private struct CursorQuestions {
    private struct Question: Decodable {
        struct Option: Decodable { let id: String, label: String }
        let id: String
        let prompt: String
        let options: [Option]
        let allowMultiple: Bool?
    }
    private let questions: [Question]
    private var answers = [Object]()
    private var selected = [String]()
    private var current: Question { questions[answers.count] }

    init?(_ params: Object) {
        guard let rows = params["questions"] as? [Object], !rows.isEmpty, rows.count <= 32,
              let data = try? JSONSerialization.data(withJSONObject: rows),
              let questions = try? JSONDecoder().decode([Question].self, from: data),
              Set(questions.map(\.id)).count == questions.count else { return nil }
        for question in questions {
            let labels = Set(question.options.map(\.label))
            guard !question.id.isEmpty, !question.prompt.isEmpty, !question.options.isEmpty,
                  question.options.allSatisfy({ !$0.id.isEmpty && !$0.label.isEmpty }),
                  Set(question.options.map(\.id)).count == question.options.count,
                  labels.count == question.options.count, labels.isDisjoint(with: ["确认选择", "拒绝回答", "取消回答"]) else { return nil }
        }
        self.questions = questions
    }

    func question(id: String) -> Pending {
        var choices = current.options.map(\.label).filter { !selected.contains($0) }
        var detail = ""
        if current.allowMultiple == true {
            detail = selected.isEmpty ? "可多选，选好后请确认选择。" : "已选 " + selected.joined(separator: "、")
            if !selected.isEmpty { choices.append("确认选择") }
        }
        return Pending(id: id, kind: .question, title: current.prompt, detail: detail, options: choices + ["拒绝回答", "取消回答"])
    }

    mutating func receive(_ value: String) -> Object? {
        if value == "取消回答" { return ["outcome": ["outcome": "cancelled"]] }
        if value == "拒绝回答" { return ["outcome": ["outcome": "skipped"]] }
        if current.options.contains(where: { $0.label == value }), !selected.contains(value) {
            selected.append(value)
            if current.allowMultiple == true { return nil }
        } else if value != "确认选择" || selected.isEmpty { return nil }
        let ids = current.options.filter { selected.contains($0.label) }.map(\.id)
        let answer: Object = ["questionId": current.id, "selectedOptionIds": ids]
        answers.append(answer)
        selected.removeAll()
        guard answers.count == questions.count else { return nil }
        return ["outcome": ["outcome": "answered", "answers": answers] as Object]
    }
}
