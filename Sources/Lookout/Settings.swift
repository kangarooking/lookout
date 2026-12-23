import SwiftUI
import AppKit

struct ConfigView: View {
    private enum Page: String, CaseIterable {
        case voice = "语音", sound = "声音", sharing = "共享", permissions = "权限", agents = "助手", pet = "桌宠"
    }

    @EnvironmentObject private var desk: Desk
    @Environment(\.dismiss) private var dismiss
    @AppStorage("lookout.light") private var light = false
    @State private var page = Page.voice
    @State private var key = ""
    @State private var message = ""
    @State private var remove = false
    @State private var checking = false
    @State private var accessReady = false
    @State private var error = false
    @FocusState private var keyFocus: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("设置").font(.system(size: 24, weight: .bold))
                Spacer()
                HStack(spacing: 3) {
                    appearance("深色", icon: "moon.fill", isLight: false)
                    appearance("浅色", icon: "sun.max.fill", isLight: true)
                }
                .padding(3)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.hairline))
                .accessibilityElement(children: .contain).accessibilityLabel("外观")
            }.padding(.top, 22).padding(.bottom, 10)
            HStack(spacing: 26) {
                ForEach(Page.allCases, id: \.self) { item in
                    let selected = page == item
                    Button(item.rawValue) { page = item }
                        .buttonStyle(PreferenceTab(selected: selected))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            rule
            switch page {
            case .voice: pane { voice }
            case .sound: VoiceSettings(style: desk.voiceStyle, live: desk.live)
            case .sharing: pane {
                VStack(alignment:.leading, spacing:10) {
                    Button("检查共享权限…") { page = .permissions }
                    ShareSettings(share: desk.share, live: desk.live)
                }
            }
            case .permissions: pane { PermissionSettings() }
            case .agents: pane { agents }
            case .pet: pane { pet }
            }
            rule
            HStack(spacing: 14) {
                Button {
                    do {
                        try Paths.makeFolder(Paths.projects)
                        desk.openFolder(Paths.projects.path)
                    } catch { desk.notice = "无法打开任务目录，请检查文件权限。" }
                } label: { Label(page == .agents ? "命令行任务目录" : "打开任务目录", systemImage: "folder") }
                .buttonStyle(.plain)
                Text("语音监工  " + Engine.version).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("完成") {
                    if key.isEmpty || save() { dismiss() }
                    else { page = .voice; keyFocus = true }
                }.buttonStyle(Primary()).keyboardShortcut(.defaultAction)
            }.padding(.vertical, 15)
        }
        .padding(.horizontal, 26)
        .frame(width: 656, height: 554)
        .background(Color.canvas)
        .tint(.sea)
        .preferredColorScheme(light ? .light : .dark)
        .onAppear {
            if desk.managePermissions { page = .permissions }
            else if desk.manageAgents { page = .agents }
            keyFocus = page == .voice && !desk.keyAvailable && !desk.sessionOn
        }
        .task { await desk.refreshNotificationAccess() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            Task { await desk.refreshNotificationAccess() }
        }
        .confirmationDialog("从本机钥匙串移除密钥？", isPresented: $remove) {
            Button("移除", role: .destructive) {
                desk.forgetSecret()
                key = ""
                error = desk.keyAvailable
                message = error ? "移除失败，请检查钥匙串访问权限。" : "密钥已移除。"
            }
        }
    }

    private func pane<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            content().frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 20).padding(.trailing, 6)
        }.id(page)
    }

    private func appearance(_ name: String, icon: String, isLight: Bool) -> some View {
        let selected = light == isLight
        return Button { light = isLight } label: {
            Label(name, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(selected ? Color.black : Color.secondary)
                .padding(.horizontal, 13).frame(height: 27)
                .background(selected ? Color.lime : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var rule: some View { Rectangle().fill(Color.hairline).frame(height: 1) }
    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12.5)).lineSpacing(3)
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var voice: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                Text("MOSS-Live 1.1").font(.system(size: 17, weight: .semibold))
                if desk.keyAvailable {
                    Label(Vault.temporary ? "临时密钥" : "已存入钥匙串", systemImage: "checkmark.shield")
                        .foregroundStyle(Color.sea).font(.callout)
                }
                Spacer()
                Link("获取 API Key ↗", destination: URL(string: "https://platform.moss.cn/app/api-keys/")!)
            }
            if Vault.temporary {
                note(desk.keyAvailable ? "临时密钥仅用于本次运行，退出即清除，钥匙串保持原样。" :
                     "没有从管道收到有效的密钥。请退出后重试，或正常打开应用使用钥匙串。")
            } else {
                HStack(spacing: 10) {
                    SecureField(desk.keyAvailable ? "粘贴新密钥以替换…" : "粘贴 MOSS API Key", text: $key)
                        .textFieldStyle(.plain).focused($keyFocus)
                        .padding(.horizontal, 12).frame(height: 36)
                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(keyFocus ? Color.sea : Color.hairline))
                        .onSubmit { _ = save() }
                        .onChange(of: key) { _, newValue in if !newValue.isEmpty { message = "" } }
                    Button("保存") { _ = save() }.disabled(key.isEmpty)
                    if desk.keyAvailable { Button("移除") { remove = true } }
                }.disabled(desk.sessionOn)
            }
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(error ? Color.orange : .sea)
                    .fixedSize(horizontal: false, vertical: true)
            }
            note(desk.sessionOn ? "请先结束监听，再更换或移除密钥。" :
                "保存不会开麦或计费。开启监听后，MOSS 会收到麦克风音频、问题和精简任务信息，按连接时长计费。附近的人声也可能开启共享或派活，请在可信环境中使用。")
            rule.padding(.vertical, 3)
            HStack {
                Text("播报内容").font(.headline)
                Spacer()
                Picker("播报内容", selection: $desk.reporting) {
                    ForEach(Reporting.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if !desk.sessionOn {
                VStack(alignment:.leading, spacing:4) {
                    Toggle("下次监听使用兼容收音", isOn:$desk.compatibleNextSession)
                        .toggleStyle(.checkbox)
                    note("适用于系统回声消除误滤语音的情况。播报时暂停收音，无法插话。仅生效一次。")
                }
            }
            rule.padding(.vertical, 3)
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("系统通知").font(.headline)
                    note("任务需要答复、已结束或遇到错误时提醒你。")
                }
                Spacer()
                Toggle("系统通知", isOn: Binding(get: { desk.notifications && desk.notificationAccess == .allowed }, set: desk.setNotifications))
                    .labelsHidden().toggleStyle(.switch)
            }
            if desk.notificationAccess == .denied || desk.notice == MacPermission.notifications.guidance {
                HStack {
                    note(MacPermission.notifications.guidance)
                    Button("前往设置") { MacPermission.notifications.openSettings() }
                }
            }
        }
    }

    private var agents: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let issue = desk.configuration.issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(Color.orange).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                rule.padding(.vertical, 4)
            }
            HStack(spacing: 12) {
                Text("桌面应用").font(.system(size: 17, weight: .semibold))
                Spacer()
                if accessReady {
                    Label("已允许辅助功能", systemImage: "checkmark.shield")
                        .font(.callout).foregroundStyle(Color.sea)
                } else {
                    Button("开启辅助功能…") { DesktopChat.requestAccess() }
                        .controlSize(.small)
                        .help("在系统设置的「隐私与安全性 → 辅助功能」中允许「语音监工」")
                }
            }
            note("全部助手最多同时处理 \(desk.configuration.maxParallelJobs) 项任务。每个桌面应用一次跟进一项，派活时可能切换窗口。只发送任务正文，请保留原对话并等回复完成。权限请求需要你在原应用处理。")
            ForEach(Engine.allCases.filter(\.desktop)) { engine in
                rule
                desktopRow(engine)
            }
            rule.padding(.vertical, 6)
            HStack {
                Text("本机命令行工具").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button(checking ? "正在检查…" : "刷新登录状态") { refresh() }
                    .disabled(checking).controlSize(.small)
            }
            note("复制登录命令后，到终端粘贴并运行。Claude Code 和 Cursor 可在此检查登录状态，其他助手会在派单时验证。")
            ForEach(Engine.allCases.filter { !$0.desktop }) { engine in
                rule
                agentRow(engine)
            }
            note("Lookout 只管理自己启动的命令行会话。助手沿用原有项目权限，已获准的操作可能直接执行。")
        }
        .onAppear { accessReady = DesktopChat.trusted }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessReady = DesktopChat.trusted
        }
    }

    private func desktopRow(_ engine: Engine) -> some View {
        let installed = desk.binary(engine) != nil
        let detail = engine == .muse ? "使用当前打开的私人对话" : "使用主 Bot 的对话"
        return HStack(spacing: 10) {
            Mark(engine: engine)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 9) {
                    Text(engine.name).fontWeight(.semibold)
                    Text(installed ? "已检测到应用" : "未找到应用")
                        .font(.caption.weight(.medium)).foregroundStyle(installed ? Color.sea : Color.orange)
                }
                Text(installed ? detail : "请先安装 \(engine.name) 桌面应用并登录")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("打开") { DesktopChat.open(engine) }
                .controlSize(.small).disabled(!installed)
                .accessibilityLabel("打开 \(engine.name)")
        }
    }

    private func agentRow(_ engine: Engine) -> some View {
        let path = desk.binary(engine)
        let login = desk.signedIn[engine]
        let hasPreference = desk.hasPathPreference(engine)
        let hasFilePath = desk.configuration.cliPaths[engine] != nil
        let usingFile = hasFilePath && !hasPreference
        let paused = desk.configuration.issue != nil && !hasPreference
        let unavailable = paused ? "配置错误，已暂停自动查找" :
            (usingFile ? "配置路径不可用，请检查文件名和权限" : "未找到，请选择可执行文件")
        return HStack(spacing: 10) {
            Mark(engine: engine)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 9) {
                    Text(engine.name).fontWeight(.semibold)
                    if hasFilePath {
                        Text(usingFile ? "config.json" : desk.overridePath(engine).isEmpty ? "自动查找" : "手动指定")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let login {
                        Text(login ? "已登录" : "需登录")
                            .font(.caption.weight(.medium)).foregroundStyle(login ? Color.sea : .orange)
                    }
                }
                Text(path.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? unavailable)
                    .font(.caption).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(path == nil ? Color.orange : Color.secondary).help(path ?? "")
            }
            Spacer(minLength: 0)
            if let path { LoginCommand(engine: engine, path: path).fixedSize() }
            if hasFilePath && hasPreference {
                Button("用配置") { desk.setPath(nil, for: engine); refresh() }
                    .help("清除设置中的选择，使用 config.json 的 \(engine.name) 路径").disabled(checking)
            }
            if !desk.overridePath(engine).isEmpty || usingFile || paused {
                Button("自动") { desk.setPath("", for: engine); refresh() }
                    .help("恢复自动查找 \(engine.name)").disabled(checking)
            }
            Button("选择…") { choose(engine) }
                .accessibilityLabel("选择 \(engine.name) 路径").disabled(checking)
        }.controlSize(.small)
    }

    private var pet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("袋鼠桌宠").font(.system(size: 17, weight: .semibold))
            PetControls(pet: desk.pet)
            note("这里的「试听本地样本」用固定的本地样本演示口型，不会开麦。要试听或更换对话音色，请前往「声音」。")
            rule.padding(.vertical, 3)
            Text("和袋鼠互动").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 30, verticalSpacing: 14) {
                GridRow { Text("快捷操作"); note("鼠标停在袋鼠身上，直接控制监听、停止播报、打字或查看任务。") }
                GridRow { Text("调整大小"); note("悬停后点 − / ＋，也可以用滚轮或触控板捏合。") }
                GridRow { Text("贴边探头"); note("拖到屏幕最右边松手，向左拖回桌面即可恢复。") }
                GridRow { Text("打开窗口"); note("双击打开主窗口，右键打开快捷菜单。") }
                GridRow { Text("摸头与碰拳"); note("来回摸摸头或肚子，或把鼠标停在红拳套上。") }
            }
        }
    }

    private func save() -> Bool {
        guard !desk.sessionOn else { return false }
        if let problem = desk.saveSecret(key) { error = true; message = problem; return false }
        key = ""; error = false; message = "已保存。返回主窗口，点击「开启监听」开始使用。"
        return true
    }

    private func refresh() {
        checking = true
        Task { await desk.checkAccounts(); checking = false }
    }

    private func choose(_ engine: Engine) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.showsHiddenFiles = true
        panel.allowsMultipleSelection = false
        panel.message = "请选择可信的 \(engine.executable) 可执行文件"
        if panel.runModal() == .OK, let path = panel.url?.path, Paths.binary(engine, override: path) != nil {
            desk.setPath(path, for: engine)
            refresh()
        }
    }
}

private struct PreferenceTab: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .semibold))
            .foregroundStyle(selected || configuration.isPressed ? Color.primary : Color.secondary)
            .frame(minWidth: 40, minHeight: 40)
            .overlay(alignment: .bottom) {
                if selected { Rectangle().fill(Color.sea).frame(height: 3) }
            }.contentShape(Rectangle())
    }
}

struct LoginCommand: View {
    let engine: Engine
    let path: String
    @State private var copied = false
    var body: some View {
        Button(copied ? "已复制，去终端运行" : "复制登录命令") {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(Paths.loginCommand(engine,path:path),forType:.string)
            Task { try? await Task.sleep(for:.seconds(3)); copied = false }
        }.controlSize(.small).help("在终端运行 " + Paths.loginCommand(engine,path:path))
            .accessibilityLabel(Text(engine.name + " 复制登录命令"))
    }
}
