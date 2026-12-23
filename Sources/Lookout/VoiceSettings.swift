import SwiftUI

/// Audition and selection are separate actions. Closing this tab stops its
/// sample even when the user has moved the playing row offscreen.
struct VoiceSettings: View {
    @ObservedObject var style: VoiceStyle
    let live: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                VoiceBrowser(style: style).frame(width: 269)
                Rectangle().fill(Color.hairline).frame(width: 1)
                VocalPreferences(style: style)
            }
            .padding(.top, 17).padding(.bottom, 12)
            Rectangle().fill(Color.hairline).frame(height: 1)
            HStack(spacing: 7) {
                Image(systemName: style.notice == nil ? "info.circle" : "waveform")
                    .foregroundStyle(Color.sea).accessibilityHidden(true)
                Text(footnote).font(.system(size: 12)).foregroundStyle(Color.detailInk)
                    .lineLimit(2).help(footnote)
                Spacer(minLength: 0)
                if style.previewID != nil {
                    Button("停止试听") { style.stopPreview() }.controlSize(.small)
                }
            }.frame(height: 42)
        }
        .frame(maxHeight: .infinity)
        .onAppear { style.refresh() }
        .onDisappear { style.stopPreview() }
    }

    private var footnote: String {
        if let message = style.notice, !message.isEmpty { return message }
        if style.previewID != nil { return "正在试听。点击音色名称即可选用。" }
        if live { return "自动保存，换声从下一轮回答生效。没有样本时，试听会调用 MOSS，可能计费。" }
        return "设置自动保存。试听不开麦，没有样本时会调用 MOSS，可能计费。"
    }
}

private struct VoiceBrowser: View {
    @ObservedObject var style: VoiceStyle
    @State private var search = ""
    @State private var mine = false
    @State private var gender = ""
    @State private var followSelection = true

    private var privateSelection: Bool? {
        style.voices.first(where: { $0.id == style.profile.voiceID })?.isPrivate
    }

    private var results: [VoiceOption] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return style.voices.filter { item in
            item.isPrivate == mine && (gender.isEmpty || item.gender == gender) &&
            (query.isEmpty || item.name.localizedStandardContains(query) ||
                item.detail.localizedStandardContains(query) || item.id == query)
        }
    }

    var body: some View {
        let matches = results
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Text("音色库").font(.system(size: 17, weight: .semibold))
                Text("\(matches.count)").monospacedDigit().foregroundStyle(Color.detailInk)
                Spacer()
                if style.loading {
                    ProgressView().controlSize(.small).accessibilityLabel("正在加载音色")
                } else {
                    Button { style.refresh() } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 24, height: 24)
                    }.buttonStyle(FlatAction())
                        .accessibilityLabel("刷新音色库").help("刷新音色库")
                }
            }.frame(height: 24)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(mine ? "搜索我的音色" : "输入名称检索更多公开音色", text: $search)
                    .textFieldStyle(.plain)
                    .onChange(of: search) { _, query in
                        if !mine { style.search(query) }
                    }
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }.padding(.horizontal, 10).frame(height: 29)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.hairline))
            HStack(spacing: 10) {
                HStack(spacing: 1) {
                    source("公开音色", personal: false)
                    source("我的音色", personal: true)
                }.padding(2).background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                VoiceChoice(title: "性别", options: ["", "女", "男"], selection: $gender) {
                    $0.isEmpty ? "全部" : $0 + "声"
                }.frame(width: 76)
            }
            if matches.isEmpty {
                VStack(spacing: 9) {
                    Text(style.loading ? "正在加载音色…" : (mine && search.isEmpty && gender.isEmpty
                        ? "暂无私有音色" : "没有匹配的音色")).foregroundStyle(.secondary)
                    if !search.isEmpty || !gender.isEmpty {
                        Button("清除筛选") { search = ""; gender = "" }.controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(matches) { item in
                                VoiceOptionRow(item: item, selected: style.profile.voiceID == item.id,
                                               previewing: style.previewID == item.id,
                                               audition: { style.preview(item) }, choose: { select(item) })
                            }
                        }.padding(.trailing, 5)
                    }
                    .onAppear { proxy.scrollTo(style.profile.voiceID, anchor: .center) }
                    .onChange(of: style.profile.voiceID) { _, new in
                        if matches.contains(where: { $0.id == new }) { proxy.scrollTo(new, anchor: .center) }
                    }
                    .onChange(of: mine) { _, _ in proxy.scrollTo(style.profile.voiceID, anchor: .center) }
                }
            }
        }
        .onAppear { mine = privateSelection == true }
        .onChange(of: privateSelection) { _, personal in
            // Private voices may arrive after the initial built-in list.
            if followSelection, search.isEmpty, gender.isEmpty, let personal { mine = personal }
        }
        .onDisappear { if !mine && !search.isEmpty { style.search("") } }
    }

    private func source(_ title: String, personal: Bool) -> some View {
        Button {
            followSelection = false
            guard mine != personal else { return }
            if !mine { style.search("") }
            search = ""
            gender = ""
            mine = personal
        } label: {
            Text(title).font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity).frame(height: 24)
                .foregroundStyle(mine == personal ? Color.black : Color.detailInk)
                .background(mine == personal ? Color.lime : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(mine == personal ? .isSelected : [])
    }

    private func select(_ item: VoiceOption) {
        var profile = style.profile
        profile.select(item)
        guard profile != style.profile else { return }
        style.apply(profile)
    }
}

private struct VoiceOptionRow: View {
    let item: VoiceOption
    let selected: Bool
    let previewing: Bool
    let audition: () -> Void
    let choose: () -> Void
    @State private var hovering = false

    private var subtitle: String {
        let details = item.detail.components(separatedBy: " · ")
        let labels = item.gender.isEmpty ? details : [item.gender + "声"] + details.filter {
            $0 != item.gender && $0 != item.gender + "声" && $0 != item.gender + "性"
        }
        return labels.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 9) {
            Button(action: audition) {
                Image(systemName: previewing ? "stop.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(previewing ? Color.black : Color.paperInk)
                    .frame(width: 27, height: 27)
                    .background(previewing ? Color.lime : Color.primary.opacity(0.09), in: Circle())
                    .contentShape(Circle())
            }.buttonStyle(.plain)
                .accessibilityLabel((previewing ? "停止试听 " : "试听 ") + item.name)
                .help(previewing ? "停止试听" : (item.sampleURL == nil ? "通过 MOSS 试听，可能计费" : "试听音色样本"))
            Button(action: choose) {
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.system(size: 13, weight: .semibold))
                        if !subtitle.isEmpty {
                            Text(subtitle).font(.system(size: 11.5)).foregroundStyle(Color.detailInk)
                        }
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                    if selected { Image(systemName: "checkmark").fontWeight(.bold).foregroundStyle(Color.sea) }
                }.frame(height: 47).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help([item.name,subtitle,selected ? "已选用" : "点击选用"].joined(separator: " · "))
        }
        .padding(.horizontal, 8)
        .background(selected ? Color.lime.opacity(0.14) : Color.primary.opacity(hovering ? 0.06 : 0),
                    in: RoundedRectangle(cornerRadius: 7))
        .onHover { hovering = $0 }
    }
}

private struct VocalPreferences: View {
    @ObservedObject var style: VoiceStyle
    @State private var name: String?
    @State private var custom: String?
    @FocusState private var focus: Editor?
    private enum Editor { case name, custom }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "waveform").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.sea)
                Text(style.profile.voiceName).font(.system(size: 17, weight: .semibold))
                    .lineLimit(1).help(style.profile.voiceName)
                Spacer(minLength: 0)
                if name != nil || custom != nil {
                    Button("保存") { saveDrafts(); focus = nil }
                        .controlSize(.small).fixedSize().accessibilityLabel("保存声音设置")
                } else {
                    Button("恢复默认") { focus = nil; style.restoreDefaults() }
                        .controlSize(.small).fixedSize()
                }
            }.frame(height: 24)
            field("名字") {
                TextField("袋鼠的名字", text: Binding(
                    get: { name ?? style.profile.name }, set: { name = String($0.prefix(18)) }
                ))
                    .textFieldStyle(.plain).focused($focus, equals: .name)
                    .onSubmit { saveDrafts(); focus = nil }
                    .padding(.horizontal, 9).frame(height: 29)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focus == .name ? Color.sea : Color.hairline))
            }
            field("性格") {
                VoiceChoice(title: "性格", options: Array(VoicePersonality.allCases),
                            selection: value(\.personality)) { $0.rawValue }
            }
            if style.profile.personality == .custom {
                TextField("写下希望它怎么说话，最多 400 字", text: Binding(
                    get: { custom ?? style.profile.custom }, set: { custom = String($0.prefix(400)) }
                ), axis: .vertical)
                    .lineLimit(2...2).textFieldStyle(.plain).focused($focus, equals: .custom)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focus == .custom ? Color.sea : Color.hairline))
                    .help("自定义说话风格会发送给 MOSS，请勿填写密钥等隐私信息。")
            }
            field("情绪") {
                VoiceChoice(title: "情绪", options: Array(VoiceEmotion.allCases),
                            selection: value(\.emotion)) { $0.rawValue }
            }
            if style.profile.personality != .custom {
                Text("情绪会引导说话风格，也会影响袋鼠的表情和动作。试着说“换成温柔一点的女声”。")
                    .foregroundStyle(Color.detailInk).font(.system(size: 12)).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Rectangle().fill(Color.hairline).frame(height: 1)
            VoiceSlider(label: "表现力", value: value(\.intensity), limits: 0...1, step: 0.05) {
                "\(Int(($0 * 100).rounded()))%"
            }.help("调节情绪表达与袋鼠动作的强度。实际语气由 MOSS 生成。")
            VoiceSlider(label: "语速", value: value(\.speed), limits: 0.5...1.5, step: 0.05) {
                String(format: "%.2f×", $0)
            }
            VoiceSlider(label: "音量", value: value(\.volume), limits: -20...16, step: 1) {
                $0 == 0 ? "0 dB" : String(format: "%+.0f dB", $0)
            }
        }
        .onChange(of: focus) { _, _ in saveDrafts() }
        .onDisappear { saveDrafts() }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 7) {
            Text(title).frame(width: 46, alignment: .leading)
            content().frame(maxWidth: .infinity).accessibilityLabel(title)
        }
    }

    private func value<T>(_ key: WritableKeyPath<VoiceProfile,T>) -> Binding<T> {
        Binding(get: { style.profile[keyPath: key] }, set: { new in
            var next = style.profile
            next[keyPath: key] = new
            if next != style.profile { style.apply(next) }
        })
    }

    // Merge edits into the latest profile. Voice commands can change other
    // preferences while a field is still in focus.
    private func saveDrafts() {
        guard name != nil || custom != nil else { return }
        var next = style.profile
        if let name { next.name = name }
        if let custom { next.custom = custom }
        name = nil
        custom = nil
        if next != style.profile { style.apply(next) }
    }
}

private struct VoiceChoice<Option: Hashable>: View {
    let title: String
    let options: [Option]
    @Binding var selection: Option
    var label: (Option) -> String

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { item in Text(label(item)).tag(item) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            HStack {
                Text(label(selection))
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.detailInk)
            }.padding(.horizontal, 9)
                .frame(height: 28)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.hairline))
                .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel(title).accessibilityValue(label(selection))
    }
}

private struct VoiceSlider: View {
    let label: String
    @Binding var value: Double
    let limits: ClosedRange<Double>
    let step: Double
    let formatted: (Double) -> String
    @State private var pending: Double?
    @State private var dragging = false

    var body: some View {
        HStack(spacing: 7) {
            Text(label).frame(width: 46, alignment: .leading)
            Slider(value: Binding(get: { pending ?? value }, set: {
                pending = min(limits.upperBound, max(limits.lowerBound, ($0 / step).rounded() * step))
            }), in: limits) { editing in
                dragging = editing
                if !editing { commit() }
            }
            .accessibilityLabel(label).accessibilityValue(formatted(pending ?? value))
            Text(formatted(pending ?? value)).font(.system(size: 12).monospacedDigit())
                .frame(width: 54, alignment: .trailing)
        }
        .onChange(of: pending) { _, _ in if !dragging { commit() } }
        .onDisappear { commit() }
    }

    private func commit() {
        guard let pending else { return }
        self.pending = nil
        if pending != value { value = pending }
    }
}
