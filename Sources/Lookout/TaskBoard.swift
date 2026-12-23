import SwiftUI

extension Job {
    var boardID: String { String(format: "#%02d", id) }

    var progressLabel: String {
        if engine.desktop {
            switch phase {
            case .stopping: return "停止跟进中"
            case .stopped: return "已停止跟进"
            case .running: return "等待回复"
            case .done: return "收到回复"
            default: break
            }
        }
        return phase == .running ? "进行中" : phase.rawValue
    }
}

private enum BoardFilter: String, CaseIterable {
    case all = "全部", waiting = "等你回复", running = "进行中", recent = "已结束"

    func includes(_ job: Job, waiting: Bool) -> Bool {
        switch self {
        case .all: return true
        case .waiting: return waiting
        case .running: return job.phase.live && !waiting
        case .recent: return !job.phase.live
        }
    }

    var emptyText: String {
        switch self {
        case .all: return "还没有任务"
        case .waiting: return "没有需要你回复的任务"
        case .running: return "没有正在进行的任务"
        case .recent: return "还没有结束的任务"
        }
    }
}

struct TaskBoard: View {
    @EnvironmentObject private var desk: Desk
    @State private var filter = BoardFilter.all
    @State private var removing: Job?

    var body: some View {
        Group {
            if let job = desk.current {
                JobView(job: job).id(job.id)
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.canvas)
        .alert("移除这条任务记录？", isPresented: Binding(
            get: { removing != nil },
            set: { if !$0 { removing = nil } }
        ), presenting: removing) { job in
            Button("取消", role: .cancel) {}
            Button("移除记录", role: .destructive) {
                if let current = desk.jobs.first(where: { $0.id == job.id }), !current.phase.live {
                    desk.remove(current)
                }
            }
        } message: { job in
            if job.engine.desktop {
                Text("只会移除 Lookout 本机记录，\(job.engine.name) 内的对话和任务会保留。")
            } else {
                Text("将关闭 \(job.name) 的会话。工作目录和文件都会保留。")
            }
        }
    }

    private var list: some View {
        let ordered = desk.orderedJobs
        let waiting = Set(desk.tickets.filter { !$0.submitted }.map(\.job))
        let shown = ordered.filter { filter.includes($0, waiting: waiting.contains($0.id)) }
        return VStack(alignment: .leading, spacing: 0) {
            if !ordered.isEmpty {
                HStack(spacing: 28) {
                    ForEach(BoardFilter.allCases, id: \.self) { item in
                        let count = ordered.filter { item.includes($0, waiting: waiting.contains($0.id)) }.count
                        category(item, count: count)
                    }
                    Spacer(minLength: 8)
                    newTask
                }
                .padding(.horizontal, 10)
                .padding(.top, 14)
                Rectangle().fill(Color.hairline).frame(height: 1)
            }
            if shown.isEmpty {
                empty(firstUse: ordered.isEmpty)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(shown) { job in
                            BoardRow(job: job) { removing = job }
                            Rectangle().fill(Color.hairline).frame(height: 1)
                        }
                    }
                    .padding(.bottom, 22)
                }
                .id(filter)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: 1220)
        .frame(maxWidth: .infinity)
    }

    private func category(_ item: BoardFilter, count: Int) -> some View {
        let selected = filter == item
        return Button { filter = item } label: {
            HStack(spacing: 7) {
                Text(item.rawValue).font(.system(size: 16, weight: .semibold))
                Text("\(count)").font(.system(size: 14, weight: .medium).monospacedDigit())
                    .foregroundStyle(item == .waiting && count > 0 ? Color.sea : Color.secondary)
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .frame(height: 66)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if selected { Rectangle().fill(Color.sea).frame(height: 3) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var newTask: some View {
        Button { desk.newTask() } label: { Label("新任务", systemImage: "plus") }
            .buttonStyle(Primary())
            .help("新任务  ⌘N")
    }

    private func empty(firstUse: Bool) -> some View {
        VStack(spacing: 14) {
            Image(systemName: firstUse ? "tray" : "tray.full")
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(Color.sea)
                .accessibilityHidden(true)
            Text(firstUse ? "还没有任务" : filter.emptyText)
                .font(.system(size: 24, weight: .semibold))
            if firstUse {
                Text("用语音或文字派活后，可以在这里查看进度和回复问题。")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 14))
                newTask.padding(.top, 12)
            } else {
                Button("查看全部任务") { filter = .all }
                    .buttonStyle(.plain).foregroundStyle(Color.sea)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if firstUse { filter = .all } }
    }
}

struct BoardStatus: View {
    @EnvironmentObject private var desk: Desk
    let job: Job

    var body: some View {
        let waiting = !desk.pending(job.id).isEmpty
        return Text(waiting ? "等你回复" : job.progressLabel)
            .font(.system(size: 14, weight: waiting ? .bold : .medium))
            .foregroundStyle(job.phase.live || job.phase == .failed ? Color.sea : Color.secondary)
            .fixedSize()
    }
}

private struct BoardRow: View {
    @EnvironmentObject private var desk: Desk
    let job: Job
    let remove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            Button { desk.focus(job.id) } label: {
                HStack(spacing: 14) {
                    Mark(engine: job.engine)
                    Text(job.boardID)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .frame(minWidth: 42, alignment: .leading)
                    Text(job.engine.name)
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 108, alignment: .leading)
                    summary
                    Text(job.update, format: .dateTime.month().day().hour().minute())
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: 106, alignment: .trailing)
                    BoardStatus(job: job).frame(width: 75, alignment: .trailing)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(hovered ? Color.sea : Color.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 15)
                .frame(minHeight: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { options }
            Menu { options } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 32)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .padding(.leading, 12)
            .accessibilityLabel("\(job.name) 的更多操作")
            .help("更多操作")
        }
        .padding(.horizontal, 10)
        .background(hovered ? Color.panel : Color.clear)
        .onHover { hovered = $0 }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(job.headline)
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1)
            if let ticket = desk.pending(job.id).first {
                Text(ticket.request.title).font(.system(size: 13)).lineLimit(1)
                    .foregroundStyle(Color.sea)
            } else if job.phase.live || job.phase == .failed {
                Text(job.latest).font(.system(size: 13)).lineLimit(1)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 70, maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var options: some View {
        if job.engine.desktop {
            Button("打开 \(job.engine.name)") { DesktopChat.open(job.engine) }
                .disabled(desk.binary(job.engine) == nil)
        } else {
            Button("在访达中打开") { desk.openFolder(job.directory) }
        }
        if !job.phase.live {
            Divider()
            Button("移除记录…", role: .destructive, action: remove)
        }
    }
}
