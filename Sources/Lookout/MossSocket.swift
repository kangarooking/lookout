import AppKit
import Foundation

@MainActor
protocol MossTransport: AnyObject {
    func open(key: String, receive: @escaping (Object) -> Void, audio: @escaping (Data) -> Void,
              end: @escaping (String) -> Void)
    func send(_ event: Object)
    func sendPCM(_ data: Data)
    func sendShared(_ data: Data, from source: ShareSource, written: (@MainActor () -> Void)?) -> Bool
    func sendSnapshot(_ event: Object) -> Bool
    func discardShared(_ source: ShareSource)
    func close()
}

extension MossTransport {
    // In-memory transports have no pending writer.
    func sendShared(_ data: Data, from source: ShareSource, written: (@MainActor () -> Void)?) -> Bool {
        sendPCM(data)
        written?()
        return true
    }
    func sendSnapshot(_ event: Object) -> Bool { send(event); return true }
    func discardShared(_ source: ShareSource) {}
}

// One instance per connection. All outgoing messages share a single ordered writer.
@MainActor
final class MossSocket: MossTransport {
    private static var pendingHangups = 0
    private static var afterHangups: (() -> Void)?
    private var closeTimeout: Timer?

    static func waitForHangups(_ completion: @escaping () -> Void) -> Bool {
        guard pendingHangups > 0 else { return false }
        afterHangups = completion
        return true
    }

    private var task: URLSessionWebSocketTask?
    private struct Outgoing {
        let message: URLSessionWebSocketTask.Message
        let source: ShareSource?
        let written: (@MainActor () -> Void)?
    }
    private var pending: [Outgoing] = []
    private var writing = false
    private var closing = false
    private var attached = false
    private var onEnd: ((String) -> Void)?
    private let session = URLSession(configuration: .ephemeral)

    func open(key: String, receive: @escaping (Object) -> Void, audio: @escaping (Data) -> Void,
              end: @escaping (String) -> Void) {
        var request = URLRequest(url: URL(string: "wss://api.mosi.cn/v1/realtime?model=moss-live-1.1")!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        let socket = session.webSocketTask(with: request)
        task = socket
        onEnd = end
        socket.resume()
        send(["action": "attach_session", "memory_scope": "session", "delegation": ["type": "none"]])
        Task { [weak self] in
            do {
                while self?.task === socket {
                    let message = try await socket.receive()
                    guard let self, self.task === socket else { return }
                    switch message {
                    case .data(let data):
                        if !self.closing { audio(data) }
                    case .string(let text):
                        guard let event = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object
                        else { self.finish("MOSS 消息格式异常"); return }
                        let action = event["action"] as? String
                        if action == "session_attached" { self.attached = true }
                        if action == "session.closed" {
                            self.finish("MOSS 会话已结束，请重新连接")
                            return
                        }
                        if !self.closing { receive(event) }
                    @unknown default:
                        self.finish("MOSS 返回了未知消息类型")
                        return
                    }
                }
            } catch { self?.failed() }
        }
    }

    func send(_ event: Object) {
        guard !closing, task != nil else { return }
        guard JSONSerialization.isValidJSONObject(event),
              let bytes = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else {
            finish("MOSS 请求参数格式有误")
            return
        }
        enqueue(.string(String(decoding: bytes, as: UTF8.self)))
    }

    func sendPCM(_ data: Data) {
        guard !closing, task != nil else { return }
        enqueue(.data(data))
    }

    func sendShared(_ data: Data, from source: ShareSource, written: (@MainActor () -> Void)?) -> Bool {
        // Preserve headroom for voice and shut-off controls on slow links.
        guard !closing, task != nil, pending.count < 40 else { return false }
        enqueue(.data(data), source:source, written:written)
        return true
    }

    func sendSnapshot(_ event: Object) -> Bool {
        guard !closing, task != nil, pending.count < 40,
              let data = try? JSONSerialization.data(withJSONObject:event, options:[.withoutEscapingSlashes]) else { return false }
        enqueue(.string(String(decoding:data,as:UTF8.self)), source:.snapshot)
        return true
    }

    func discardShared(_ source: ShareSource) {
        pending.removeAll { $0.source == source }
    }

    private func enqueue(_ message: URLSessionWebSocketTask.Message, source: ShareSource? = nil,
                         written: (@MainActor () -> Void)? = nil) {
        // Never replay minutes of delayed speech, especially an old confirmation.
        guard pending.count < 75 else { finish("网络延迟过高，已停止语音监听"); return }
        pending.append(Outgoing(message:message, source:source, written:written))
        guard !writing, let socket = task else { return }
        writing = true
        Task {
            defer { writing = false }
            do {
                while task === socket, !pending.isEmpty {
                    let next = pending.removeFirst()
                    try await socket.send(next.message)
                    if !closing, task === socket { next.written?() }
                }
            } catch { failed() }
        }
    }

    private func failed() {
        let status = (task?.response as? HTTPURLResponse)?.statusCode
        switch status {
        case 401, 403: finish("MOSS 鉴权失败，请检查 API Key 及权限")
        case 402: finish("MOSS 账户可用额度不足")
        case 429: finish("MOSS 暂无可用会话，请稍后重试")
        default: finish("MOSS 连接中断，请检查网络、API Key 和账户余额")
        }
    }

    func close() {
        guard task != nil, !closing else { return }
        onEnd = nil
        closing = true
        pending.removeAll()
        guard attached else { finish(""); return }
        Self.pendingHangups += 1
        // Keep the original deadline even if AppKit enters its modal quit loop.
        let timer = Timer(timeInterval: 5, repeats: false) { [self] _ in
            MainActor.assumeIsolated { finish("") }
        }
        closeTimeout = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        enqueue(.string(#"{"action":"session.close"}"#))
    }

    private func finish(_ reason: String) {
        guard let socket = task else { return }
        task = nil
        pending.removeAll()
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        if let closeTimeout {
            closeTimeout.invalidate()
            self.closeTimeout = nil
            Self.pendingHangups -= 1
            if Self.pendingHangups == 0 {
                let ready = Self.afterHangups
                Self.afterHangups = nil
                ready?()
            }
        }
        let callback = onEnd
        onEnd = nil
        callback?(reason)
    }
}
