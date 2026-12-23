import SwiftUI
import AppKit

struct JobView: View {
    @EnvironmentObject private var desk: Desk
    let job: Job
    @State private var history = false
    @State private var files = true
    @State private var confirming = false
    @State private var copied = false
    @FocusState private var writing: Bool

    var body: some View {
        let pending = desk.pending(job.id)
        ScrollViewReader { scroll in
            VStack(alignment: .leading, spacing: 0) {
                toolbar
                rule
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        ForEach(pending) { ticket in
                            Question(ticket: ticket).id(ticket.number)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            heading("任务要求")
                            Text(job.prompt)
                                .font(.system(size: 17, weight: .medium))
                                .fixedSize(horizontal: false, vertical: true)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                        }
                        if !job.result.isEmpty { report }
                        if !job.engine.desktop && !job.files.isEmpty { attachments }
                        rule
                        updates
                    }
                    .frame(maxWidth: 940, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 36)
                    .padding(.vertical, 24)
                }
                .onChange(of: pending.first?.number) { _, number in
                    if let number {
                        writing = false
                        scroll.scrollTo(number, anchor: .top)
                    }
                }
                rule
                if let ticket = pending.first {
                    HStack(spacing: 12) {
                        Image(systemName: "bubble.left.and.bubble.right")
                        Text("\(job.name) 有 \(pending.count) 个请求等你回复")
                            .font(.system(size: 14, weight: .medium))
                        Spacer()
                        Button("查看待答") { scroll.scrollTo(ticket.number, anchor: .top) }
                            .buttonStyle(Primary())
                    }
                    .padding(.horizontal, 32).padding(.vertical, 13)
                } else {
                    followUp
                }
            }
        }
        .confirmationDialog(stopTitle, isPresented: $confirming, titleVisibility: .visible) {
            Button(job.engine.desktop ? "停止跟进" : "停止这个任务", role: .destructive) { desk.stop(job.id) }
            Button("取消", role: .cancel) {}
        }
    }

    private var stopTitle: String {
        if job.engine.desktop {
            return "停止跟进 \(job.name)？原应用中的任务可能继续运行。如需停止任务，请在 \(job.engine.name) 内操作。"
        }
        return "停止 \(job.name)？文件和已做的改动会保留。"
    }

    private var rule: some View { Rectangle().fill(Color.hairline).frame(height: 1) }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            Button { desk.showTasks() } label: {
                Label("全部任务", systemImage: "chevron.left")
                    .font(.system(size: 14, weight: .medium))
                    .frame(height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("返回任务列表")
            Rectangle().fill(Color.hairline).frame(width: 1, height: 19)
            Menu {
                ForEach(desk.orderedJobs) { other in
                    Button {
                        desk.focus(other.id)
                    } label: {
                        let name = "\(other.boardID)  \(other.engine.name)    \(String(other.headline.prefix(22)))"
                        if other.id == job.id {
                            Label(name, systemImage: "checkmark")
                        } else {
                            Text(name)
                        }
                    }
                }
            } label: {
                Text("\(job.boardID)  \(job.engine.name)")
                    .font(.system(size: 16, weight: .semibold))
            }
            .menuStyle(.borderlessButton).fixedSize().help("切换任务")
            BoardStatus(job: job)
            Spacer(minLength: 0)
            if job.engine.desktop {
                let installed = desk.binary(job.engine) != nil
                Button { DesktopChat.open(job.engine) } label: {
                    Label("打开 \(job.engine.name)", systemImage: "arrow.up.forward.app")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!installed)
                .help(installed ? "在 \(job.engine.name) 内查看对话" : "未找到 \(job.engine.name) 桌面应用")
            } else {
                Button { desk.openFolder(job.directory) } label: {
                    Label(URL(fileURLWithPath: job.directory).lastPathComponent, systemImage: "folder")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 184, alignment: .trailing)
                }
                .buttonStyle(.plain)
                .help(job.directory)
            }
            if job.phase.live {
                Button(job.engine.desktop ? "停止跟进…" : "停止任务…", role: .destructive) { confirming = true }
                    .disabled(job.phase == .stopping)
                    .fixedSize()
                    .help(stopTitle)
            }
        }
        .padding(.horizontal, 30).frame(height: 67)
    }

    private var updates: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                heading("最近动态")
                Spacer()
                Text(job.update, style: .time)
                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(job.latest)
                .font(.system(size: 14, weight: job.phase == .failed ? .semibold : .regular))
                .lineSpacing(3).textSelection(.enabled)
            if !job.engine.desktop, job.phase == .failed, job.latest.contains("登录"), let path = desk.binary(job.engine) {
                LoginCommand(engine: job.engine, path: path)
            }
            if job.events.count > 1 {
                DisclosureGroup("全部记录  \(job.events.count)", isExpanded: $history) {
                    LazyVStack(alignment: .leading, spacing: 11) {
                        ForEach(job.events.reversed()) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 15) {
                                Text(item.time, format: .dateTime.hour().minute().second())
                                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                                    .fixedSize()
                                Text(item.text)
                                    .foregroundStyle(item.fromUser ? Color.sea : Color.primary)
                                    .font(.system(size: 13, weight: item.fromUser ? .medium : .regular))
                                    .lineSpacing(3).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(.vertical, 9)
                }
                .font(.system(size: 13, weight: .medium))
            }
        }
    }

    private var report: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                heading(job.phase.live ? "实时回复" : "Agent 汇报")
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(job.result, forType: .string)
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                    copied = false
                }
            }
            Text(job.result)
                .textSelection(.enabled).font(.system(size: 15)).lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var attachments: some View {
        DisclosureGroup("相关文件  \(job.files.count)", isExpanded: $files) {
            VStack(alignment: .leading, spacing: 11) {
                ForEach(job.files, id: \.self) { path in
                    let base = URL(fileURLWithPath: job.directory, isDirectory: true)
                    let file = URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL
                    let exists = FileManager.default.fileExists(atPath: file.path)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: {
                        Label(path, systemImage: exists ? "doc.text" : "doc.badge.ellipsis")
                            .lineLimit(2).truncationMode(.middle)
                    }
                    .buttonStyle(.plain).disabled(!exists).help(exists ? "在访达中显示" : "未找到此路径")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
        }
        .font(.system(size: 14, weight: .medium))
    }

    private var followUp: some View {
        HStack(spacing: 16) {
            if job.engine.desktop && job.phase.live {
                Label(job.phase == .stopping ? "正在停止跟进，原应用中的任务可能继续运行。" :
                        "请保留同一对话，权限请求在 \(job.engine.name) 内处理。收到带任务标记的回复后可继续追问。",
                      systemImage: "macwindow")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
            } else if desk.canSend(job) {
                let empty = desk.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let busy = job.engine.desktop && desk.jobs.contains { $0.engine == job.engine && $0.phase.live }
                TextField("补充要求，或继续追问…", text: $desk.draft, axis: .vertical)
                    .textFieldStyle(.plain).focused($writing)
                    .lineLimit(1...4).font(.system(size: 15))
                    .padding(.horizontal, 12).padding(.vertical, 11)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(writing ? Color.sea : Color.hairline, lineWidth: 1)
                    }
                Button {
                    guard !busy, desk.selected == job.id, desk.pending(job.id).isEmpty else { return }
                    desk.submit()
                } label: {
                    Label(busy ? "等待 \(job.engine.name) 回复" : "补充给 \(job.boardID) \(job.engine.name)",
                          systemImage: busy ? "clock" : "arrow.up")
                }
                .buttonStyle(Primary()).fixedSize()
                .keyboardShortcut(.return, modifiers: .command)
                .help(busy ? "这个应用正在处理另一条请求，请稍后发送。" : "发送补充  ⌘Return")
                .disabled(empty || busy)
            } else if job.phase == .stopping {
                Text("正在等待 \(job.engine.name) 停止任务…").foregroundStyle(.secondary)
                Spacer()
            } else {
                Text(job.engine.desktop ? "Lookout 已结束跟进，请到 \(job.engine.name) 核对任务状态。" :
                        "本机会话已关闭，工作目录和文件已保留。").foregroundStyle(.secondary)
                Spacer()
                Button("新建任务") { desk.newTask(job.engine) }.buttonStyle(Primary())
            }
        }
        .padding(.horizontal, 32).padding(.vertical, 16)
    }
}

private struct Question: View {
    let ticket: Ticket
    @EnvironmentObject private var desk: Desk
    @State private var reply = ""

    var body: some View {
        let request = ticket.request
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("请求 \(ticket.number)  ·  \(ticket.label)", systemImage: "bubble.left")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.sea)
                Spacer()
                if desk.live {
                    Button { desk.repeatTicket(ticket) } label: {
                        Label("重播", systemImage: "speaker.wave.2")
                    }.buttonStyle(.plain)
                }
            }
            Text(request.title)
                .font(.system(size: 19, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if !request.detail.isEmpty && request.detail != request.title {
                Text(request.detail)
                    .textSelection(.enabled)
                    .font(.system(size: 13, design: .monospaced))
                    .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
            }
            if request.kind == .permission {
                Text(request.voiceSafe ? "听完后可说“允许\(ticket.job)号”或“拒绝\(ticket.job)号”。" : "请先检查原始操作。这项授权只能在 Mac 上确认。")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button("拒绝") { answer("deny") }
                    Button("仅允许这一次") { answer("allow") }
                }
                .controlSize(.large)
            } else {
                ForEach(Array(request.options.enumerated()), id: \.offset) { _, option in
                    Button { answer(option) } label: {
                        Text(option).lineLimit(nil).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .overlay { RoundedRectangle(cornerRadius: 6).stroke(Color.hairline) }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                HStack(spacing: 12) {
                    TextField("输入回答", text: $reply)
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                        .onSubmit { send() }
                    Button("答复") { send() }
                        .buttonStyle(Primary()).disabled(clean.isEmpty)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panel)
        .overlay(alignment: .leading) { Rectangle().fill(Color.sea).frame(width: 3) }
    }

    private var clean: String { reply.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func send() {
        if !clean.isEmpty { answer(clean) }
    }

    private func answer(_ value: String) {
        guard desk.selected == ticket.job,
              desk.pending(ticket.job).contains(where: { $0.number == ticket.number && $0.id == ticket.id })
        else { return }
        desk.answer(ticket, value)
    }
}
