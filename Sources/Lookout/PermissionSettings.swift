import SwiftUI

struct PermissionSettings: View {
    @EnvironmentObject private var desk: Desk
    @State private var states = [MacPermission: AccessState]()
    @State private var requesting: MacPermission?
    @State private var refreshID = UUID()
    @State private var checkID = UUID()
    @State private var checkingDisplay = false
    @State private var displayResult: String?
    @State private var displayPassed = false

    var body: some View {
        VStack(alignment:.leading, spacing:10) {
            HStack {
                Text("系统权限").font(.system(size:17,weight:.semibold))
                Text("按需开启 · 检查不会录制或上传").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("重新检查") { refreshID = UUID() }
                    .controlSize(.small).disabled(requesting != nil || checkingDisplay)
            }
            ForEach(MacPermission.allCases, id:\.self) { permission in
                Divider()
                row(permission, state:states[permission] ?? .checking)
                if permission == .screen && states[.screen] == .needsSetup {
                    Text("先点「申请授权」，再点系统弹窗里的「打开系统设置」。列表里找不到「语音监工」时，点上方列表的 ＋ 添加下方所示的应用。授权后请退出并重新打开。")
                        .font(.callout).foregroundStyle(Color.detailInk)
                        .fixedSize(horizontal:false,vertical:true).padding(.leading,36)
                }
                if permission == .screen, let displayResult {
                    Text(displayResult).font(.callout)
                        .foregroundStyle(displayPassed ? Color.sea : Color.orange)
                        .fixedSize(horizontal:false,vertical:true).padding(.leading,36)
                }
            }
            Divider()
            HStack {
                Text("钥匙串").font(.headline)
                Text(Vault.temporary ? "临时密钥模式" : desk.keyAvailable ? "已存入钥匙串" : "未检测到条目")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Text("仅在使用语音或音色服务时读取密钥。").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text("文件与文件夹").font(.headline)
                Text(desk.workspaceName).font(.callout).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("选择目录…") { desk.chooseFolder() }
                Button("前往设置") {
                    NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
                }
            }.controlSize(.small)
            if let notice = desk.notice, notice.contains("目录") {
                Text(notice).font(.callout).foregroundStyle(Color.orange)
            }
            Divider()
            HStack {
                Text(Bundle.main.bundleURL.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }.controlSize(.small)
            }.font(.callout)
            Text("开关已开但仍未生效时，先退出并重新打开本应用。若仍无效，只在对应的系统设置中移除旧条目并重新添加上面的应用，或关闭再开启该项。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
        .task(id:refreshID) {
            for permission in MacPermission.allCases {
                let state = await permission.status()
                if Task.isCancelled { return }
                states[permission] = state
                if permission == .notifications { desk.updateNotificationAccess(state) }
                if state == .allowed {
                    desk.share.clearBlock(permission)
                    if desk.notice == permission.guidance { desk.notice = nil }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            if requesting == nil && !checkingDisplay { refreshID = UUID() }
        }
        .onChange(of:refreshID) { _,_ in
            checkID = UUID()
            displayResult = nil
            checkingDisplay = false
        }
    }

    private func row(_ permission: MacPermission, state: AccessState) -> some View {
        HStack(spacing:10) {
            Image(systemName:permission.symbol).font(.system(size:17)).frame(width:26)
                .foregroundStyle(state == .allowed ? Color.sea : Color.secondary)
            VStack(alignment:.leading,spacing:3) {
                Text(permission.rawValue).font(.headline)
                Text(state == .restricted ? "请检查屏幕使用时间或设备管理策略。" : permission.purpose)
                    .font(.system(size:12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:2)
            Text(state.label).font(.callout.weight(.medium))
                .foregroundStyle(state == .allowed ? Color.sea : Color.secondary)
                .accessibilityLabel(permission.rawValue + "，" + state.label)
            if permission == .screen && state == .allowed {
                Button(checkingDisplay ? "验证中…" : "验证主屏") { checkDisplay() }
                    .help("只检查能否取得主显示器，不截图、不录制、不上传。")
                    .disabled(checkingDisplay || requesting != nil)
            }
            if state == .undecided || state == .needsSetup || state == .partial {
                Button(requesting == permission ? "等待中…" : "申请授权") {
                    requesting = permission
                    Task {
                        // macOS lists a new app only after the user follows
                        // its prompt. Opening Settings first hides that prompt.
                        _ = await permission.ensureAccess()
                        requesting = nil
                        refreshID = UUID()
                    }
                }.disabled(requesting != nil || checkingDisplay)
            }
            Button("前往设置") { permission.openSettings() }
                .accessibilityLabel("前往设置 · " + permission.rawValue)
        }
        .controlSize(.small)
    }

    private func checkDisplay() {
        checkingDisplay = true
        displayResult = nil
        let id = UUID()
        checkID = id
        Task {
            do {
                try await MacPermission.verifyDisplay()
                guard checkID == id else { return }
                desk.share.clearBlock(.screen)
                displayPassed = true
                displayResult = "已取得主屏幕共享源，未采集画面或声音。"
            } catch {
                guard checkID == id else { return }
                displayPassed = false
                if error is AccessFailure || MacPermission.isScreenDenial(error) {
                    states[.screen] = .needsSetup
                    displayResult = MacPermission.screen.guidance
                } else {
                    displayResult = "没有取得主屏幕，请检查显示器连接后重试（\((error as NSError).code)）。"
                }
            }
            checkingDisplay = false
        }
    }
}
