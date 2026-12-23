import AppKit
import ApplicationServices
import OSLog

// UI work is confined to a single application. No clipboard, global keystrokes,
// screen capture or polling of the user's other conversations.
@MainActor final class DesktopBridge: DesktopTransport {
    private static var preparing = false
    private let engine: Engine
    private let channel: DesktopWindow
    init(_ engine:Engine) { self.engine = engine; channel = DesktopWindow(engine) }

    func submit(_ request:DesktopRequest) async throws {
        guard let appURL = DesktopChat.location(engine), DesktopChat.trusted else {
            throw DesktopFailure("请确认已安装应用并为语音监工开启辅助功能权限。")
        }
        if engine == .grokbot && !CGPreflightPostEventAccess() {
            throw DesktopFailure("未获得模拟按键权限。请在「设置 → 权限」检查辅助功能，未发送。")
        }
        // Serialise only the brief window interaction. Both assistants can
        // work concurrently as soon as their own messages are delivered.
        for _ in 0..<120 where Self.preparing { try await Task.sleep(for:.milliseconds(125)) }
        guard !Self.preparing else { throw DesktopFailure("另一个窗口还在准备发送，请稍后再试。") }
        Self.preparing = true
        defer { Self.preparing = false }
        try Task.checkCancellation()
        let config = NSWorkspace.OpenConfiguration()
        let app = try await NSWorkspace.shared.openApplication(at:appURL,configuration:config)
        guard app.bundleIdentifier == engine.bundleID, !app.isTerminated else { throw DesktopFailure("应用身份不匹配，未发送。") }
        _ = app.activate(options:[])
        let pid = app.processIdentifier
        var ready = false
        for _ in 0..<35 {
            try await Task.sleep(for:.milliseconds(200))
            if try await channel.prepare(pid:pid) { ready = true; break }
        }
        guard ready else { throw DesktopFailure("请登录并在 "+engine.name+" 打开一个助手对话，保留一个聊天窗口。") }
        try Task.checkCancellation()
        if engine == .grokbot {
            // An ID-less link can only populate the configured primary Bot.
            // A missing primary Bot or a draft must never cause a blind Return.
            guard let url = request.deepLink else { throw DesktopFailure("请缩短 Grok Bot 的任务。") }
            let opened = try await NSWorkspace.shared.open([url],withApplicationAt:appURL,configuration:config)
            guard opened.processIdentifier == pid else { throw DesktopFailure("Grok Bot 窗口已变化，未提交。") }
        } else {
            try await channel.write(request)
        }
        let until = ProcessInfo.processInfo.systemUptime + 13
        repeat {
            try await Task.sleep(for:.milliseconds(105))
            if try await channel.submitIfVerified(request) { return }
        } while ProcessInfo.processInfo.systemUptime < until
        throw await channel.issue()
    }

    func poll(_ request:DesktopRequest) async throws -> DesktopUpdate {
        try await channel.poll(request)
    }
}

/// AXWindows is scoped to the current Space in some desktop clients. A
/// missing window list permits a read of the original binding, never a
/// search for a replacement window. Sending still requires the foreground.
enum DesktopBindingCheck {
    case verified, background, unavailable, changed

    static func resolve<Node>(listed:[Node]?, bound:Node, same:(Node,Node)->Bool,
                              retained:()->Self, inspect:()->Self) -> Self {
        if let listed, !listed.isEmpty {
            guard listed.count == 1 else { return .unavailable }
            guard same(listed[0],bound) else { return .changed }
            return inspect()
        }
        // Some WebKit elements omit AXWindow. In that case revalidate the
        // original window's own tree, even if AXWindows did not list it.
        let direct = retained()
        let result = direct == .unavailable ? inspect() : direct
        return result == .verified ? .background : result
    }

    static func retained(logAttached:Bool?, headingAttached:Bool?, bot:String?,
                         currentBot:@autoclosure ()->String) -> Self {
        guard let logAttached else { return .unavailable }
        guard logAttached else { return .changed }
        guard let bot else { return .verified }
        guard let headingAttached else { return .unavailable }
        guard headingAttached else { return .changed }
        let active = currentBot()
        if active.isEmpty && !bot.isEmpty { return .unavailable }
        return active == bot ? .verified : .changed
    }
}

/// AX queries may block a slow desktop app. Keep them off the audio/UI thread.
actor DesktopWindow {
    let engine:Engine
    init(_ engine:Engine) { self.engine = engine }
    private typealias Element = AXUIElement
    private struct View {
        let window:Element
        let composer:Element
        let log:Element
        let heading:Element?
        let bot:String
        let buttons:[Element]
        let generating:Bool
    }
    private var pid:pid_t = 0
    private var app:Element?
    private var bound:View?
    private var prepared:View?
    private enum Step:String {
        case preparing, waitingForLink, preview, addingText, waitingForFocus, checkingText, checkingHistory, checkingSend, submitted, echoed, replied, hidden, draft
    }
    private let log = Logger(subsystem:"cn.lookout.agent",category:"Desktop")
    private var step:Step = .preparing
    private var acceptedPreview=false
    private func mark(_ next:Step) {
        guard next != step else { return }
        step = next
        log.notice("agent=\(self.engine.rawValue,privacy:.public) stage=\(next.rawValue,privacy:.public)")
    }
    func issue() -> DesktopFailure {
        switch step {
        case .waitingForLink where emptyFillers:
            return DesktopFailure("Grok Bot 没有填入任务。请清空主 Bot 输入框里残留的空白后重试。尚未发送。", draftBlocked:true)
        case .waitingForLink: return DesktopFailure("Grok Bot 没有填入任务，请打开主 Bot 对话，确认已登录并设置主 Bot。这次没有发送。")
        case .preview, .addingText: return DesktopFailure("Grok Bot 还停在添加消息的预览，未发送。请在原窗口核对这条消息。")
        case .waitingForFocus, .hidden: return DesktopFailure("发送时未能定位前台对话。请保持目标窗口在当前桌面，并核对草稿。这次没有发送。")
        case .checkingHistory: return DesktopFailure("暂时无法确认原对话的消息列表。请核对输入框，本次未发送。")
        case .checkingSend: return DesktopFailure("当前对话的发送按钮不可用，请等助手空闲后核对输入框。这次没有发送。")
        default: return DesktopFailure("输入框里的文字和本次任务不一致，未发送。请在原应用核对内容。")
        }
    }
    private struct RowID: Hashable {
        let item:Element
        static func == (a:Self,b:Self) -> Bool { CFEqual(a.item,b.item) }
        func hash(into hasher:inout Hasher) { hasher.combine(CFHash(item)) }
    }
    private var baseline = Set<RowID>()
    private var activeTag:String?
    private var turn = DesktopTurn<RowID>()
    private var lastReply:(row:Element, body:String)?
    private var emptyFillers = false
    private var seenEcho = false
    private let changed = DesktopFailure("聊天窗口或对话已切换，已停止跟进。请在原应用核对结果。")
    private let draft = DesktopFailure("对话框中有草稿或无法核对输入内容，已保留原状。请处理后重试。")

    private func attr(_ item:Element, _ name:String) -> CFTypeRef? {
        var result:CFTypeRef?
        guard AXUIElementCopyAttributeValue(item,name as CFString,&result) == .success else { return nil }
        return result
    }
    private func children(_ item:Element) -> [Element] { attr(item,"AXChildren") as? [Element] ?? [] }
    private func role(_ item:Element) -> String { attr(item,"AXRole") as? String ?? "" }
    private func same(_ a:Element,_ b:Element) -> Bool { CFEqual(a,b) }
    private func label(_ el:Element)->String {
        for key in ["AXTitle","AXDescription","AXValue"] {
            if let s=attr(el,key) as? String, !s.isEmpty {return s.trimmingCharacters(in:.whitespacesAndNewlines)}
        }
        return ""
    }
    private func matches(_ a:View, _ b:View) -> Bool {
        guard same(a.window,b.window),same(a.log,b.log),a.bot == b.bot else { return false }
        if let h = a.heading { return b.heading.map { same(h,$0) } == true }
        return true
    }
    private func view() -> View? {
        guard let app, let windows = attr(app,"AXWindows") as? [Element] else { return nil }
        let list = windows.filter { attr($0,"AXSubrole") as? String == "AXStandardWindow" }
        guard list.count == 1, let window = list.first else { return nil }
        return view(in:window)
    }
    private func view(in window:Element) -> View? {
        var areas=[Element](), logs=[Element](), headings=[Element]()
        var buttons=[Element](), generating=false
        var nodes = 0, blocked = false
        func walk(_ item:Element, _ depth:Int, _ web:Bool) {
            guard !blocked, depth < 30, nodes < 900 else { blocked = true; return }
            nodes += 1
            let type = role(item)
            if ["AXSheet","AXDialog"].contains(type) { blocked = true; return }
            if web && attr(item,"AXSubrole") as? String == "AXApplicationLog" {
                logs.append(item)
                return // do not enumerate pre-existing messages while discovering the UI
            }
            if web, type == "AXButton" {
                let name = label(item).lowercased()
                if ["发送","发送消息","send","send message","send prompt"].contains(name) { buttons.append(item) }
                if ["stop generating","stop responding","stop streaming","stop response","stop","interrupt",
                    "停止生成","停止回复","停止回答","停止输出","取消生成","停止","中断"].contains(name) {
                    generating = true
                }
                if classes(item).contains("sand-prompt-send"),
                   !["发起语音聊天","start voice chat","发送","发送消息","send","send prompt","send message","start voice mode"].contains(name) {
                    generating = true
                }
                return
            }
            if web, type == "AXTextArea" { areas.append(item); return }
            if web, type == "AXHeading" { headings.append(item); return }
            guard ["AXWindow","AXSplitGroup","AXGroup","AXWebArea","AXScrollArea","AXUnknown","AXLayoutArea","AXLayoutItem","AXTabGroup"].contains(type) else { return }
            for child in children(item) { walk(child,depth+1, web || type == "AXWebArea") }
        }
        walk(window,0,false)
        guard !blocked, areas.count == 1, logs.count == 1 else { return nil }
        let heading = engine == .grokbot ? headings.first(where:{attr($0,"AXDOMIdentifier") as? String == "sand-conversation-heading"}) ?? headings.first : nil
        return View(window:window,composer:areas[0],log:logs[0],heading:heading,bot:heading.map(label) ?? "",buttons:buttons,generating:generating)
    }
    private func rows(in view:View) -> [Element]? {
        func list(_ parent:Element) -> [Element]? {
            if let items = attr(parent,"AXChildren") as? [Element] { return items }
            // A new chat may have no rows. An AX read failure is different:
            // never let a missing baseline make all older rows look new.
            var count = 0
            guard AXUIElementGetAttributeValueCount(parent,kAXChildrenAttribute as CFString,&count) == .success,
                  count == 0 else { return nil }
            return []
        }
        guard let items = list(view.log) else { return nil }
        if engine == .grokbot, items.count == 1, let container = items.first, role(container) == "AXGroup" {
            return list(container)
        }
        return items
    }
    private func empty(_ item:Element) -> Bool {
        DesktopComposer.blank(value(item))
    }
    private func value(_ item:Element) -> String? {
        guard let text = attr(item,"AXValue") as? String else { return nil }
        return text.replacingOccurrences(of:"\r\n", with:"\n").replacingOccurrences(of:"\u{00a0}",with:" ").trimmingCharacters(in:.newlines)
    }
    func prepare(pid:pid_t) throws -> Bool {
        try Task.checkCancellation()
        if self.pid != pid {
            guard bound == nil else { throw changed }
            self.pid = pid
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root,0.45)
            app = root
        }
        guard let view = view() else { return false }
        if let bound, !matches(bound,view) { throw changed }
        if view.generating { throw DesktopFailure("助手还在回复，尚未发送。请等当前回复结束后再试。") }
        try verifyLastReply(in:view)
        guard let existing=value(view.composer) else { return false }
        guard DesktopComposer.blank(existing) else {
            mark(.draft)
            throw DesktopFailure("\(engine.name) 输入框有草稿，已保留，任务未发出。请先移走草稿，再说“重派刚才的任务”。", draftBlocked:true)
        }
        emptyFillers = !existing.isEmpty
        acceptedPreview = false
        mark(engine == .grokbot ? .waitingForLink : .preparing)
        prepared = view; activeTag = nil; seenEcho = false
        return true
    }
    private func inputMatches(_ item:Element, _ request:DesktopRequest) -> Bool {
        guard let v = value(item) else { return false }
        return request.matchesInput(v,engine:engine)
    }
    private func handlePreview(_ request:DesktopRequest, _ initial:View) throws {
        guard engine == .grokbot, !acceptedPreview, let app, attr(app,"AXFrontmost") as? Bool == true,
              let windows=attr(app,"AXWindows") as? [Element],
              windows.filter({attr($0,"AXSubrole") as? String == "AXStandardWindow"}).count == 1,
              windows.contains(where:{same($0,initial.window)}) else {return}
        var headings=[String](), texts=[String](), buttons=[Element](), budget=100
        var blocked=false
        func visit(_ el:Element,_ web:Bool) {
            budget -= 1
            guard budget>0,!blocked else{blocked=true;return}
            let r=role(el)
            if ["AXSheet","AXDialog","AXTextArea","AXTextField"].contains(r) || attr(el,"AXSubrole") as? String == "AXApplicationLog" {blocked=true;return}
            if web {
                switch r {
                case "AXHeading": headings.append(label(el));return
                case "AXStaticText": texts.append(label(el));return
                case "AXButton": buttons.append(el);return
                case "AXCheckBox": return // never change "Don't show again"
                case "AXGroup","AXScrollArea": break
                default: blocked=true;return
                }
            }
            for c in children(el) { visit(c,web || r=="AXWebArea") }
        }
        visit(initial.window,false)
        guard !blocked,headings.count == 1,texts.count >= 2,buttons.count == 2 else{return}
        mark(.preview)
        // WebKit may expose the checkbox caption separately from its control.
        if texts.count == 3, let last=texts.last, ["不再显示","Don't show again","Don’t show again"].contains(last) { texts.removeLast() }
        guard texts.count == 2 else { return }
        let preview = texts[1]
        guard request.isPreview(title:headings[0],source:texts[0],preview:preview,buttons:buttons.map(label),bot:initial.bot),
              let add=buttons.first(where:{["确认","Confirm"].contains(label($0))}),
              attr(add,"AXEnabled") as? Bool == true else {return}
        try Task.checkCancellation()
        guard attr(app,"AXFrontmost") as? Bool == true else{return}
        acceptedPreview=true
        mark(.addingText)
        _ = AXUIElementPerformAction(add,kAXPressAction as CFString)
    }
    private func focus(_ view:View) -> Bool {
        guard let app, attr(app,"AXFrontmost") as? Bool == true else { return false }
        if attr(view.composer,"AXFocused") as? Bool != true {
            _ = AXUIElementSetAttributeValue(view.composer,"AXFocused" as CFString,kCFBooleanTrue)
        }
        return attr(view.composer,"AXFocused") as? Bool == true
    }
    func write(_ request:DesktopRequest) async throws {
        for _ in 0..<12 {
            try Task.checkCancellation()
            guard engine == .muse, let prepared, let current = view(), matches(prepared,current),
                  same(prepared.composer,current.composer), empty(current.composer) else { throw draft }
            guard focus(current) else { try await Task.sleep(for:.milliseconds(95)); continue }
            try Task.checkCancellation()
            guard empty(current.composer), AXUIElementSetAttributeValue(current.composer,"AXValue" as CFString,request.wire as CFString) == .success else {
                throw DesktopFailure("Muse 输入框不可写，请确认当前为可输入的对话。")
            }
            return
        }
        throw DesktopFailure("请将 Muse 的私人对话窗口置于前台再试。")
    }
    func submitIfVerified(_ request:DesktopRequest) throws -> Bool {
        try Task.checkCancellation()
        guard activeTag == nil, let prepared, let app else { return false }
        guard attr(app,"AXFrontmost") as? Bool == true else { mark(.waitingForFocus);return false }
        guard let current = view() else {
            try handlePreview(request,prepared)
            return false
        }
        if let bound, !matches(bound,current) { throw changed }
        if engine == .muse, !matches(prepared,current) { throw changed }
        if engine == .grokbot {
            guard same(prepared.window,current.window), prepared.bot == current.bot else {
                throw DesktopFailure("Grok Bot 打开的主 Bot 与原对话不同，未发送。请在主 Bot 对话里核对预填文字。")
            }
        }
        guard inputMatches(current.composer, request) else {
            if !empty(current.composer) {mark(.checkingText)}
            return false
        }
        guard focus(current), let focused = attr(app,"AXFocusedUIElement"), CFEqual(focused,current.composer)
        else { mark(.waitingForFocus);return false }
        let enabled = current.buttons.filter { attr($0,"AXEnabled") as? Bool == true }
        guard current.buttons.isEmpty || enabled.count == 1 else {mark(.checkingSend);return false}
        guard let before = rows(in:current) else { mark(.checkingHistory); return false }
        guard !current.generating else { throw DesktopFailure("助手正在回复另一条消息，已停止发送，请核对输入框。") }
        try verifyLastReply(in:current)
        // Ignore the persistent empty spacer at the bottom of Grok's
        // virtual list. New bubbles appear *before* this row.
        baseline = Set(before.filter { !spacer($0) }.map(RowID.init))
        turn = DesktopTurn()
        guard attr(app,"AXFrontmost") as? Bool == true, inputMatches(current.composer, request),
              let lastFocus = attr(app,"AXFocusedUIElement"),CFEqual(lastFocus,current.composer) else {return false}
        try Task.checkCancellation()
        bound = current; activeTag = request.tag; self.prepared = nil
        // One delivery action per turn. Never follow an uncertain button press
        // with another click or Return.
        // The Electron client can acknowledge AXPress without submitting.
        // Target Return only at its verified composer. Muse uses WebKit's button.
        if engine == .muse, let send = enabled.first {
            guard AXUIElementPerformAction(send,kAXPressAction as CFString) == .success else {
                throw DesktopFailure("发送按钮没有回执，请在原窗口核对。本次未重发。")
            }
        } else {
            guard CGPreflightPostEventAccess() else {
                throw DesktopFailure("模拟按键未获允许，未提交。请核对输入框并在「设置 → 权限」检查辅助功能。")
            }
            guard let down = CGEvent(keyboardEventSource:nil,virtualKey:36,keyDown:true),
                  let up = CGEvent(keyboardEventSource:nil,virtualKey:36,keyDown:false) else {
                throw DesktopFailure("未能创建发送按键，未提交。")
            }
            down.flags = []; up.flags = []
            down.postToPid(pid); up.postToPid(pid)
        }
        mark(.submitted)
        return true
    }

    private func classes(_ el:Element) -> [String] { attr(el,"AXDOMClassList") as? [String] ?? [] }

    private func spacer(_ el:Element) -> Bool {
        guard engine == .grokbot else { return false }
        let css = classes(el)
        return css.contains("sand-virtual-transcript__row") && !css.contains("sand-transcript-row") && children(el).isEmpty
    }

    /// Only read the message body, never row descriptions, clocks or actions.
    /// A change in the client's accessibility structure is not a reply.
    private func read(_ row:Element, bot:String) -> DesktopRow {
        var budget = 640, length = 0
        var body = [String](), author:String?, actions = 0
        var outgoing = false, incoming = false, busy = false, invalid = false, separator = false
        let root = classes(row)
        let museUser = engine == .muse && root.contains("bg-chat-user-bubble")
        let museReply = engine == .muse && root.contains("flex") && root.contains("flex-col")
        func visit(_ el:Element, _ inBody:Bool, _ inMessage:Bool, _ depth:Int) {
            guard budget > 0, depth < 40, length < 90_000 else { invalid = true; return }
            budget -= 1
            let kind = role(el)
            guard !kind.isEmpty else { invalid = true; return }
            if ["AXButton","AXPopUpButton","AXMenuButton"].contains(kind) { actions += 1; return }
            if ["AXMenu","AXTextArea","AXTextField"].contains(kind) { return }
            if ["AXStaticText","AXText"].contains(kind) {
                if let value=attr(el,"AXValue") as? String,!value.isEmpty {
                    if inBody { body.append(value); length += value.utf16.count }
                    else if inMessage && author == nil { author = value.trimmingCharacters(in:.whitespacesAndNewlines) }
                }
                return
            }
            if attr(el,"AXSubrole") as? String == "AXTimeGroup" {
                if classes(el).contains("sand-transcript-time-separator") { separator = true }
                return
            }
            let css = classes(el)
            if kind == "AXProgressIndicator" || attr(el,"AXElementBusy") as? Bool == true ||
                css.contains("animate-pulse") || css.contains("animate-spin") { busy = true }
            let message = inMessage || css.contains("sand-message")
            let fromMe = (engine == .grokbot && message && css.contains("sand-message-content")) ||
                (museUser && css.contains("whitespace-pre-wrap"))
            let fromBot = engine == .grokbot && message && css.contains("sand-message-prose")
            if fromMe { outgoing = true }
            if fromBot { incoming = true }
            for child in children(el) { visit(child,inBody || fromMe || fromBot,message,depth+1) }
        }
        visit(row,museReply,false,0)
        if invalid || (outgoing && incoming) { return .unknown }
        if busy { return .pending }
        let value = body.joined(separator:"\n").trimmingCharacters(in:.whitespacesAndNewlines)
        if outgoing {
            guard museUser || ["你","我","you","me"].contains(author?.lowercased() ?? "") else { return .unknown }
            return value.isEmpty ? .pending : .sent(value)
        }
        if incoming {
            guard !bot.isEmpty, author == bot else { return .unknown }
            return value.isEmpty ? .pending : .reply(value)
        }
        if museReply {
            // Muse renders its reply actions inside the answer row. Outgoing
            // messages have their controls in separate, content-free rows.
            return !value.isEmpty && actions >= 2 ? .reply(value) : .pending
        }
        if separator && !museUser { return .chrome }
        if museUser || root.contains("sand-transcript-row") { return .unknown }
        if root.contains("contents") && actions > 0 { return .chrome }
        if spacer(row) { return .chrome }
        if attr(row,"AXSubrole") as? String == "AXTimeGroup" { return .chrome }
        return .unknown
    }

    private func verifyLastReply(in view:View) throws {
        guard let lastReply else { return }
        guard let rows = rows(in:view), let index = rows.lastIndex(where: { same(lastReply.row, $0) }),
              read(rows[index],bot:view.bot) == .reply(lastReply.body),
              rows.suffix(from:index+1).allSatisfy({read($0,bot:view.bot) == .chrome}) else { throw changed }
    }

    private func retainedCheck(_ original:View) -> DesktopBindingCheck {
        guard attr(original.log,"AXSubrole") as? String == "AXApplicationLog" else { return .unavailable }
        func attached(_ element:Element) -> Bool? {
            attr(element,"AXWindow").map { CFEqual($0,original.window) }
        }
        return .retained(logAttached:attached(original.log), headingAttached:original.heading.flatMap(attached),
                         bot:original.heading == nil ? nil : original.bot, currentBot:original.heading.map(label) ?? "")
    }

    private func check(_ original:View) -> DesktopBindingCheck {
        guard let app else { return .unavailable }
        var owner:pid_t = 0
        guard AXUIElementGetPid(original.window,&owner) == .success else { return .unavailable }
        guard owner == pid else { return .changed }
        let listed = (attr(app,"AXWindows") as? [Element])?.filter {
            attr($0,"AXSubrole") as? String == "AXStandardWindow"
        }
        return DesktopBindingCheck.resolve(listed:listed, bound:original.window, same:same,
            retained: { retainedCheck(original) }, inspect: {
                guard let current = view(in:original.window) else { return .unavailable }
                return matches(original,current) ? .verified : .changed
            })
    }

    func poll(_ request:DesktopRequest) throws -> DesktopUpdate {
        try Task.checkCancellation()
        guard activeTag == request.tag, let bound else { throw changed }
        func access() throws -> DesktopBindingCheck {
            let status = check(bound)
            if status == .changed { throw changed }
            return status
        }
        func hidden() -> DesktopUpdate {
            turn.suspend()
            mark(.hidden)
            return DesktopUpdate(echoed:seenEcho,unavailable:true)
        }
        let status = try access()
        guard status != .unavailable, let items = rows(in:bound) else { return hidden() }
        guard let current = view(in:bound.window) else { return hidden() }
        guard matches(bound,current) else { throw changed }
        // A virtualized list can discard its oldest rows. Never search old
        // history or accept a reply after losing the exact outgoing bubble.
        // The clients may load older rows at the start of the log. Only a
        // suffix after the original tail can belong to this interaction.
        let tail = items.lastIndex { baseline.contains(RowID(item:$0)) }
        guard baseline.isEmpty || tail != nil else { throw changed }
        let fresh = items.dropFirst((tail ?? -1) + 1)
        guard fresh.count <= 32 else { throw changed }
        let rows = fresh.map { (RowID(item:$0),read($0,bot:bound.bot)) }
        try Task.checkCancellation()
        if status == .background && !rows.contains(where: { if case .sent = $0.1 { return true }; return false }) {
            return hidden()
        }
        let result = try turn.observe(request,engine:engine,rows:rows,busy:current.generating,
                                      now:ProcessInfo.processInfo.systemUptime)
        try Task.checkCancellation()
        if result.reply != nil || (!seenEcho && result.update.echoed) {
            guard try access() != .unavailable else { return hidden() }
        }
        if result.update.echoed && !seenEcho { seenEcho = true; mark(.echoed) }
        if let reply = result.reply, let text = result.update.reply {
            lastReply = (reply.item,text)
            mark(.replied)
        }
        return result.update
    }
}
