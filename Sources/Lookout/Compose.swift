import AppKit
import SwiftUI

struct Compose: View {
    @EnvironmentObject private var desk: Desk
    @FocusState private var writing: Bool
    @State private var binaries: [Engine: String] = [:]
    @State private var accessReady = false
    @State private var manageHovered = false

    private var needsLogin: Bool { !desk.agent.desktop && desk.signedIn[desk.agent] == false }
    private var busyJob: Job? {
        guard desk.agent.desktop else { return nil }
        return desk.jobs.first { $0.engine == desk.agent && $0.phase.live }
    }
    private var canSubmit: Bool {
        desk.selected == nil && binaries[desk.agent] != nil && !needsLogin &&
            (!desk.agent.desktop || (accessReady && busyJob == nil)) &&
            !desk.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    heading
                    assistants.padding(.top, 18)
                    availability
                    editor.padding(.top, 20)
                    examples.padding(.top, 18)
                }
                .frame(maxWidth: 772, alignment: .leading)
                .padding(.horizontal, 36).padding(.vertical, 28)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color.canvas)
        .onAppear { refreshPaths(); writing = true }
        .onChange(of: desk.settings) { _, open in
            if !open { refreshPaths() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPaths()
        }
    }

    // Keep executable discovery out of the text editor's per-keystroke updates.
    private func refreshPaths() {
        var paths: [Engine: String] = [:]
        for engine in Engine.allCases { paths[engine] = desk.binary(engine) }
        binaries = paths
        accessReady = DesktopChat.trusted
    }

    private func manage() {
        desk.manageAgents = true
        desk.settings = true
    }

    private var heading: some View {
        HStack(alignment: .center) {
            Text("新任务").font(.system(size: 32, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: manage) {
                Label("管理与登录", systemImage: "slider.horizontal.3")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(manageHovered ? Color.sea : .secondary)
                    .padding(.vertical, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { manageHovered = $0 }
        }
    }

    private var assistants: some View {
        Grid(alignment: .leading, horizontalSpacing: 13, verticalSpacing: 7) {
            GridRow {
                category("命令行")
                ForEach(Engine.allCases.filter { !$0.desktop }) { assignee($0) }
            }
            GridRow {
                category("桌面应用")
                ForEach(Engine.allCases.filter(\.desktop)) { assignee($0) }
                Text("每个应用一次跟进一项任务")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .gridCellColumns(3).gridCellAnchor(.trailing)
            }
        }
        .background(alignment: .bottom) { Color.hairline.frame(height: 1) }
    }

    private func category(_ name: String) -> some View {
        Text(name).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            .frame(width: 64, alignment: .leading)
    }

    private func assignee(_ engine: Engine) -> some View {
        AssigneeButton(engine: engine, selected: engine == desk.agent,
                       path: binaries[engine], signedIn: desk.signedIn[engine]) {
            desk.agent = engine
            writing = true
        }
    }

    @ViewBuilder private var availability: some View {
        if desk.agent.desktop {
            HStack(spacing: 12) {
                if binaries[desk.agent] == nil {
                    Label("未找到 \(desk.agent.name)，请先安装桌面应用并登录。", systemImage: "exclamationmark.circle")
                    Spacer()
                    Button("管理助手", action: manage)
                } else if let busyJob {
                    Label("\(desk.agent.name) 正在处理 \(busyJob.boardID)，收到回复后可以继续派活。", systemImage: "clock")
                    Spacer()
                    Button("查看任务") { desk.focus(busyJob.id) }
                } else if !accessReady {
                    Label("允许「语音监工」使用辅助功能后，才能操作 \(desk.agent.name) 的对话窗口。", systemImage: "lock")
                    Spacer()
                    Button("前往授权") { DesktopChat.requestAccess() }
                } else {
                    let target = desk.agent == .muse ? "Muse 当前打开的私人对话" : "Grok Bot 的主 Bot 对话"
                    Label("使用 \(target)。发送时可能切换窗口，请保留同一对话，权限请求在原应用处理。",
                          systemImage: "macwindow")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.system(size: 13)).foregroundStyle(.secondary).controlSize(.small).padding(.top, 14)
        } else if let path = binaries[desk.agent] {
            if needsLogin {
                HStack(spacing: 10) {
                    Label("请先在终端登录 \(desk.agent.name)", systemImage: "lock")
                    Spacer()
                    LoginCommand(engine: desk.agent, path: path).id(desk.agent)
                }
                .font(.system(size: 14)).foregroundStyle(.secondary).padding(.top, 14)
            }
        } else {
            HStack {
                Label("未找到 \(desk.agent.name) 命令行工具", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("设置路径", action: manage).controlSize(.small)
            }
            .font(.system(size: 14)).padding(.top, 14)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 18) {
            ZStack(alignment: .topLeading) {
                if desk.draft.isEmpty {
                    Text("想让 \(desk.agent.name) 做什么？")
                        .foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                TextEditor(text: $desk.draft)
                    .scrollContentBackground(.hidden).focused($writing)
                    .accessibilityLabel("交给 \(desk.agent.name) 的任务")
            }
            .font(.system(size: 18)).frame(height: 118)

            HStack(spacing: 16) {
                if desk.agent.desktop {
                    Button { DesktopChat.open(desk.agent) } label: {
                        Label("打开 \(desk.agent.name)", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.detailInk)
                    .disabled(binaries[desk.agent] == nil)
                } else { folder }
                Spacer(minLength: 4)
                Text("⌘ Return").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
                Button {
                    guard canSubmit else { return }
                    desk.submit()
                } label: {
                    HStack(spacing: 10) {
                        Text("派给 \(desk.agent.name)")
                        Image(systemName: "arrow.up.right").accessibilityHidden(true)
                    }
                    .padding(.horizontal, 4).frame(minHeight: 21)
                }
                .buttonStyle(Primary())
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSubmit)
            }
        }
        .padding(20)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(writing ? Color.sea.opacity(0.8) : Color.hairline, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var folder: some View {
        Menu {
            Button("每项任务独立文件夹") { desk.workspace = "" }
            Button("选择已有项目…") { desk.chooseFolder() }
            if !desk.workspace.isEmpty {
                Button("在访达中显示") { desk.openFolder(desk.workspace) }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                Text(desk.workspaceName).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption)
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: 285, alignment: .leading)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(maxWidth: 285, alignment: .leading)
        .help(desk.workspace.isEmpty ? desk.workspaceName : desk.workspace)
    }

    private var examples: some View {
        let extra = desk.agent.desktop ? "给我三个适合周末出游的点子。" : "画一条龙，保存为 SVG 文件。"
        return HStack(spacing: 20) {
            Text("插入示例").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            ForEach([desk.agent.example, extra], id: \.self) { text in
                DraftExample(text: text) {
                    if !desk.draft.isEmpty && !desk.draft.hasSuffix("\n") { desk.draft += "\n" }
                    desk.draft += text
                    writing = true
                }
            }
        }
    }
}

private struct AssigneeButton: View {
    let engine: Engine
    let selected: Bool
    let path: String?
    let signedIn: Bool?
    let choose: () -> Void
    @State private var hovered = false

    private var status: String {
        if engine.desktop { return path == nil ? "未找到应用" : "已检测到应用" }
        guard path != nil else { return "未找到 CLI" }
        if let signedIn { return signedIn ? "已登录" : "需登录" }
        return "已检测到 CLI"
    }

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 6) {
                Mark(engine: engine).overlay(alignment: .topTrailing) {
                    if path == nil || (!engine.desktop && signedIn == false) {
                        Image(systemName: path == nil ? "exclamationmark.circle" : "lock.circle")
                            .font(.system(size: 12, weight: .medium))
                            .background(Color.canvas, in: Circle())
                            .offset(x: 2, y: -2)
                    }
                }
                Text(engine.name).font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.86)
            }
            .foregroundStyle(selected ? Color.sea : hovered ? .primary : .secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 8).padding(.top, 4)
            .overlay(alignment: .bottom) {
                if selected { Color.lime.frame(height: 3) }
                else if hovered { Color.secondary.frame(height: 2) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("\(engine.name) · \(status)")
        .accessibilityLabel(Text("\(engine.name)、\(status)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DraftExample: View {
    let text: String
    let insert: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: insert) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "arrow.up.left").font(.caption)
                Text(text).multilineTextAlignment(.leading)
            }
            .font(.system(size: 13))
            .foregroundStyle(hovered ? Color.sea : .secondary)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("插入到当前任务末尾")
    }
}
