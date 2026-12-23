import SwiftUI

struct VoiceHome: View {
    @EnvironmentObject var desk: Desk
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let scale = min(1.12, min(w / 1448, h / 1018))
            let footer = max(120,216*scale)
            let tools = max(62, min(90, 106*scale))
            let height = max(1,h - footer - tools)
            let stage = min(height, 857*scale)
            let center = w/2
            VStack(spacing:0) {
                ZStack {
                    status(scale:max(0.59,scale))
                        .position(x:center,y:stage*0.139)
                    Waveform(meter:desk.meter, voice:desk.voice, live:desk.live)
                        .frame(width:min(w*0.803,1320),height:0.38*stage)
                        .position(x:center,y:stage*0.393)
                    Phrase(scale:scale, live:desk.live, entry:desk.voiceLog.last(where:{ $0.dispatchReceipt != true }))
                        .frame(width:w*0.90,height:stage*0.123)
                        .position(x:center,y:stage*0.606)
                    Text(hint).lineLimit(1).minimumScaleFactor(0.72).frame(maxWidth:w*0.91).font(.system(size:max(14,26*scale),weight:.medium))
                        .foregroundStyle(Color.detailInk).tracking(0.7)
                        .position(x:center,y:stage*0.705)
                    controls(scale:max(0.57,scale))
                        .position(x:center,y:stage*0.844)
                }.frame(width:w,height:stage).frame(height:height)
                ShareControls(share: desk.share, live: desk.live, scale: scale)
                    .frame(height: tools).offset(y: -max(4, 9*scale))
                Activity(scale:max(0.56,scale)).frame(height:footer)
            }
        }
    }

    private var hint: String {
        if desk.connecting { return "正在连接 MOSS-Live…" }
        if !desk.live { return desk.keyAvailable ? "开启监听后，试试这样说" : "先在设置里连接 MOSS-Live，即可语音派活" }
        if desk.state == "播报已暂停" { return "正在听你说" }
        if let hint = desk.dispatchHint { return hint }
        return desk.voice.requiresOutputGate ? "兼容模式下，播报时暂停收音" : "播报时可以直接插话"
    }

    private func status(scale s:CGFloat) -> some View {
        HStack(spacing:28*s) {
            Pixel("Voice").frame(width:s*36,height:s*46).foregroundStyle(Color.sea)
            Text(desk.state).tracking(0.9).fontWeight(.semibold)
            if let since = desk.startedAt {
                TimelineView(.periodic(from:since,by:1)) { item in
                    let elapsed = max(0, Int(item.date.timeIntervalSince(since)))
                    Text(String(format:"%02d:%02d", elapsed/60, elapsed%60))
                        .monospacedDigit().foregroundStyle(Color.detailInk)
                }.padding(.leading,8*s)
            }
        }.font(.system(size:33*s,weight:.medium)).fixedSize()
        .contextMenu {
            if desk.live {
                Button("试听") { desk.voice.speak("连接成功。语音监工准备好了。") }
                Button("停止播报") { desk.voice.silence() }
            }
        }
    }

    private func controls(scale s:CGFloat) -> some View {
        HStack(spacing:48*s) {
            Button { desk.toggleVoice() } label: {
                HStack(spacing:21*s) {
                    if desk.sessionOn {
                        RoundedRectangle(cornerRadius:2).frame(width:27*s,height:27*s)
                    } else {
                        Pixel("Voice").frame(width:30*s,height:38*s)
                    }
                    Text(desk.connecting ? "取消连接" : desk.live ? "结束监听" : desk.keyAvailable ? "开启监听" : "设置语音")
                        .font(.system(size:33*s,weight:.bold)).tracking(1)
                }.frame(width:s*309,height:max(44,78*s))
            }.buttonStyle(Primary(large:true)).help("⌘⇧M")
            Button { desk.newTask() } label: {
                HStack(spacing:17*s) {
                    Pixel("Type").frame(width:42*s)
                    Text("打字")
                }.padding(12*s)
            }.help("新建文字任务  ⌘N")
            Button { desk.showTranscript = true } label: {
                HStack(spacing:17*s) {
                    Pixel("Chat").frame(width:44*s)
                    Text("对话记录")
                }.padding(12*s)
            }
        }.font(.system(size:27*s,weight:.semibold))
            .buttonStyle(FlatAction()).fixedSize()
    }
}

private struct Phrase: View {
    @Environment(\.colorScheme) var scheme
    let scale:CGFloat
    let live:Bool
    let entry:Entry?

    var body: some View {
        let text = live ? entry?.text ?? "我在听，请说。" : "让 Codex 帮我画一条龙。"
        Text(marked(text)).font(.system(size:(text.count > 20 ? 40 : 69)*scale,weight:.bold))
            .tracking(1.65).lineLimit(text.count > 20 ? 2 : 1).minimumScaleFactor(0.64)
            .multilineTextAlignment(.center).truncationMode(.head)
            .help(text).accessibilityLabel(!live ? "示例，\(text)" : text)
    }

    private func marked(_ text: String) -> AttributedString {
        var line = AttributedString(text)
        for agent in Engine.allCases {
            guard let range = line.range(of: agent.name,options:.caseInsensitive) else { continue }
            if scheme == .light {
                line[range].foregroundColor = .black
                line[range].backgroundColor = .lime
            } else { line[range].foregroundColor = .lime }
        }
        return line
    }
}

private struct Activity: View {
    @EnvironmentObject private var desk: Desk
    let scale:CGFloat
    var body: some View {
        VStack(spacing:0) {
            Color.hairline.frame(height:1)
            HStack {
                Text("任务动态").font(.system(size:27*scale,weight:.semibold)).tracking(1)
                Spacer()
                Button { desk.showTasks() } label: {
                    HStack(spacing:6*scale) {
                        Text("查看全部")
                        Image(systemName:"arrow.up.right").font(.system(size:20*scale,weight:.semibold))
                    }.padding(.vertical,6*scale)
                }.buttonStyle(FlatAction())
            }.padding(.horizontal,13*scale).frame(height:70*scale).padding(.top,6*scale)
            if desk.jobs.isEmpty {
                HStack(spacing:14) {
                    Text("还没有任务").foregroundStyle(Color.detailInk)
                    Spacer()
                    Button { desk.newTask() } label: {
                        HStack {
                            Text("新建任务")
                            Pixel("arrow-right").frame(width:28*scale)
                        }.foregroundStyle(Color.sea).padding(.vertical,6)
                    }.buttonStyle(FlatAction())
                }.padding(.horizontal,13*scale).frame(height:68*scale)
            } else {
                ForEach(desk.orderedJobs.prefix(2)) { job in
                    row(job)
                }
            }
            Spacer(minLength:0)
        }.font(.system(size:max(13.5,23*scale),weight:.medium))
            .padding(.horizontal,26*scale)
    }

    private func row(_ job:Job) -> some View {
        let ticket = desk.pending(job.id).first
        let active = job.phase.live || ticket != nil
        let label = ticket == nil ? job.progressLabel :
            (ticket?.request.kind == .permission ? "等你授权" : "等你回复")
        return Button { desk.focus(job.id) } label: {
            HStack(spacing:0) {
                Pixel(ticket != nil ? "file" : "checkbox")
                    .frame(width:34*scale).foregroundStyle(active ? Color.sea : .detailInk)
                    .frame(width:70*scale,alignment:.leading)
                Text(job.boardID).monospacedDigit().frame(minWidth:94*scale,alignment:.leading)
                Text(job.engine.name).frame(width:193*scale,alignment:.leading)
                Text(job.headline).foregroundStyle(Color.detailInk).truncationMode(.tail)
                Spacer(minLength:12)
                HStack(spacing:10*scale) {
                    Text(label).fontWeight(.semibold).tracking(0.6)
                    if ticket != nil { Pixel("arrow-right").frame(width:28*scale) }
                    else if job.phase.live { Text("▪ ▪ ▪").font(.system(size:17*scale)) }
                }.foregroundStyle(active ? Color.sea : .detailInk).fixedSize()
            }.lineLimit(1).padding(.horizontal,13*scale).frame(height:max(28,50*scale))
        }.buttonStyle(FlatAction()).help(job.headline)
    }
}
