import SwiftUI
import AppKit
import UserNotifications
import TapQPOSIXSupport

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var desk: Desk?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if Bundle.main.bundleURL.pathExtension == "app" { UNUserNotificationCenter.current().delegate = self }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let desk, desk.active > 0 {
            let alert = NSAlert()
            alert.messageText = "还有 \(desk.active) 个任务在运行"
            alert.informativeText = "退出会断开本机 Agent，文件改动将保留。只关闭窗口可以继续运行。"
            alert.addButton(withTitle:"继续运行")
            alert.addButton(withTitle:"停止并退出")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        desk?.shutdown()
        if MossSocket.waitForHangups({ sender.reply(toApplicationShouldTerminate: true) }) {
            return .terminateLater
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { ChildProcess.killAllGroups() }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler handler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["job"] as? Int
        Task { @MainActor in
            if let id, id > 0 { self.desk?.focus(id) }
            NSApp.activate(ignoringOtherApps:true)
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "desk" }) { window.makeKeyAndOrderFront(nil) }
            else { NSApp.sendAction(#selector(NSApplication.arrangeInFront(_:)),to:nil,from:nil) }
            handler()
        }
    }
}

@main struct LookoutApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var desk = Desk()
    var body: some Scene {
        Window("语音监工",id:"desk") {
            DeskView().environmentObject(desk)
                .onAppear { delegate.desk = desk }
                .task { await desk.checkAccounts() }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
                    if desk.signedIn.values.contains(false) { Task { await desk.checkAccounts() } }
                }
        }.defaultSize(width:980,height:735)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing:.newItem) {
                Button("新任务") { desk.newTask() }.keyboardShortcut("n")
                Button(desk.sessionOn ? "结束监听" : "开启监听") { desk.toggleVoice() }.keyboardShortcut("m",modifiers:[.command,.shift])
            }
            CommandGroup(after:.newItem) {
                Button("停止播报") { desk.voice.silence() }.keyboardShortcut(".",modifiers:.command).disabled(!desk.live)
                Button("试听") { desk.voice.speak("连接成功。语音监工准备好了。") }.disabled(!desk.live)
            }
            CommandGroup(replacing:.appSettings) {
                Button("设置…") { desk.settings = true }.keyboardShortcut(",")
                Button("检查权限…") { desk.openPermissions() }.disabled(desk.settings || desk.showTranscript)
            }
        }
        MenuBarExtra {
            QuickView().environmentObject(desk)
        } label: {
            LookoutMenuLabel(share: desk.share, listening: desk.sessionOn, ticketCount: desk.tickets.count)
        }.menuBarExtraStyle(.window)
    }
}

struct QuickView: View {
    @AppStorage("lookout.light") private var light = false
    @EnvironmentObject var desk: Desk
    @Environment(\.openWindow) var openWindow
    func present(_ id:Int? = nil) {
        if let id { desk.focus(id) }
        openWindow(id:"desk"); NSApp.activate(ignoringOtherApps:true)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Text("语音监工").font(.headline)
                Spacer()
                Button { if !desk.keyAvailable { present() }; desk.toggleVoice() } label: {
                    Label(desk.sessionOn ? "结束监听":"开启监听",systemImage:desk.sessionOn ? "mic.fill":"mic")
                }
            }
            Text(desk.notice ?? "\(desk.state)  ·  \(desk.active) 项进行中  ·  \(desk.tickets.count) 项待答").font(.callout).foregroundStyle(.secondary).lineLimit(3)
            ShareMenuStatus(share: desk.share)
            Divider()
            if desk.jobs.isEmpty {
                Text("从一个新任务开始").foregroundStyle(.secondary).padding(.vertical,6)
            }
            ForEach(desk.orderedJobs.prefix(6)) { job in
                Button { present(job.id) } label: {
                    HStack { Mark(engine:job.engine)
                        VStack(alignment:.leading,spacing:3) {
                            Text(job.name).fontWeight(.medium)
                            Text(job.headline).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }; Spacer(); Text(desk.phase(job)).font(.caption).foregroundStyle(desk.pending(job.id).isEmpty ? Color.secondary : .orange) }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Divider()
            PetControls(pet: desk.pet)
            Divider()
            HStack {
                Button("打开主窗口") { present() }
                Button("权限") { present(); desk.openPermissions() }.disabled(desk.settings || desk.showTranscript)
                Button("新任务") { desk.newTask(); present() }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }.padding(18).frame(width:334).background(Color.canvas).tint(.sea)
            .preferredColorScheme(light ? .light : .dark)
    }
}
