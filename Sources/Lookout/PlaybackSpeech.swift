import Foundation
import Accelerate

/// The reference is the audio actually submitted for this reply. Don't compare
/// with the packet currently arriving from the network: it can be seconds ahead.
final class PlaybackReference {
    private var samples = [Float]()
    private var offset = 0
    private var sum: Float = 0
    private var count = 0
    private var heard = 0
    private var prior: Float = 0

    func append(_ pcm48: Data) {
        pcm48.withUnsafeBytes { bytes in
            for i in 0..<(bytes.count / 2) {
                sum += Float(bytes.loadUnaligned(fromByteOffset:i * 2, as:Int16.self))
                count += 1
                if count == 6 {
                    let value = sum / (6 * 32768)
                    samples.append(value - 0.91 * prior)
                    prior = value
                    sum = 0
                    count = 0
                }
            }
        }
        // Limit even an abnormally large queue to three minutes of 8 kHz audio.
        if samples.count > 8_000 * 180 { trim(samples.count - 8_000 * 150) }
    }

    private func trim(_ n: Int) {
        samples.removeFirst(n)
        offset += n
    }

    func advance(to position48: Int?) {
        if let position48 { heard = max(heard, position48 / 6) }
        let obsolete = min(samples.count, heard - offset - 6_000)
        if obsolete > 16_000 { trim(obsolete) }
    }

    private var expectedEnd: Int?
    private var confidence = 0
    private var previousEnd: Int?

    /// Normalized cross-correlation over plausible tap + room delays, allowing
    /// for clock jitter. Match relative waveform, not speaker or input volume.
    func isEcho(_ samples8: [Float], duringSpeech: Bool) -> Bool {
        guard !samples8.isEmpty else { return false }
        var mic8 = samples8
        for i in 1..<mic8.count { mic8[i] -= 0.91 * samples8[i-1] }
        mic8[0] = 0
        if let expectedEnd { self.expectedEnd = expectedEnd + 256 }
        confidence = max(0, confidence - 1)
        let start = max(0,heard - offset - 4_800)
        let end = min(samples.count, heard - offset + 800)
        let n = mic8.count
        guard end - start >= n else { return false }
        let total = end - start - n + 1
        let energy = vDSP.sumOfSquares(mic8)
        guard energy > 1e-5 else { return false }
        var dots = [Float](repeating:0,count:total)
        samples.withUnsafeBufferPointer { x in
            vDSP_conv(x.baseAddress! + start, 1, mic8, 1, &dots, 1, vDSP_Length(total), vDSP_Length(n))
        }
        var norm = vDSP.sumOfSquares(samples[start..<(start+n)])
        var best: Float = 0, aligned: Float = 0
        var match = 0
        let expected = (expectedEnd ?? -1000) - (offset + start + n)
        for i in 0..<total {
            if norm > 1e-5 {
                let score = dots[i] * dots[i] / norm
                if score > best { match = i; best = score }
                if abs(i - expected) < 10 { aligned = max(aligned,score) }
            }
            if i+1 < total {
                let a = samples[start+i], b = samples[start+i+n]
                norm += b*b - a*a
            }
        }
        // Once the acoustic path has been measured, a matching pitch at an
        // unrelated lag is not evidence of echo (a person can say "停").
        // A separate consonant onset can be followed by a vowel that still
        // contains playback. Require a stronger match during this overlap.
        let minimum: Float = duringSpeech ? 0.76 : 0.42
        if confidence > 0 && aligned / energy >= minimum*minimum {
            confidence = 14
            return true
        }
        let bestEnd = start + offset + match + n
        defer { previousEnd = bestEnd }
        let consistent = previousEnd.map { abs($0 + 256 - bestEnd) <= 6 } ?? false
        if (confidence == 0 || consistent || best/energy > 0.88*0.88) && best / energy > max(0.56*0.56,minimum*minimum) {
            expectedEnd = start + offset + match + n
            confidence = 14
            return true
        }
        return false
    }
}

/// One per duplex session. Runs serially after resampling, outside Core Audio's
/// render callback. One 20 ms packet in, one out, including when suppressing
/// noise. No file, network service, second mic or audio-device reconfiguration.
final class PlaybackSpeech {
    struct Decision {
        let packet: Data
        var strong = false
    }
    private struct Frame {
        let probability: Float
        let level: Float
        let voiced: Bool
        let broad: Bool
        let echo: Bool
    }

    private let detector: SileroDetector
    private let window = vDSP.window(ofType:Float.self, usingSequence:.hanningDenormalized, count:512, isHalfWindow:false)
    private let fft = try? vDSP.DiscreteFourierTransform<Float>(count:512, direction:.forward, transformType:.complexComplex, ofType:Float.self)
    private static let zeros = [Float](repeating:0,count:512)
    private static let silence = Data(count:640)
    private var input = [Float]()
    private var previous = [Float]()
    private var frames = [Frame]()
    private var pending = [Data]()
    private var tail = 0
    private var open = 0
    private var lastSpeech = -1000
    private var sentStrong = false
    private(set) var tick = 0
    private(set) var filtered = 0
    private(set) var echoFrames = 0
    private(set) var openings = 0

    // Keep enough of the start for plosives, English names and quiet speech.
    static let lookback = 15
    var recentVoice: Bool { tick - lastSpeech <= 34 }
    var protected: Bool { tail > 0 || !pending.isEmpty }
    var delay: TimeInterval { Double(pending.count) * 0.02 }
    private(set) var voiceStart: Date?

    init?(weights: Data) {
        guard let model = SileroDetector(weights:weights) else { return nil }
        detector = model
    }

    static func bundled() -> PlaybackSpeech? {
        guard let url = Bundle.main.url(forResource:"Silero16k",withExtension:"bin"),
              let data = try? Data(contentsOf:url,options:.mappedIfSafe) else { return nil }
        return PlaybackSpeech(weights:data)
    }

    private func reset() {
        input.removeAll(keepingCapacity:true)
        previous.removeAll(keepingCapacity:true)
        frames.removeAll(keepingCapacity:true)
        pending.removeAll(keepingCapacity:true)
        detector.reset()
        lastSpeech = -1000
        voiceStart = nil
        open = 0
        sentStrong = false
    }

    /// Alert tones can be periodic enough to look voiced, even to a neural
    /// detector. Reject spectra dominated by just one or two sine waves.
    private func concentration(_ wave: [Float]) -> (Float,Float) {
        guard let fft else { return (1,1) }
        let parts = fft.transform(real:vDSP.multiply(wave,window), imaginary:Self.zeros)
        let power = vDSP.add(vDSP.multiply(parts.real,parts.real), vDSP.multiply(parts.imaginary,parts.imaginary))
        var peak: Float = 0
        var largest = [Float](repeating:0,count:6)
        var total: Float = 0
        for i in 0...256 {
            let e = power[i]
            total += e
            if i >= 2 { peak = max(peak,e + power[i-1] + power[i-2]) }
            if e > largest[5] {
                var j = 5
                while j > 0, e > largest[j-1] { largest[j] = largest[j-1]; j -= 1 }
                largest[j] = e
            }
        }
        guard total > 0 else { return (1,1) }
        return (peak/total,largest.reduce(0,+)/total)
    }

    /// One click may have a resonant tail. Require multiple cycles of speech
    /// with both a credible fundamental and energy in different harmonics.
    private func periodic(_ x: [Float]) -> Bool {
        x.withUnsafeBufferPointer { ptr in
            let base = ptr.baseAddress!
            var total = vDSP.sumOfSquares(x) * 2
            for lag in 1...220 {
                total -= x[lag-1]*x[lag-1] + x[x.count-lag]*x[x.count-lag]
                guard lag >= 36 else { continue }
                var dot: Float = 0
                vDSP_dotpr(base,1,base+lag,1,&dot,vDSP_Length(x.count-lag))
                if 2*dot > 0.64*total { return true }
            }
            return false
        }
    }

    private func measure(_ wave: [Float], reference: PlaybackReference?) -> Frame {
        let x = vDSP.add(-vDSP.mean(wave),wave)
        var half = [Float](repeating:0,count:256)
        for i in 0..<256 { half[i] = (x[2*i] + x[2*i+1]) * 0.5 }
        defer { previous = half }
        let onset = frames.suffix(6).filter { $0.broad && !$0.voiced }.count >= 2
        if let reference, reference.isEcho(previous + half, duringSpeech:onset) {
            echoFrames += 1
            _ = detector.score(Self.zeros)
            return Frame(probability:0, level:0, voiced:false, broad:false, echo:true)
        }
        let gain: Float = vDSP.maximumMagnitude(wave) < 0.03 && !frames.contains(where: \.echo) ? 3 : 1
        let p = detector.score(gain > 1 ? vDSP.multiply(gain,wave) : wave)
        guard vDSP.rootMeanSquare(x) > 0.00065 else {
            return Frame(probability:0, level:0, voiced:false, broad:false, echo:false)
        }
        let (peak,top) = concentration(x)
        let voiced = p > 0.72 && top < 0.984 && peak < 0.90 && periodic(x)
        return Frame(probability:p, level:vDSP.rootMeanSquare(x), voiced:voiced, broad:p > 0.20 && peak < 0.58 && top < 0.88, echo:false)
    }

    private func analyze(_ x: [Float], reference: PlaybackReference?) -> Bool {
        let now = measure(x,reference:reference)
        frames.append(now)
        if frames.count > 12 { frames.removeFirst() }
        let recent = frames.suffix(4)
        guard !now.echo else { return false }
        let varied = frames.suffix(7).contains(where:\.broad)
        let plosive = frames.suffix(6).filter { $0.broad && !$0.voiced }.count >= 2
            && now.voiced && now.probability > 0.97 && now.level > 0.0012
        let speech = plosive || (frames.suffix(2).filter(\.voiced).count == 2 && recent.contains { $0.probability > 0.80 })
            || (recent.filter { $0.probability > 0.94 }.count >= 3 && recent.contains(where:\.voiced)
                && recent.contains(where:\.broad))
        let distinct = recent.contains { $0.probability > 0.90 }
        // An impact excites several frequencies which then quickly die
        // away. Don't unlock on a decaying tail merely because it rings.
        let loudest = frames.suffix(8).map(\.level).max() ?? 0
        let fading = now.level < loudest * 0.50 && !frames.contains(where:\.echo)
        let separate = recent.allSatisfy { !$0.echo } || plosive || now.probability > 0.98
        // With a recent echo, don't open the stream for a single
        // mismatched 32 ms frame of a continuing speaker signal.
        let overlap = frames.contains(where:\.echo)
        let sustained = frames.suffix(8).filter { $0.probability > 0.88 }.count >= 4
        let near = !overlap || (sustained && frames.filter(\.broad).count >= 2) || (plosive && now.level > 0.025)
        if !fading && speech && varied && distinct && separate && near {
            if open == 0 {
                openings += 1
                sentStrong = false
                voiceStart = Date().addingTimeInterval(-delay)
            }
            lastSpeech = tick
            open = 32
        } else if open > 0 && now.voiced && varied && now.probability > 0.8 {
            // Don't clip a quieter syllable in an established utterance.
            // This tail extension cannot open a closed channel.
            lastSpeech = tick
            open = max(open, 24)
        }
        guard !sentStrong, open > 0, speech, frames.count == 12, !frames.contains(where:\.echo),
              frames.filter({ $0.probability > 0.92 }).count >= 10,
              frames.filter(\.voiced).count >= 5, frames.filter(\.broad).count >= 3 else { return false }
        sentStrong = true
        return true
    }

    func push(_ packet: Data, playing: Bool, reference: PlaybackReference?) -> Decision {
        tick += 1
        if playing { tail = Self.lookback } else if tail > 0 { tail -= 1 }
        guard tail > 0 || open > 0 else {
            if !pending.isEmpty { reset() }
            return Decision(packet:packet)
        }
        guard packet.count == 640 else { return Decision(packet:Self.silence) }
        packet.withUnsafeBytes { bytes in
            for i in 0..<320 {
                input.append(Float(bytes.loadUnaligned(fromByteOffset:2*i, as:Int16.self))/32768)
            }
        }
        var strong = false
        if input.count >= 512 {
            strong = analyze(Array(input.prefix(512)),reference:reference)
            input.removeFirst(512)
        }
        pending.append(packet)
        let earlier = pending.count > Self.lookback ? pending.removeFirst() : Self.silence
        if open > 0 {
            open -= 1
            return Decision(packet:earlier,strong:strong)
        }
        filtered += 1
        return Decision(packet:Self.silence)
    }
}
