import Foundation

/// Native Claude Code stream-json client. Keep stdin open for the entire
/// conversation. The control channel is shared with tool permission requests.
/// https://code.claude.com/docs/en/agent-sdk/streaming-vs-single-mode
/// https://code.claude.com/docs/en/agent-sdk/user-input
@MainActor final class ClaudeSession: AgentSession {
    private let link: RPCLink
    private let directory: String
    private let emit: (AgentEvent) -> Void
    private enum Phase { case fresh, connecting, idle, working, stopping, closed }
    private var phase = Phase.fresh
    private let initializeID = UUID().uuidString
    private let interruptID = UUID().uuidString
    private var sessionID: String?
    private var started = false
    private var queued = [String]()
    private var prompts = [String]()
    private var echoedPrompts = Set<String>()
    private var waitingForReply: Task<Void, Never>?
    private var seenRequests = Set<String>()
    private var requests = [String: Request]()
    private var seenTools = Set<String>()
    private var paths = [String: String]()
    private var reported = Set<String>()
    private var seenResults = Set<String>()
    private var block = ""
    private var nextBlock = true
    private var assistantError: String?

    init(link: RPCLink, directory: String, emit: @escaping (AgentEvent) -> Void) {
        self.link = link
        self.directory = directory
        self.emit = emit
    }

    func start(_ prompt: String) {
        guard phase == .fresh else { return }
        guard directory.hasPrefix("/") else { fail("Claude Code 工作目录需要绝对路径。"); return }
        phase = .connecting
        queued = [prompt]
        link.onMessage = { [weak self] in self?.receive($0) }
        link.onExit = { [weak self] reason in
            guard let self else { return }
            if self.phase == .stopping { self.stopped() }
            else { self.fail("Claude Code 已退出。\(reason)") }
        }
        do {
            try link.launch(["-p", "--verbose", "--input-format", "stream-json",
                             "--output-format", "stream-json", "--include-partial-messages",
                             "--permission-mode", "manual", "--permission-prompts", "host",
                             "--permission-prompt-tool", "stdio", "--replay-user-messages"])
        } catch {
            fail("无法启动 Claude Code。\(error.localizedDescription)")
            return
        }
        link.send(["type": "control_request", "request_id": initializeID,
                   "request": ["subtype": "initialize", "hooks": Object()] as Object])
    }

    func send(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        switch phase {
        case .connecting: queued.append(text); return
        case .idle: phase = .working
        case .working: emit(.progress("正在向 Claude Code 补充要求"))
        default: return
        }
        let id = UUID().uuidString.lowercased()
        prompts.append(id)
        // Submit as user text, without CLI slash-command or @path expansion.
        link.send(["type": "user", "uuid": id, "client_composed": true, "origin": ["kind": "human"],
                   "parent_tool_use_id": NSNull(), "session_id": sessionID ?? "",
                   "message": ["role": "user", "content": text]])
    }

    func interrupt() {
        switch phase {
        case .connecting, .idle: stopped()
        case .working:
            phase = .stopping
            waitingForReply?.cancel()
            withdrawAll()
            link.send(["type": "control_request", "request_id": interruptID,
                       "request": ["subtype": "interrupt"]])
        default: break
        }
    }

    private func stopped() {
        close()
        emit(.stopped)
    }

    func close() {
        guard phase != .closed else { return }
        phase = .closed
        waitingForReply?.cancel()
        link.onMessage = nil
        link.onExit = nil
        queued.removeAll()
        withdrawAll()
        link.close()
    }

    private func fail(_ reason: String) {
        guard phase != .closed else { return }
        close()
        let lower = reason.lowercased()
        if ["not logged in", "please run /login", "authentication_error", "authentication failed",
            "unauthorized", "invalid api key", "oauth token", "401"].contains(where: lower.contains) {
            emit(.failed("Claude Code 登录失效或尚未登录，请先在终端运行 claude auth login，再重试。"))
        } else {
            emit(.failed(String(scrub(reason).prefix(500))))
        }
    }

    private func safeMode(_ message: Object) -> Bool {
        guard let mode = (message["permissionMode"] ?? message["permission_mode"]) as? String else { return true }
        guard ["default", "manual", "plan"].contains(mode) else {
            fail("Claude Code 返回了非人工审批模式，已断开会话。")
            return false
        }
        return true
    }

    private func controlResponse(_ response: Object) {
        let id = response["request_id"] as? String
        let success = response["subtype"] as? String == "success"
        if id == initializeID, phase == .connecting {
            guard success, let payload = response["response"] as? Object else {
                fail("Claude Code 初始化失败。\(response["error"] as? String ?? "请检查命令行版本。")")
                return
            }
            guard safeMode(payload) else { return }
            phase = .idle
            let prompt = queued.joined(separator: "\n")
            queued.removeAll()
            send(prompt)
        } else if id == interruptID, phase == .stopping {
            if success { stopped() }
            else { fail("Claude Code 未确认中断，已断开本机进程。请核对文件和外部操作。") }
        }
    }

    private func begin() {
        guard !started, phase == .working else { return }
        waitingForReply?.cancel()
        started = true
        emit(.started)
    }

    private func receive(_ frame: Object) {
        guard phase != .closed, let type = frame["type"] as? String else { return }
        if let id = frame["session_id"] as? String, !id.isEmpty {
            if let sessionID, sessionID != id { return }
            if sessionID == nil, phase == .working {
                sessionID = id
                emit(.ready(id))
            }
        }
        switch type {
        case "control_response":
            if let response = frame["response"] as? Object { controlResponse(response) }
            return
        case "control_cancel_request":
            if let id = frame["request_id"] as? String {
                seenRequests.insert(id)
                withdraw(id)
            }
            return
        case "control_request": handleRequest(frame); return
        case "result" where phase == .stopping: stopped(); return
        case "result" where phase == .connecting: fail(resultError(frame)); return
        default: break
        }
        guard phase == .working else { return }
        let parent = frame["parent_tool_use_id"] as? String
        let message = frame["message"] as? Object
        let blocks = message?["content"] as? [Object] ?? []
        switch type {
        case "system":
            guard safeMode(frame) else { return }
            switch frame["subtype"] as? String {
            case "init": begin()
            case "api_retry": emit(.progress("Claude Code 正在重试连接"))
            case "permission_denied": emit(.progress("Claude Code 已拒绝一项工具操作"))
            case "task_started": emit(.progress("Claude Code 已启动子任务"))
            case "status" where frame["status"] as? String == "compacting":
                emit(.progress("Claude Code 正在整理会话上下文"))
            default: break
            }
        case "stream_event" where parent == nil:
            guard let event = frame["event"] as? Object else { return }
            begin()
            stream(event)
        case "assistant":
            begin()
            if parent == nil, frame["error"] is String || frame["is_api_error_message"] as? Bool == true {
                assistantError = (frame["error"] as? String ?? "API 请求失败") + " " + (blocks.first?["text"] as? String ?? "")
                return
            }
            for item in blocks {
                if item["type"] as? String == "tool_use" { tool(item) }
                if parent == nil, item["type"] as? String == "text", let text = item["text"] as? String {
                    append(text, snapshot: true)
                }
            }
        case "user":
            if let id = frame["uuid"] as? String, prompts.contains(id) {
                echoedPrompts.insert(id)
                begin()
            }
            for item in blocks where item["type"] as? String == "tool_result" { toolResult(item) }
        case "result" where parent == nil:
            if let id = frame["uuid"] as? String, !seenResults.insert(id).inserted { return }
            finish(frame)
        default: break
        }
    }

    private func stream(_ event: Object) {
        switch event["type"] as? String {
        case "message_start": nextBlock = true
        case "content_block_start":
            guard let item = event["content_block"] as? Object else { return }
            switch item["type"] as? String {
            case "text":
                nextBlock = true
                if let text = item["text"] as? String { append(text, snapshot: false) }
            case "thinking": emit(.progress("正在分析任务"))
            case "tool_use": tool(item)
            default: break
            }
        case "content_block_delta":
            if let delta = event["delta"] as? Object, delta["type"] as? String == "text_delta",
               let text = delta["text"] as? String { append(text, snapshot: false) }
        default: break
        }
    }

    // A completed assistant block repeats the streamed tokens. Emit only the
    // suffix, while still supporting providers which omit partial messages.
    private func append(_ text: String, snapshot: Bool) {
        guard !text.isEmpty else { return }
        if snapshot, !nextBlock, text.hasPrefix(block) {
            let suffix = String(text.dropFirst(block.count))
            if !suffix.isEmpty { emit(.delta(suffix)) }
            block = text
            return
        }
        if nextBlock || snapshot {
            if !block.isEmpty { emit(.delta("\n\n")) }
            block = ""
            nextBlock = false
        }
        block += text
        emit(.delta(text))
    }

    private func resultError(_ frame: Object) -> String {
        let errors = (frame["errors"] as? [String])?.first
        let detail = assistantError ?? errors ?? frame["result"] as? String ?? frame["subtype"] as? String
        let status = (frame["api_error_status"] as? Int).map { "HTTP \($0) " } ?? ""
        return "Claude Code 请求失败。\(status)\(detail ?? "请检查登录状态和命令行版本。")"
    }

    private func finish(_ frame: Object) {
        guard frame["subtype"] as? String == "success", frame["is_error"] as? Bool != true,
              !(frame["api_error_status"] is Int), assistantError == nil else { fail(resultError(frame)); return }
        // Claude can merge corrections into one response or start a separate
        // turn. Never replay any user message just because a result raced it.
        if let ids = frame["user_message_uuids"] as? [String] {
            guard !Set(ids).isDisjoint(with: prompts) else { return }
            prompts.removeAll { ids.contains($0) }
        } else if let id = frame["user_message_uuid"] as? String {
            guard let last = prompts.firstIndex(of: id) else { return }
            prompts.removeFirst(last + 1)
        } else {
            // Legacy results can race the CLI reading our next stdin frame.
            // A zero queue count alone does not acknowledge that follow-up.
            let waiting = max(0, frame["queued_turn_count"] as? Int ?? 0)
            let limit = max(0, prompts.count - waiting)
            let acknowledged = prompts.prefix(limit).enumerated().prefix {
                $0.offset == 0 || echoedPrompts.contains($0.element)
            }.count
            prompts.removeFirst(acknowledged)
        }
        echoedPrompts.formIntersection(prompts)
        waitingForReply?.cancel()
        let result = frame["result"] as? String ?? block
        withdrawAll()
        paths.removeAll()
        seenTools.removeAll()
        started = false
        block = ""
        nextBlock = true
        if prompts.isEmpty {
            phase = .idle
            emit(.done(result))
        } else {
            emit(.progress("等待 Claude Code 处理补充要求"))
            // A UserPromptSubmit hook can drop a mid-turn message without a
            // result. Don't leave the task working forever in that case.
            waitingForReply = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(55)) } catch { return }
                self?.fail("Claude Code 未确认补充要求，已断开。请核对结果。")
            }
        }
    }

    private func tool(_ item: Object) {
        guard let id = item["id"] as? String, let name = item["name"] as? String else { return }
        if ["Write", "Edit", "MultiEdit", "NotebookEdit"].contains(name), let input = item["input"] as? Object,
           let path = (input["file_path"] ?? input["notebook_path"]) as? String, !path.isEmpty {
            paths[id] = path
        }
        guard seenTools.insert(id).inserted else { return }
        let progress = ["Write": "正在准备写入文件", "Edit": "正在准备修改文件", "NotebookEdit": "正在准备修改笔记本",
                        "Read": "正在读取文件", "Glob": "正在查找文件", "Grep": "正在搜索项目",
                        "WebSearch": "正在检索网页", "WebFetch": "正在获取网页", "Bash": "正在处理命令",
                        "AskUserQuestion": "Claude Code 准备提问"]
        emit(.progress(progress[name] ?? "Claude Code 正在调用工具"))
    }

    private func toolResult(_ item: Object) {
        guard let id = item["tool_use_id"] as? String else { return }
        let path = paths.removeValue(forKey: id)
        if item["is_error"] as? Bool == true {
            emit(.progress("工具未成功，等待 Claude Code 处理"))
        } else if let path, reported.insert(path).inserted {
            emit(.file(path))
        }
    }

    // MARK: Single-use decisions and multi-question forms

    private struct Request {
        let toolID: String?
        let input: Object
        var pending: [Pending]
        var answers = [String: String]()
    }

    private func handleRequest(_ frame: Object) {
        guard let id = frame["request_id"] as? String, !id.isEmpty,
              seenRequests.insert(id).inserted else { return }
        guard let data = frame["request"] as? Object, data["subtype"] as? String == "can_use_tool" else {
            link.send(["type": "control_response", "response": ["subtype": "error", "request_id": id,
                                                                 "error": "Unsupported control request"]])
            return
        }
        guard phase == .working, let name = data["tool_name"] as? String, !name.isEmpty,
              let input = data["input"] as? Object else { deny(id); return }
        begin()
        let toolID = data["tool_use_id"] as? String
        if let toolID { tool(["id": toolID, "name": name, "input": input]) }
        let pending: [Pending]
        if name == "AskUserQuestion" {
            guard let questions = questions(input) else {
                deny(id)
                emit(.progress("已拒绝敏感或无法展示的问题，请勿提供密码或密钥。"))
                return
            }
            pending = questions
        } else {
            guard !input.isEmpty, let bytes = try? JSONSerialization.data(withJSONObject: input,
                 options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]) else { deny(id); return }
            let detail = "工具  \(name)\n工作目录  \(directory)\n" + String(decoding: bytes, as: UTF8.self)
            pending = [Pending(id: UUID().uuidString, kind: .permission, title: "允许 Claude Code 执行这次操作？",
                               detail: detail, options: [])]
        }
        requests[id] = Request(toolID: toolID, input: input, pending: pending)
        for prompt in pending where requests[id] != nil { emit(.pending(prompt)) }
    }

    private func questions(_ input: Object) -> [Pending]? {
        guard let fields = input["questions"] as? [Object], !fields.isEmpty else { return nil }
        var seen = Set<String>()
        var pending = [Pending]()
        for field in fields {
            guard let text = field["question"] as? String, !text.isEmpty, seen.insert(text).inserted,
                  field["isSecret"] as? Bool != true, field["is_secret"] as? Bool != true else { return nil }
            let choices = field["options"] as? [Object] ?? []
            let labels = choices.compactMap { $0["label"] as? String }
            guard labels.count == choices.count else { return nil }
            var lines = choices.compactMap { choice -> String? in
                guard let label = choice["label"] as? String, let hint = choice["description"] as? String,
                      !hint.isEmpty else { return nil }
                return label + "  " + hint
            }
            if field["multiSelect"] as? Bool == true { lines.insert("多选时请在回答中用英文逗号分隔。", at: 0) }
            let detail = lines.joined(separator: "\n")
            let visible = ([text, detail] + labels).joined(separator: "\n")
            guard visible.range(of: #"(?i)密码|密钥|口令|验证码|私钥|password|passphrase|api[ _-]?key|access[ _-]?token|secret"#,
                                options: .regularExpression) == nil else { return nil }
            pending.append(Pending(id: UUID().uuidString, kind: .question, title: text, detail: detail, options: labels))
        }
        return pending
    }

    func answer(id: String, value: String) {
        guard phase == .working, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let key = requests.first(where: { $0.value.pending.contains(where: { $0.id == id }) })?.key,
              var request = requests[key], let index = request.pending.firstIndex(where: { $0.id == id }) else { return }
        let prompt = request.pending.remove(at: index)
        var input = request.input
        switch prompt.kind {
        case .permission:
            guard value == "allow" || value == "deny" else { return }
        case .question:
            request.answers[prompt.title] = value
            input = ["questions": request.input["questions"] ?? [], "answers": request.answers]
        }
        requests[key] = request.pending.isEmpty ? nil : request
        emit(.resolved(id))
        guard request.pending.isEmpty, phase == .working else { return }
        if prompt.kind == .permission, value == "deny" {
            if let toolID = request.toolID { paths.removeValue(forKey: toolID) }
            deny(key)
        }
        else { reply(key, ["behavior": "allow", "updatedInput": input]) }
    }

    private func deny(_ id: String) {
        reply(id, ["behavior": "deny", "message": "Permission denied by user or unavailable in Lookout."])
    }

    private func reply(_ id: String, _ body: Object) {
        link.send(["type": "control_response",
                   "response": ["request_id": id, "subtype": "success", "response": body] as Object])
    }

    private func withdraw(_ id: String) {
        guard let request = requests.removeValue(forKey: id) else { return }
        if let toolID = request.toolID { paths.removeValue(forKey: toolID) }
        for prompt in request.pending { emit(.resolved(prompt.id)) }
    }
    private func withdrawAll() {
        for id in Array(requests.keys) { withdraw(id) }
    }
}
