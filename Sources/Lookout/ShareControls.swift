import SwiftUI

private extension ShareSource {
    var symbol: String {
        switch self {
        case .screen: "display"
        case .snapshot: "viewfinder"
        case .camera: "video"
        case .systemAudio: "speaker.wave.2"
        }
    }

    var explanation: String {
        switch self {
        case .screen: "持续分享主屏幕画面，可说“帮我盯着屏幕变化”。"
        case .snapshot: "只发主屏幕当前一帧，可说“我屏幕上有什么？”"
        case .camera: "分享摄像头画面，可说“看看我周围”。"
        case .systemAudio: "只传其他应用的声音，可说“听听电脑在播什么”。"
        }
    }
}

private extension ShareController {
    var hasMedia: Bool { !active.isEmpty || !pending.isEmpty }

    func selected(_ source: ShareSource) -> Bool {
        active.contains(source) || pending.contains(source)
    }

    func action(for source: ShareSource) -> String {
        if source == .snapshot && selected(source) { return "取消截屏" }
        if pending.contains(source) { return "取消" + source.title }
        if active.contains(source) { return "停止" + source.title }
        return source == .snapshot ? "向 MOSS 发送一张主屏幕截图" : "向 MOSS 共享" + source.title
    }

    var statusText: String {
        let names = ShareSource.allCases.filter(selected).map {
            $0.title + (pending.contains($0) ? "（准备中）" : "")
        }
        return names.joined(separator: "、")
    }
}

/// The voice page and Settings observe the same live state. A screenshot is a
/// single action. There is no persisted "on" preference for any source.
struct ShareControls: View {
    @EnvironmentObject private var desk: Desk
    @ObservedObject var share: ShareController
    let live: Bool
    let scale: CGFloat

    private var detail: String {
        if let note = share.note { return note }
        if let permission = share.blockedPermission { return permission.rawValue + "权限未生效" }
        if !live { return "开启监听后，可点选或用语音共享给 MOSS" }
        if share.hasMedia { return (share.active.isEmpty ? "等待授权或连接 · " : "正在向 MOSS 共享 · ") + share.statusText }
        return "默认关闭 · 可点选或用语音共享给 MOSS"
    }

    var body: some View {
        let unit = max(0.86, min(1.22, scale * 1.48))
        VStack(spacing: 2 * unit) {
            HStack(spacing: 5 * unit) {
                ForEach(ShareSource.allCases, id: \.self) { source in
                    let selected = share.selected(source)
                    let starting = share.pending.contains(source)
                    Button { share.toggle(source) } label: {
                        HStack(spacing: 7 * unit) {
                            Image(systemName: starting ? "hourglass" : source.symbol)
                                .frame(width: 19 * unit)
                            Text(source.title)
                            if source != .snapshot {
                                Image(systemName: starting ? "xmark" : selected ? "stop.fill" : "circle")
                                    .font(.system(size: 9 * unit, weight: .semibold))
                            }
                        }
                        .padding(.horizontal, 12 * unit).frame(height: 34 * unit)
                    }
                    .buttonStyle(ShareStyle(selected: selected))
                    .disabled(!live && !selected)
                    .accessibilityLabel(share.action(for: source))
                    .accessibilityValue(starting ? "准备中" : selected ? "共享中" : source == .snapshot ? "单次" : "关闭")
                    .help(!live && !selected ? "请先开启监听" : selected ? share.action(for: source) : source.explanation)
                }
            }
            .font(.system(size: 14 * unit, weight: .medium)).lineLimit(1).fixedSize()
            HStack(spacing: 5) {
                Text(detail).lineLimit(1).minimumScaleFactor(0.85).help(detail)
                    .foregroundStyle(share.note == nil ? Color.detailInk : .paperInk)
                if share.blockedPermission != nil {
                    Button("检查权限") { desk.openPermissions() }
                        .buttonStyle(FlatAction()).fixedSize().foregroundStyle(Color.sea)
                }
                if share.hasMedia {
                    Button { share.stopAll() } label: {
                        Text("停止全部共享").fontWeight(.semibold).padding(.horizontal, 6).frame(height: 23 * unit)
                    }
                    .buttonStyle(FlatAction()).fixedSize().foregroundStyle(Color.sea)
                    .help("停止所有共享，继续语音对话")
                }
            }
            .font(.system(size: max(11.5, 12.5 * unit))).frame(height: 23 * unit)
            .padding(.horizontal, 20)
        }
    }
}

private struct ShareStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let highlight = selected || (enabled && hovering)
        let active = Color.lime.opacity(scheme == .light ? 0.58 : 0.09)
        let tile = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return configuration.label
            .foregroundStyle(selected ? Color.sea : (highlight ? .paperInk : .detailInk))
            .background(selected ? active : Color.panel, in: tile)
            .overlay(tile.strokeBorder(highlight ? Color.sea.opacity(0.68) : Color.hairline.opacity(0.65)))
            .opacity(configuration.isPressed ? 0.56 : (enabled ? 1 : 0.78))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

struct ShareSettings: View {
    @ObservedObject var share: ShareController
    let live: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("共享给 MOSS").font(.system(size: 17, weight: .semibold))
                Spacer()
                if share.hasMedia {
                    Button("停止全部共享") { share.stopAll() }
                } else {
                    Text(live ? "当前未共享" : "请先开启监听").foregroundStyle(Color.detailInk)
                }
            }
            Text("每次连接默认全关。监听时，语音请求也能开启共享。首次使用需允许相应的 macOS 权限。")
                .foregroundStyle(Color.detailInk)
            if let note = share.note { Text(note).fontWeight(.medium) }
            ForEach(ShareSource.allCases, id: \.self) { source in
                Divider()
                HStack(spacing: 12) {
                    Image(systemName: source.symbol).font(.system(size: 18, weight: .medium))
                        .frame(width: 26).foregroundStyle(share.selected(source) ? Color.sea : .detailInk)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(source.title).font(.headline)
                        Text(source.explanation).foregroundStyle(Color.detailInk)
                    }
                    Spacer()
                    if share.pending.contains(source) {
                        Button("取消") { share.toggle(source) }.accessibilityLabel(share.action(for: source))
                    } else if source == .snapshot {
                        Button(share.selected(source) ? "取消" : "截屏并发送") { share.toggle(source) }
                            .disabled(!live && !share.selected(source))
                    } else {
                        Toggle(source.title, isOn: Binding(
                            get: { share.active.contains(source) },
                            set: { if $0 != share.active.contains(source) { share.toggle(source) } }
                        ))
                        .labelsHidden().toggleStyle(.switch).disabled(!live && !share.selected(source))
                    }
                }
            }
            Divider()
            Text("单独开启系统音频时不发送画面。共享期间可能按视听费率计费。结束监听会停止所有共享。")
                .foregroundStyle(Color.detailInk)
        }
        .font(.system(size: 12.5)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
}

struct LookoutMenuLabel: View {
    @ObservedObject var share: ShareController
    let listening: Bool
    let ticketCount: Int

    var body: some View {
        if share.hasMedia {
            HStack(spacing: 3) {
                Image(systemName: "dot.radiowaves.left.and.right")
                Text(share.active.isEmpty ? "准备共享" : "共享中")
            }.accessibilityLabel("Lookout 共享 · " + share.statusText)
        } else {
            Label(ticketCount == 0 ? "语音监工" : "\(ticketCount) 个待答",
                  systemImage: ticketCount > 0 ? "exclamationmark.bubble.fill" :
                    (listening ? "waveform.circle.fill" : "waveform.circle"))
        }
    }
}

struct ShareMenuStatus: View {
    @ObservedObject var share: ShareController

    var body: some View {
        if share.hasMedia {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("共享给 MOSS").font(.headline)
                    Text(share.statusText).foregroundStyle(Color.sea)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("停止共享") { share.stopAll() }
                    .help("停止所有共享，继续语音对话")
            }
        }
        if let note = share.note {
            Text(note).font(.callout).foregroundStyle(Color.detailInk)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
