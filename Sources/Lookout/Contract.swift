import Foundation

typealias Object = [String: Any]
enum Engine: String, CaseIterable, Codable, Identifiable {
    case codex, antigravity, claude, opencode, cursor, muse, grokbot
    var bundleID: String? {
        switch self {
        case .muse: return "com.meta.endo"
        case .grokbot: return "com.anysphere.sand"
        default: return nil
        }
    }
    var desktop: Bool { bundleID != nil }
    var id: String { rawValue }
    var name: String {
        switch self {
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .claude: return "Claude Code"
        case .opencode: return "OpenCode"
        case .cursor: return "Cursor"
        case .muse: return "Muse"
        case .grokbot: return "Grok Bot"
        }
    }
    var executable: String {
        switch self {
        case .antigravity: return "agy"
        case .cursor: return "cursor-agent"
        default: return rawValue
        }
    }
    var loginArguments: [String] {
        switch self {
        case .claude, .opencode: return ["auth","login"]
        case .cursor, .codex, .antigravity: return ["login"]
        case .muse, .grokbot: return []
        }
    }
    var example: String {
        switch self {
        case .codex: return "做一个能离线打开的番茄钟，先别发布。"
        case .antigravity: return "写一份番茄钟的测试清单，保存成 Markdown。"
        case .claude: return "设计一个待办清单的交互流程，先给我文字方案。"
        case .opencode: return "写一个随机抽签的小网页，放到当前目录。"
        case .cursor: return "做一个带深色模式的计时器，只在本地运行。"
        case .muse: return "写三个适合介绍语音助手的标题。"
        case .grokbot: return "查三条今天的 AI 新闻，附来源链接。"
        }
    }

    static let version = "0.8.4"
    static var names: String { allCases.map(\.name).joined(separator:"、") }
}
struct Pending {
    enum Kind { case question, permission }
    let id: String
    let kind: Kind
    let title: String
    let detail: String
    let options: [String]
    // only a strictly safe, scoped operation can be voice-approved (default false).
    var voiceSafe: Bool = false
}
enum AgentEvent {
    case ready(String)   // upstream session id
    case started
    case progress(String)
    case delta(String)
    case pending(Pending)
    case resolved(String)
    case file(String)
    case done(String)
    case stopped
    case draftBlocked(String)  // Composer was occupied before any submission attempt.
    case failed(String)
}
@MainActor protocol AgentSession: AnyObject {
    func start(_ prompt: String)
    func send(_ text: String)
    func answer(id: String, value: String) // permission: "allow" (once) / "deny"; question: supplied option or text
    func interrupt()
    func close()
}
@MainActor protocol RPCLink: AnyObject {
    var onMessage: ((Object) -> Void)? { get set }
    var onExit: ((String) -> Void)? { get set }
    func launch(_ arguments: [String]) throws
    func send(_ message: Object)
    func close()
}
