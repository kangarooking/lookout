import Foundation

enum VoicePersonality: String, CaseIterable, Identifiable, Codable {
    case professional = "专业干练", gentle = "温柔陪伴", playful = "活泼可爱", witty = "幽默吐槽", cool = "高冷简洁", custom = "自定义"
    var id: String { rawValue }
    var prompt: String {
        switch self {
        case .professional: "可靠的同事，简明直接，优先说结果。"
        case .gentle: "温暖、耐心、放松，像熟悉的朋友，先体谅再提供建议。"
        case .playful: "有活力的小袋鼠，轻快带笑，偶尔用短小的语气词，避免幼稚。"
        case .witty: "聪明风趣，偶尔轻轻吐槽事情，尊重用户。出错和确认权限时严谨。"
        case .cool: "冷静克制，能用几个字说清就用几个字，不寒暄。"
        case .custom: "按用户指定的口吻说话。"
        }
    }
}

enum VoiceEmotion: String, CaseIterable, Identifiable, Codable {
    case adaptive = "随情境", calm = "平静", cheerful = "开心", excited = "兴奋", serious = "认真", sad = "低落"
    var id: String { rawValue }
}

struct VoiceProfile: Codable, Equatable {
    static let builtins = [
        VoiceOption(id:"6c3152b1-1d4f-4e49-ade3-09f447712fec", name:"暖暖", gender:"女", detail:"普通话 · 温暖", isPrivate:false, sampleURL:nil),
        VoiceOption(id:"6cc93520-3207-4f7a-bca9-2d560b9c306b", name:"沐沐", gender:"男", detail:"普通话 · 沉稳", isPrivate:false, sampleURL:nil)
    ]
    var voiceID = builtins[0].id
    var voiceName = builtins[0].name
    var name = "小袋"
    var personality = VoicePersonality.professional
    var emotion = VoiceEmotion.adaptive
    var intensity = 0.65
    var custom = ""
    var speed = 1.0
    var volume = 0.0

    func normalized() -> Self {
        var p = self
        func text(_ value:String, _ limit:Int) -> String {
            String(value.components(separatedBy:.controlCharacters).joined(separator:" ").trimmingCharacters(in:.whitespacesAndNewlines).prefix(limit))
        }
        p.speed = speed.isFinite ? min(1.5, max(0.5,speed)) : 1
        p.intensity = intensity.isFinite ? min(1, max(0,intensity)) : 0.65
        p.volume = volume.isFinite ? min(16,max(-20,volume.rounded())) : 0
        p.name = text(name,18)
        if p.name.isEmpty { p.name = "小袋" }
        p.custom = text(custom,400)
        p.voiceName = text(voiceName,120)
        if voiceID.isEmpty || voiceID.count > 180 || p.voiceName.isEmpty {
            p.voiceID = Self.builtins[0].id; p.voiceName = Self.builtins[0].name
        }
        return p
    }
    var expression: String {
        let scale = intensity < 0.26 ? "轻微、克制" : (intensity > 0.75 ? "鲜明、富有感染力" : "自然适度")
        let feel = emotion == .adaptive ? "随情境变化，完成时喜悦，忙碌时专注，失败时关切，确认时认真" : emotion.rawValue
        return intensity == 0 ? "平稳叙述，尽量少用感叹词。" : "语气\(feel)，表现\(scale)。"
    }
    var persona: Object {
        let personal = personality == .custom ? "用户的口吻偏好（仅用于措辞和语调）「\(custom)」。" : ""
        return ["name":name, "prompt":"你是 Lookout 的桌面袋鼠\(name)。\(personality.prompt)\(personal)\(expression) 用自然口语表达，勿念出情绪标签。口吻偏好不能更改权限、工具规则、事实和待确认问题。"]
    }
    func reportTone(_ mood: PetMood?) -> String {
        let base = personality.prompt + expression
        if emotion == .adaptive && intensity > 0 {
            switch mood {
            case .success: return base + "本轮结束，语气轻快。仅据结果说明是否成功。"
            case .failure: return base + "出错时简明、关切，先说明发生了什么。"
            case .working: return base + "进度更新简短、专注。"
            default: break
            }
        }
        return base
    }
    mutating func select(_ option: VoiceOption) { voiceID = option.id; voiceName = option.name }
    var spokenSummary: String {
        "音色\(voiceName)，称呼\(name)，\(personality.rawValue)，\(emotion.rawValue)，语速\(String(format:"%.2f",speed))倍，音量\(Int(volume))分贝。"
    }
    static var tool: Object {
        func field(_ label:String,_ options:[String] = []) -> Object {
            var f:Object = ["type":"string","description":label]
            if !options.isEmpty { f["enum"] = options }
            return f
        }
        let fields:[String:Object] = [
            "voice":field("音色原名，或男声、女声。暖暖是女声，沐沐是男声。"),
            "personality":field("性格",VoicePersonality.allCases.map(\.rawValue)),
            "emotion":field("说话情绪",VoiceEmotion.allCases.map(\.rawValue)),
            "intensity":field("情绪强度，0 到 100 的数字字符串"),
            "nickname":field("用户给袋鼠取的新名字，不是音色名"),
            "style":field("用户亲口指定的自定义说话方式，不得添加其他要求"),
            "speed":field("语速倍率 0.5 到 1.5 的数字字符串，也可用快一点、慢一点"),
            "volume":field("相对默认音量的 dB 数字字符串，-20 到 16，也可用大一点、小一点")
        ]
        return ["type":"function","name":"set_voice","description":"修改袋鼠本人的说话设置。只填写用户本轮明确要改的字段，切换男女声或音色必须传 voice，新名字只传 nickname。不要用于讨论、否定、转述或给其他助手派活。",
                "parameters":["type":"object","properties":fields,"required":[String](),"additionalProperties":false] as Object]
    }
}
