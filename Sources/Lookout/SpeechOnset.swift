import AVFoundation

/// Local pitch is corroboration for a *text* hypothesis, never a pause signal.
/// This filter has one writer (the engine's input render thread). It never owns
/// audio buffers, allocates per frame, invokes UI code or waits on a lock.
final class SpeechOnset: @unchecked Sendable {
    private let window: Int
    // Two 10 ms windows reduced to 8 kHz. Storage is allocated only on init.
    private var recent = [Float](repeating: 0, count: 160)
    private var offset = 0
    private var groupSum: Float = 0
    private var boundary: Int
    private var bucket = 0
    private var groupStart = 0
    private var frames = 0
    private var power: Float = 0
    private var peak: Float = 0
    private var mean: Float = 0
    private var floor: Float = 0.002
    private var strong = 0
    private var medium = 0
    private var sustained = 0
    private var quiet = 0
    private var reported = false

    init(sampleRate: Double) {
        window = max(80, Int((sampleRate / 100).rounded())) // 10 ms
        boundary = window / 80
    }

    // Only run this bounded check after the level gate passes. A vowel
    // repeats a similar waveform over a short pitch period. Random clicks,
    // typing and bursts of broadband noise usually do not. Unvoiced speech
    // still reaches MOSS without filtering.
    private func hasPitch() -> Bool {
        let newest = offset
        return recent.withUnsafeBufferPointer { wave in
            for lag in 18...100 { // approx. 80–444 Hz
                var product: Float = 0
                var energy: Float = 0
                for i in lag..<160 {
                    let a = wave[(i < 80 ? 80 - newest : newest) + i % 80]
                    let j = i - lag
                    let b = wave[(j < 80 ? 80 - newest : newest) + j % 80]
                    product += a * b
                    energy += a * a + b * b
                }
                if energy > 1e-6 && 2 * product >= 0.78 * energy { return true }
            }
            return false
        }
    }

    func process(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        var onset = false
        for sample in samples {
            power += sample * sample
            peak = max(peak, abs(sample))
            mean += sample
            frames += 1
            groupSum += sample
            if frames == boundary {
                recent[offset + bucket] = groupSum / Float(frames - groupStart)
                groupSum = 0
                groupStart = frames
                bucket += 1
                boundary = (bucket + 1) * window / 80
            }
            guard frames == window else { continue }
            let dc = mean / Float(window)
            let rms = max(0, power / Float(window) - dc * dc).squareRoot()
            for i in offset..<(offset + 80) { recent[i] -= dc }
            // VPIO leaves brief bursts
            // even when no one has spoken. Require a longer run for a weaker
            // signal; an isolated spike or click cannot borrow earlier frames.
            // MOSS still receives the full signal and can catch quiet speech.
            let clean = peak < 8 * rms && rms > 3.2 * floor
            strong = clean && rms >= 0.080 ? min(2, strong + 1) : 0
            medium = clean && rms >= 0.040 ? min(6, medium + 1) : 0
            sustained = clean && rms >= 0.018 ? min(11, sustained + 1) : 0
            floor += (min(rms, 0.06) - floor) * (rms < floor ? 0.045 : 0.003)
            if sustained > 0 {
                quiet = 0
                if !reported && (strong == 2 || medium == 6 || sustained == 11) && hasPitch() {
                    reported = true
                    onset = true
                }
            } else {
                quiet = min(14, quiet + 1)
                if quiet == 14 { reported = false }
            }
            offset = 80 - offset
            bucket = 0
            groupStart = 0
            boundary = window / 80
            frames = 0
            power = 0
            peak = 0
            mean = 0
        }
        return onset
    }

    // Use the same echo-cancelled mono output on the low-latency render path.
    func sink(wake: DispatchSourceUserDataOr) -> AVAudioSinkNode {
        AVAudioSinkNode { [self] _, count, input in
            let buffer = input.pointee.mBuffers
            guard buffer.mNumberChannels == 1, let ptr = buffer.mData,
                  Int(buffer.mDataByteSize) >= Int(count) * MemoryLayout<Float>.stride else { return noErr }
            let samples = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: Float.self), count: Int(count))
            if process(samples) { wake.or(data: 1) }
            return noErr
        }
    }
}

/// Playback-only evidence. A partial transcript never becomes a command.
/// Keep only a short normalized prefix for corroboration across snapshots.
struct SpokenInterjection {
    private var previous = ""
    private(set) var turn: String?
    private(set) var finalized = false
    var heldOnce = false

    static func words(_ raw: String) -> String {
        let words = VoiceRules.clean(String(raw.prefix(96))).filter { $0.isLetter || $0.isNumber }
        guard !words.isEmpty,
              !["好的", "是的", "对的", "没错", "okay", "ok", "uh", "um", "mhm", "嗯好的"].contains(words),
              !words.allSatisfy({ "嗯恩哦噢喔啊呀哎呃唔哈唉诶欸哼对好咳".contains($0) }) else { return "" }
        if ["噪音","噪声","杂音","背景噪音","背景噪声","音乐","咳嗽声","咳嗽","笑声","静音",
            "键盘声","按键声","敲键盘","键盘敲击声","点击声","敲打声","键盘敲打声","鼠标声","提示音","电脑提示音","系统提示音",
            "通知声","通知音","铃声","叮","叮咚","滴滴","嘀嗒","哒哒","嘀嘀","beep","ding","click","typing","keyboard","notification",
            "呼吸声","掌声","敲击声","风声","叹气声","清嗓子","环境音","背景音乐",
            "noise","backgroundnoise","silence","music","cough","coughing","inaudible","unk"].contains(words) {
            return ""
        }
        return words
    }

    mutating func partial(_ raw: String, stable: String?, id: String?, pitched: Bool) -> String? {
        guard !finalized else { return nil }
        if let id {
            if let turn, turn != id { return nil }
            turn = id
        }
        let words = Self.words(raw)
        defer { previous = words }
        guard !words.isEmpty else { return nil }
        if Self.direct(words) { return words }
        guard words.count >= 2 else { return nil }
        // Stable text is a confirmed prefix. Without it, require a matching
        // voiced onset or agreement between successive ASR snapshots.
        let confirmed = Self.words(stable ?? "")
        if confirmed.count >= 2 && words.hasPrefix(confirmed) { return words }
        if pitched || (previous.count >= 2 && words.hasPrefix(previous)) { return words }
        return nil
    }

    static func direct(_ words: String) -> Bool {
        ["停", "停下", "等", "等等", "等一下", "别", "不", "打住", "暂停", "换一个", "stop", "wait"].contains(words)
    }

    mutating func finish() {
        previous = ""
        finalized = true
    }
}
