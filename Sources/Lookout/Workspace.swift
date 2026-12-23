import SwiftUI
import AppKit

struct DeskView: View {
    @EnvironmentObject private var desk: Desk
    @Environment(\.openWindow) private var openWindow
    @AppStorage("lookout.light") private var light = false

    var body: some View {
        GeometryReader { proxy in
            let scale = min(1.08, max(0.635, min(proxy.size.width/1448, proxy.size.height/1086)))
            VStack(spacing: 0) {
                TitleStrip(light: $light, scale:scale)
                    .frame(height:max(46,66*scale))
                Color.hairline.frame(height: 1)
                if let message = desk.notice {
                    HStack(spacing: 12) {
                        Image(systemName:"info.circle").foregroundStyle(Color.sea)
                        Text(message).lineLimit(3).textSelection(.enabled)
                        Spacer()
                        if message == MacPermission.microphone.guidance || message.contains("设置 → 权限") {
                            Button("检查权限") { desk.openPermissions() }
                        }
                        Button { desk.notice = nil } label: {
                            Image(systemName:"xmark").padding(6)
                        }.buttonStyle(FlatAction()).accessibilityLabel("关闭提示")
                    }.padding(.horizontal,24).padding(.vertical,7).background(Color.panel)
                }
                switch desk.page {
                case .voice: VoiceHome()
                case .tasks: TaskBoard()
                case .compose: Compose()
                }
            }
        }
        .foregroundStyle(Color.paperInk)
        .background(Color.canvas)
        .ignoresSafeArea(.container, edges:.top)
        .frame(minWidth:820,minHeight:580)
        .tint(.sea)
        .onAppear {
            desk.pet.attach(to:desk) { [openWindow] in
                openWindow(id:"desk")
                NSApp.activate(ignoringOtherApps:true)
            }
        }
        .sheet(isPresented:$desk.settings, onDismiss:{ desk.manageAgents = false; desk.managePermissions = false }) {
            ConfigView().environmentObject(desk).preferredColorScheme(light ? .light : .dark)
        }
        .sheet(isPresented:$desk.showTranscript) {
            Conversation().environmentObject(desk).preferredColorScheme(light ? .light : .dark)
        }
        .preferredColorScheme(light ? .light : .dark)
    }
}

private struct TitleStrip: View {
    @EnvironmentObject private var desk: Desk
    @Binding var light: Bool
    let scale: CGFloat
    private var divider: some View { Color.hairline.frame(width: 1,height:24*scale) }
    private var themeTitle: String { light ? "切换到黑色" : "切换到白色" }

    var body: some View {
        HStack(spacing:0) {
            Pixel("Wordmark").frame(width:182*scale).foregroundStyle(Color.sea)
                .padding(.trailing,24*scale)
            divider
            Text("语音监工").tracking(0.9).padding(.leading,23*scale)
            Spacer(minLength:8)
            if desk.sessionOn && desk.page != .voice {
                Button { desk.stopVoice() } label: {
                    HStack(spacing:6) {
                        Image(systemName:"stop.fill").font(.system(size:12))
                        Text("结束监听").font(.system(size:14, weight:.semibold))
                    }.foregroundStyle(Color.sea).padding(8)
                }.buttonStyle(FlatAction()).padding(.trailing,10)
            }
            tab("语音", active:desk.page != .tasks) { desk.showVoice() }
            tab("任务", active:desk.page == .tasks, count:desk.active) { desk.showTasks() }
            divider
            Button { light.toggle() } label: {
                Pixel(light ? "moon" : "sun").frame(width:37*scale,height:37*scale)
                    .frame(width:70*scale,height:52*scale)
            }.buttonStyle(FlatAction()).help(themeTitle).accessibilityLabel(themeTitle)
            divider
            Button { desk.settings = true } label: {
                Pixel("Settings").frame(width:33*scale,height:34*scale)
                    .frame(width:70*scale,height:52*scale)
            }.buttonStyle(FlatAction()).help("设置  ⌘,").accessibilityLabel("设置")
        }
        .font(.system(size:24*scale,weight:.semibold))
        .padding(.leading,max(92,141*scale)).padding(.trailing,5*scale)
        .lineLimit(1)
    }

    private func tab(_ title:String, active:Bool, count:Int = 0, action:@escaping () -> Void) -> some View {
        Button(action:action) {
            HStack(spacing:20*scale) {
                Text(title).tracking(0.7)
                if count > 0 { Text("\(count)").monospacedDigit().fontWeight(.medium) }
            }.frame(maxHeight:.infinity)
                .overlay(alignment:.bottom) {
                    if active { Color.lime.frame(height:max(3,4*scale)).padding(.bottom,2*scale) }
                }.padding(.horizontal,23*scale)
        }.buttonStyle(FlatAction())
            .accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct Conversation: View {
    @EnvironmentObject var desk: Desk
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Pixel("Chat").frame(width:25)
                Text("对话记录").font(.title2.bold())
                Spacer()
                Button("完成") { desk.showTranscript = false }
                    .buttonStyle(Primary()).keyboardShortcut(.defaultAction)
            }.padding(22)
            Color.hairline.frame(height:1)
            if desk.voiceLog.isEmpty {
                VStack(spacing:10) {
                    Text("还没有对话").font(.title3.bold())
                    Text("开启监听后，这里会显示你和袋鼠的对话。").foregroundStyle(Color.detailInk)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:21) {
                        ForEach(desk.voiceLog) { entry in
                            VStack(alignment:.leading,spacing:6) {
                                HStack {
                                    Text(entry.fromUser ? "你" : entry.dispatchReceipt == true ? "派单回执" : "袋鼠")
                                        .fontWeight(.semibold).foregroundStyle(entry.fromUser ? Color.sea : Color.detailInk)
                                    Text(entry.time,style:.time).foregroundStyle(Color.detailInk)
                                }
                                Text(entry.text).font(.system(size:16)).textSelection(.enabled).lineSpacing(3)
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        }
                    }.padding(24)
                }.defaultScrollAnchor(.bottom)
                Color.hairline.frame(height:1)
                Text("保留最近 60 条，重新开启监听时清空。").foregroundStyle(Color.detailInk).padding(14)
            }
        }.frame(width:600,height:486).background(Color.canvas)
    }
}
