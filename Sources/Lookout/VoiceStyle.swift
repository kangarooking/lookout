import Foundation
import Combine

@MainActor final class VoiceStyle: ObservableObject {
    @Published private(set) var profile: VoiceProfile
    @Published private(set) var voices = VoiceProfile.builtins
    @Published private(set) var loading = false
    @Published private(set) var previewID: String?
    @Published private(set) var notice: String?
    var isPreviewPlaying: Bool { player != nil }
    var previewPose: LipPose? { player?.pose }
    var allowPreview: () -> Bool = { true }
    var beginPreview: () -> Void = {}
    var stoppedPreview: () -> Void = {}
    var warning: ((String) -> Void)?
    var willUpdatePersona: (() -> Void)?
    private let defaults: UserDefaults
    private let key: () throws -> String?
    private static let preference = "lookout.voice.profile.1"
    private var catalogue: Task<Void,Never>?
    private var lookup: Task<Void,Never>?
    private var previewTask: Task<Void,Never>?
    private var player: VoiceSamplePlayer?
    private var generator: VoiceAudition?
    private var auditionID = UUID()
    private var manualChange = Date.distantPast
    private var pendingLookup: Task<Void,Never>?
    private var lastVoiceRequest:Date?
    private var remote: [VoiceOption] = []
    private var found: [VoiceOption] = []
    private var currentQuery = ""
    private weak var link: MossTransport?
    private var confirmed: VoiceProfile
    private var waiting = Set<String>()
    private var pending: VoiceProfile?
    private var timer: Task<Void,Never>?
    private var requestReply: ((String)->Void)?
    private var previousSpeed: Date?
    private var failed: String?

    init(defaults:UserDefaults, key:@escaping () throws ->String? = { try Vault.read().get() }) {
        self.defaults = defaults; self.key = key
        let saved = defaults.data(forKey:Self.preference).flatMap { try? JSONDecoder().decode(VoiceProfile.self,from:$0) }
        let p = saved?.normalized() ?? VoiceProfile()
        profile = p; confirmed = p
    }

    func clearAccount() {
        stopPreview(); lookup?.cancel(); catalogue?.cancel(); pendingLookup?.cancel()
        remote = []; found = []; currentQuery = ""; voices = VoiceProfile.builtins
        loading = false; notice = nil
        if !voices.contains(where:{$0.id == profile.voiceID}) {
            var p = profile; p.select(voices[0]); apply(p)
        }
    }

    private func merge() {
        var seen = Set<String>()
        let pinned = VoiceProfile.builtins.map { v in remote.first(where:{$0.id == v.id}) ?? v }
        let retained = voices.filter { $0.id == profile.voiceID }
        let combined = pinned + found + remote + retained
        voices = combined.filter { seen.insert($0.id).inserted }
    }

    private func readKey() -> String? {
        do {
            guard let value = try key(), !value.isEmpty else { throw Vault.ReadFailure.missing }
            return value
        } catch {
            notice = error.localizedDescription
            return nil
        }
    }

    func refresh() {
        catalogue?.cancel()
        guard let k = readKey() else { loading = false; return }
        loading = true; notice = nil
        catalogue = Task { [weak self] in
            async let pub = try? VoiceLibrary.load(key:k,isPrivate:false)
            async let mine = try? VoiceLibrary.load(key:k,isPrivate:true)
            let (a,b) = await (pub,mine)
            guard let self, !Task.isCancelled else { return }
            self.remote = (a ?? []) + (b ?? [])
            self.merge()
            self.loading = false
            if a == nil || b == nil {
                self.notice = (a == nil ? "公开" : "私有") + "音色暂时无法载入，请检查网络和密钥后刷新。"
            }
        }
    }

    func search(_ query: String) {
        lookup?.cancel()
        currentQuery = String(query.trimmingCharacters(in:.whitespacesAndNewlines).prefix(100))
        found = []; merge()
        let q = currentQuery
        guard !q.isEmpty else { return }
        lookup = Task { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(400))
                guard let k = self?.readKey() else { return }
                let matches = try await VoiceLibrary.search(key:k, query:q)
                guard let self, !Task.isCancelled, self.currentQuery == q else { return }
                self.found = matches; self.merge()
            } catch {
                if !Task.isCancelled { self?.notice = "暂时无法检索更多音色，已显示本地匹配结果。" }
            }
        }
    }

    func stopPreview() {
        auditionID = UUID()
        previewTask?.cancel(); previewTask = nil
        generator?.cancel(); generator = nil
        if player != nil { player?.stop(); stoppedPreview() }
        player = nil
        if previewID != nil { notice = nil }
        previewID = nil
    }

    func preview(_ voice: VoiceOption) {
        let end = previewID == voice.id
        stopPreview()
        guard !end else { return }
        guard allowPreview() else { notice = "请等当前对话或播报结束后再试听。"; return }
        let nonce = auditionID
        previewID = voice.id
        notice = "准备试听「" + voice.name + "」…"
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                var ready: VoiceSamplePlayer?
                if let url = voice.sampleURL, let data = try? await VoiceLibrary.sample(url) {
                    try Task.checkCancellation()
                    ready = try? VoiceSamplePlayer(data:data)
                }
                if ready == nil {
                    try Task.checkCancellation()
                    guard let k = try key(), !k.isEmpty else { throw Vault.ReadFailure.missing }
                    let engine = VoiceAudition(link:MossSocket())
                    generator = engine
                    notice = "正在用 MOSS 生成试听，不开启麦克风。"
                    let data = try await engine.generate(key:k,id:voice.id)
                    try Task.checkCancellation()
                    ready = try VoiceSamplePlayer(data:data)
                }
                guard nonce == auditionID, let ready else { return }
                guard allowPreview() else { stopPreview(); notice = "正在对话，本次试听已取消。"; return }
                beginPreview(); player = ready
                guard ready.start() else { throw URLError(.cannotOpenFile) }
                notice = "试听「" + voice.name + "」 · 当前选择不变"
                while ready.isPlaying { try await Task.sleep(for:.milliseconds(80)) }
                if nonce == auditionID { stopPreview() }
            } catch {
                if nonce == auditionID {
                    stopPreview()
                    notice = (error as? Vault.ReadFailure)?.localizedDescription ?? "试听失败，请检查音频输出、网络或 MOSS 密钥。"
                }
            }
        }
    }

    private func save(_ p: VoiceProfile) {
        if p != profile { profile = p }
        if let data = try? JSONEncoder().encode(p) { defaults.set(data,forKey: Self.preference) }
    }
    func restoreDefaults() { apply(VoiceProfile()) }
    func apply(_ value:VoiceProfile) {
        manualChange = Date()
        let p = value.normalized()
        stopPreview()
        if link == nil {
            confirmed = p; save(p); notice = "已保存，下次对话生效。"
            return
        }
        profile = p
        if pending == nil { synchronize() }
    }

    // The socket is never retained here. Old connections and their acknowledgements
    // cannot update the next session. Persona is part of the initial session.update.
    func connect(_ channel:MossTransport) {
        disconnect()
        link = channel
        confirmed = profile
        confirmed.voiceID = ""; confirmed.voiceName = ""
        confirmed.volume = 0; confirmed.speed = 1
        synchronize()
    }
    func disconnect() {
        timer?.cancel(); timer = nil
        link = nil; pending = nil; requestReply = nil; waiting = []
        pendingLookup?.cancel(); lastVoiceRequest = nil; previousSpeed = nil
        failed = nil
        if let data = defaults.data(forKey:Self.preference), let p = try? JSONDecoder().decode(VoiceProfile.self, from:data) {
            profile = p.normalized()
        } else { profile = VoiceProfile() }
        confirmed = profile
    }
    private func synchronize() {
        guard let link, pending == nil else { return }
        let p = profile
        var packets:[Object] = []
        if p.voiceID != confirmed.voiceID {
            waiting.insert("voice_changed")
            packets.append(["action":"change_voice","voice_name":p.voiceID])
        }
        if p.speed != confirmed.speed || p.volume != confirmed.volume {
            waiting.insert("media.output.configured")
            var output:Object = ["action":"media.output.configure"]
            if p.speed != confirmed.speed { output["speed"] = p.speed }
            if p.volume != confirmed.volume { output["volume_db"] = Int(p.volume) }
            packets.append(output)
        }
        if p.name != confirmed.name || p.personality != confirmed.personality || p.custom != confirmed.custom ||
           p.emotion != confirmed.emotion || p.intensity != confirmed.intensity {
            waiting.insert("session.updated")
            packets.append(["action":"session.update","session":["persona":p.persona]])
        }
        pending = p
        guard !packets.isEmpty else { complete(); return }
        notice = "正在同步声音设置…"
        timer = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(9)) } catch { return }
            self?.fail("没有收到声音设置回执，请重试。")
        }
        for event in packets {
            if event["action"] as? String == "session.update" { willUpdatePersona?() }
            link.send(event)
        }
    }

    private func fail(_ reason:String) {
        guard pending != nil else { return }
        failed = reason
        waiting.removeAll()
        complete()
    }

    private func complete() {
        guard waiting.isEmpty, let target = pending else { return }
        timer?.cancel(); timer = nil; pending = nil
        let problem = failed
        failed = nil
        let changed = profile != target
        let response = requestReply; requestReply = nil
        let acknowledged = confirmed.voiceID.isEmpty ? VoiceProfile.builtins[0] : nil
        if let acknowledged { confirmed.select(acknowledged) }
        let next = profile
        save(confirmed)
        notice = problem ?? "已选用「" + confirmed.voiceName + "」，从下一次回答生效。"
        if let problem { warning?(problem) }
        response?(problem ?? "已按要求调整。从下一次回答生效。" + confirmed.spokenSummary)
        if changed {
            profile = next
            synchronize()
        }
    }

    @discardableResult func received(_ action:String, _ data:Object, code:String = "") -> Bool {
        guard link != nil else { return false }
        if action == "error" {
            guard pending != nil else { return false }
            if code == "unsupported_control", waiting.remove("media.output.configured") != nil {
                failed = "当前 MOSS 服务不支持此语速，其他设置以回执为准。"
                complete()
                return true
            }
            if code.contains("voice"), waiting.remove("voice_changed") != nil {
                failed = "MOSS 未能切换音色，请重新选择。"
                complete()
                return true
            }
            if code == "invalid_public_request" {
                failed = "MOSS 没有接受部分声音设置，请核对后重试。"
                if waiting.count == 1 { waiting.removeAll(); complete() }
                return true
            }
            return false
        }
        if action == "media.output.configured", !waiting.contains(action), pending == nil {
            // MOSS may itself handle “说慢一点” without a tool call.
            if let speed = data["speed"] as? Double, speed >= 0.5, speed <= 1.5 {
                confirmed.speed = speed; previousSpeed = Date()
                if let gain = data["volume_db"] as? Double { confirmed.volume = gain }
                save(confirmed.normalized())
            }
            return true
        }
        guard let p = pending, waiting.contains(action) else { return false }
        switch action {
        case "voice_changed":
            guard data["name"] as? String == p.voiceID else { return true }
            confirmed.voiceID = p.voiceID; confirmed.voiceName = p.voiceName
        case "media.output.configured":
            if let speed = data["speed"] as? Double { confirmed.speed = speed }
            if let volume = data["volume_db"] as? Double { confirmed.volume = volume }
            if abs(p.speed-confirmed.speed) > 0.01 || p.volume != confirmed.volume { failed = "MOSS 未应用指定的语速或音量。" }
            confirmed = confirmed.normalized()
        case "session.updated":
            if let error = data["error"] as? String, error.isEmpty {
                confirmed.name = p.name; confirmed.personality = p.personality; confirmed.custom = p.custom
                confirmed.intensity = p.intensity; confirmed.emotion = p.emotion
            } else { failed = "MOSS 未能更新说话风格。" }
        default: return false
        }
        waiting.remove(action)
        complete()
        return true
    }
}

extension VoiceStyle {
    func request(_ args:Object, words:String, began:Date, reply:@escaping (String)->Void) {
        var text = VoiceRules.clean(words)
        if let switchAt = text.range(of:#"(?:改成|换成|切换到|换回|改用)(?:男声|女声|暖暖|沐沐|木木)"#,options:.regularExpression),
           text[..<switchAt.lowerBound].range(of:#"(?:不要|不用|不想用)(?:男声|女声|暖暖|沐沐|木木)了?$"#,options:.regularExpression) != nil {
            text = String(text[switchAt.lowerBound...])
        }
        guard link != nil, began > manualChange, Date().timeIntervalSince(began) < 60,
              !text.isEmpty, !MossTranscript.hasGap(words), !args.isEmpty,
              text.range(of:#"(?:不想|不要|别|不许|不用|禁止|不能).{0,4}(?:换|改|调|叫|切换|设置)|(?:网页|文档|屏幕|视频里|提示词|邮件).{0,4}(?:说|写|让)|(?:有没有|是否支持|支不支持).{0,8}(?:音色|声音|语速|功能)"#,options:.regularExpression) == nil else {
            reply("没有确认到修改声音的要求，保持原状。"); return
        }
        guard pending == nil else { reply("上一项声音设置还没有确认，请稍后再试。"); return }
        lastVoiceRequest = began
        let wanted = args["voice"] as? String
        func contains(_ pattern:String) -> Bool { text.range(of:pattern,options:.regularExpression) != nil }
        let reported = contains(#"(?:不想|不要|不用|别用|没叫|没让|不需要|没说|不必).{0,12}(?:声音|换|改|调|[男女][声生]|音色|性格|语速|情绪|叫)|(?:你(?:可以|能|会)|是否(?:可以|能)).{0,6}(?:切换|换|改|调).{0,6}(?:声音|音色|情绪|性格|语速|音量)吗$"#)
        let delegated = Engine.allCases.contains { engine in
            ([engine.rawValue] + (SpokenNames.aliases[engine] ?? [])).contains { text.contains($0) }
        } && contains(#"让|请|叫|交给|派给|帮我|视频|片子|配音"#)
        if reported || delegated || contains(#"把.{0,8}(?:片子|视频|音乐|素材|旁白|音轨|配音).{0,6}(?:换|切|改|调)"#) {
            reply("仅讨论或转述时不修改袋鼠的声音。"); return
        }
        if let label = wanted, let choice = resolve(label) {
            let male = contains("男声|男性声音|男生的声音")
            let female = contains("女声|女性声音|女生的声音")
            if male != female, (male && choice.gender == "女" || female && choice.gender == "男") {
                reply("音色与要求不符，保持原状。"); return
            }
        }
        if let wanted, resolve(wanted) == nil {
            // Do not send a transcript or another task to the catalogue.
            let short = String(wanted.prefix(60))
            guard text.contains(VoiceRules.clean(short)) else {
                reply("音色库中没有精确匹配的声音，请核对音色名称。"); return
            }
            guard let k = readKey() else { reply("未能读取音色库的密钥，请在 Mac 上检查。"); return }
            pendingLookup = Task { [weak self] in
                async let pub = try? VoiceLibrary.search(key:k,query:short)
                async let mine = try? VoiceLibrary.search(key:k,query:short,isPrivate:true)
                let (a,b) = await (pub,mine); let options = (a ?? []) + (b ?? [])
                guard let self, !Task.isCancelled else { return }
                guard self.lastVoiceRequest == began, self.manualChange < began, self.pending == nil else {
                    reply("已跳过旧的声音设置。"); return
                }
                self.found = options + self.found; self.merge()
                self.change(args, began:began, reply:reply)
            }
            return
        }
        change(args, began:began, reply:reply)
    }

    func newUtterance() { lastVoiceRequest = nil }

    private func resolve(_ label:String) -> VoiceOption? {
        let name = VoiceRules.clean(label)
        guard !name.isEmpty else { return nil }
        if ["男声","男生","男音","男性","男","沐沐","木木","慕慕","牧牧","穆穆","目目","mumu"].contains(name) { return VoiceProfile.builtins[1] }
        if ["女声","女生","女音","女性","女","暖暖","默认","默认音色","nuannuan"].contains(name) { return VoiceProfile.builtins[0] }
        let match = voices.filter { VoiceRules.clean($0.name) == name || $0.id == label }
        if match.count == 1 { return match[0] }
        let short = voices.filter { VoiceRules.clean(String($0.name.components(separatedBy:" - ").first ?? "")) == name }
        return short.count == 1 ? short.first : nil
    }

    private func change(_ args:Object,began:Date,reply:@escaping (String)->Void) {
        var next = profile
        func value(_ k:String)->String? { args[k] as? String }
        func number(_ s:String) -> Double? {
            Double(s.lowercased().replacingOccurrences(of:"db",with:"").trimmingCharacters(in: CharacterSet(charactersIn:"x倍% ")))
        }
        if let label = value("voice") {
            guard let choice = resolve(label) else { reply("找不到唯一匹配的音色，请核对名称。没有更换。"); return }
            next.select(choice)
        }
        if let p = value("personality").flatMap(VoicePersonality.init(rawValue:)) { next.personality = p }
        if let e = value("emotion").flatMap(VoiceEmotion.init(rawValue:)) { next.emotion = e }
        if let name = value("nickname") { next.name = name }
        if let custom = value("style") { next.custom = custom; next.personality = .custom }
        if let s = value("intensity") {
            guard let n = number(s), (0...100).contains(n) else { reply("情绪强度需要在 0 到 100 之间。"); return }
            next.intensity = n / 100
        }
        if let s = value("speed") {
            let step = s.contains("快") ? 0.1 : (s.contains("慢") ? -0.1 : 0)
            let applied = previousSpeed.map { $0 >= began } == true
            guard let v = number(s) ?? (step != 0 ? profile.speed + (applied ? 0 : step) : nil), (0.5...1.5).contains(v) else {
                reply("语速需要在 0.5 到 1.5 倍之间。"); return
            }
            next.speed = v
        }
        if let s = value("volume") {
            let step = s.contains("大") ? 3.0 : (s.contains("小") ? -3.0 : 0)
            guard let v = number(s) ?? (step != 0 ? profile.volume + step : nil), (-20...16).contains(v) else {
                reply("音量增益范围是负 20 到 16 分贝。"); return
            }
            next.volume = v
        }
        next = next.normalized()
        guard next != profile else { reply("当前设置已经符合要求。" + profile.spokenSummary); return }
        stopPreview()
        requestReply = reply
        profile = next
        synchronize()
    }
}
