import AppKit
import ApplicationServices

/// Local turn identity is never sent to a desktop chat.
struct DesktopRequest: Equatable, Sendable {
    let task: String
    let tag: String
    let wire: String

    init(task:String, text:String, nonce:String = UUID().uuidString) {
        self.task = task
        tag = task + "-" + nonce
        wire = text
    }

    static func problem(_ prompt:String, for engine:Engine) -> String? {
        let request = Self(task:"000000",text:prompt)
        if prompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { return "任务内容为空。" }
        if prompt.contains("\0") { return "任务中含有无法发送的字符。" }
        if engine == .grokbot, request.wire.utf16.count > 1000 { return "Grok Bot 的桌面链接最多 1000 字符，请缩短任务内容。" }
        if request.wire.utf16.count > 8000 { return "桌面助手的任务过长，请分段发送。" }
        return nil
    }
    // Grok's prompt links accept a single line. The source task is kept intact in Lookout.
    var linkText:String { wire.components(separatedBy:.newlines).joined(separator:" ") }
    var deepLink: URL? {
        guard wire.utf16.count <= 1000,
              let query = linkText.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"))
        else { return nil }
        return URL(string:"grokbot://app/v1/prompt?text=" + query)
    }

    func matchesInput(_ actual:String, engine:Engine) -> Bool {
        func normalized(_ s:String)->String {
            s.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\u{00a0}",with:" ").trimmingCharacters(in:.newlines)
        }
        let a = normalized(actual), b = normalized(wire)
        if a == b { return true }
        guard engine == .grokbot else { return false }
        return a.split(whereSeparator: { $0.isWhitespace }) == b.split(whereSeparator: { $0.isWhitespace })
    }

    /// Only the message-preview step in the Grok client. No system dialogs,
    /// tool requests or general approval/permission prompts are eligible.
    func isPreview(title:String, source:String, preview:String, buttons:[String], bot:String) -> Bool {
        guard !bot.isEmpty, matchesInput(preview,engine:.grokbot) else { return false }
        let labels=buttons.sorted()
        if title == "要为\(bot)添加消息吗？" || title == "要为 \(bot) 添加消息吗？" {
            return source == "此消息来自一个链接" && labels == ["取消","确认"].sorted()
        }
        return title == "Add message to \(bot)?" && source == "This message came from a link" && labels == ["Cancel","Confirm"].sorted()
    }

    func matchesEcho(_ body: String, engine: Engine) -> Bool {
        if matchesInput(body, engine: engine) { return true }
        // WebKit may divide a paragraph into several accessible text runs.
        return body.split(whereSeparator: { $0.isWhitespace }) == wire.split(whereSeparator: { $0.isWhitespace })
    }
}

struct DesktopFailure: LocalizedError {
    let errorDescription:String?
    let draftBlocked: Bool
    init(_ reason: String, draftBlocked: Bool = false) {
        errorDescription = reason
        self.draftBlocked = draftBlocked
    }
}

@MainActor protocol DesktopTransport: AnyObject {
    func submit(_ request:DesktopRequest) async throws
    func poll(_ request:DesktopRequest) async throws -> DesktopUpdate
}

/// One clock per submitted turn. Losing access to the original log is not
/// evidence of a failed send. Give it time to return without another click.
struct DesktopWait {
    let start:Double
    private var visibleSince:Double
    private var hiddenSince:Double?
    private var announced = false
    init(start:Double) { self.start = start; visibleSince = start }

    mutating func progress(now:Double, unavailable:Bool, acknowledged:Bool) throws -> String? {
        if unavailable {
            hiddenSince = hiddenSince ?? now
            guard now - (hiddenSince ?? now) < 90 else {
                throw DesktopFailure("暂时看不到原对话，已停止跟进。请在原应用核对结果。")
            }
        } else if hiddenSince != nil {
            visibleSince = now
            hiddenSince = nil
        }
        if !unavailable && !acknowledged && now - visibleSince > 24 {
            throw DesktopFailure("没有确认消息送达，请核对原窗口。本次未重发。")
        }
        if now - start > 900 { throw DesktopFailure("等待结果超时，原应用可能仍在工作，请在原窗口核对。") }
        guard now - start > 42 && !announced else { return nil }
        announced = true
        return unavailable
            ? "暂时读不到原对话，正在等待恢复。可以切回原窗口核对，本次不会重发。"
            : "仍在等待助手回复，若有授权弹窗请在原应用处理。"
    }
}

/// At most one prompt is filled/submitted per turn. Never retry a keypress
/// after an uncertain acknowledgement. Follow-ups stay bound to the same log.
@MainActor final class DesktopChat: AgentSession {
    static var trusted: Bool { AXIsProcessTrusted() }
    static func requestAccess() { MacPermission.requestAccessibility() }
    static func location(_ e:Engine) -> URL? {
        guard let id = e.bundleID else { return nil }
        let conventional = URL(fileURLWithPath:"/Applications/"+e.name+".app")
        for url in [conventional, NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)].compactMap({$0}) {
            if let b = Bundle(url:url), b.bundleIdentifier == id, let path = b.executablePath,
               FileManager.default.isExecutableFile(atPath:path) { return url }
        }
        return nil
    }
    static func open(_ e:Engine) {
        guard let url = location(e) else { return }
        NSWorkspace.shared.openApplication(at:url,configuration:NSWorkspace.OpenConfiguration()) { _,_ in }
    }
    let engine:Engine
    private let emit:(AgentEvent)->Void
    private let transport:DesktopTransport
    private let taskID = String(UUID().uuidString.prefix(6))
    private var closed = false
    private var operation:Task<Void,Never>?
    private var turn = 0
    private let pollMS:Int
    init(engine:Engine,transport:DesktopTransport? = nil,pollMS:Int = 850,emit:@escaping (AgentEvent)->Void) {
        self.engine = engine; self.emit = emit; self.pollMS = pollMS
        self.transport = transport ?? DesktopBridge(engine)
    }
    func start(_ prompt:String) { dispatch(prompt) }
    func send(_ text:String) { dispatch(text) }
    // Desktop chats provide text, never structured authorization requests.
    // A question is a normal reply. A follow-up uses the same verified chat.
    func answer(id:String,value:String) {}
    func interrupt() { guard !closed else { return }; close(); emit(.stopped) }
    func close() {
        closed = true; turn += 1
        operation?.cancel(); operation = nil
    }
    private func dispatch(_ text:String) {
        guard !closed, operation == nil else { return }
        if let problem = DesktopRequest.problem(text,for:engine) { emit(.failed(problem)); return }
        let request = DesktopRequest(task:taskID,text:text)
        turn += 1
        let generation = turn
        let transport = self.transport
        operation = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await transport.submit(request)
                try Task.checkCancellation()
                guard generation == self.turn else { return }
                emit(.ready(request.tag))
                var acknowledged = false
                var wait = DesktopWait(start:ProcessInfo.processInfo.systemUptime)
                while !Task.isCancelled {
                    let update = try await transport.poll(request)
                    try Task.checkCancellation()
                    guard generation == self.turn else { return }
                    if update.echoed && !acknowledged {
                        acknowledged = true
                        emit(.started)
                    }
                    if acknowledged, update.echoed, !update.unavailable, let result = update.reply, !result.isEmpty {
                        operation = nil
                        emit(.done(result))
                        return
                    }
                    if let hint = try wait.progress(now:ProcessInfo.processInfo.systemUptime,
                                                    unavailable:update.unavailable, acknowledged:acknowledged) {
                        emit(.progress(hint))
                    }
                    try await Task.sleep(for:.milliseconds(pollMS))
                }
            } catch {
                guard !Task.isCancelled, generation == self.turn else { return }
                operation = nil
                if let failure = error as? DesktopFailure, failure.draftBlocked, let reason = failure.errorDescription {
                    emit(.draftBlocked(reason))
                } else {
                    emit(.failed((error as? DesktopFailure)?.errorDescription ?? "桌面应用连接中断。请检查登录和辅助功能权限。"))
                }
            }
        }
    }
}
