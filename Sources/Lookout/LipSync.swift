import Accelerate
import Foundation

struct LipPose: Equatable, Sendable {
    var open: Double
    var round: Double
    var wide: Double

    static let rest = LipPose(open: 0, round: 0, wide: 0)

    func blend(to other: LipPose, fraction: Double) -> LipPose {
        let t = min(1, max(0, fraction))
        return LipPose(open: open + (other.open - open) * t,
                       round: round + (other.round - round) * t,
                       wide: wide + (other.wide - wide) * t)
    }
}

/// One continuous 48 kHz mono s16le stream. Feed it on a single thread, then
/// sample at the audible PCM position. It never reads mic data or transcripts.
final class LipAnalyzer {
    private static let hop = 480       // 10 ms
    private static let window = 1440   // 30 ms
    private static let log2Size: vDSP_Length = 11
    private static let size = 1 << log2Size
    private static let hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                                          count: window, isHalfWindow: false)
    // Compensate for vocal spectral tilt before comparing broad resonance bands.
    private static let weights = (0..<(size / 2)).map { Float(pow(Double($0) * 48 / Double(size), 1.6)) }
    private let fft = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2))
    private var raw = [Int16](repeating: 0, count: window)
    private var signal = [Float](repeating: 0, count: size)
    private var real = [Float](repeating: 0, count: size / 2)
    private var imag = [Float](repeating: 0, count: size / 2)
    private var power = [Float](repeating: 0, count: size / 2)
    private var tail = Data(count: (window - hop) * 2)
    private var byteCount = 0
    private var finished = false
    private var firstFrame = 0
    private var frames = [LipPose]()
    var sampleCount: Int { byteCount / 2 }

    deinit {
        if let fft { vDSP_destroy_fftsetup(fft) }
    }

    func append(_ pcm: Data) {
        guard !finished, !pcm.isEmpty else { return }
        byteCount += pcm.count
        tail.append(pcm)
        process()
    }

    /// Pad the final overlapping windows for an offline recording. Trailing
    /// padding and an incomplete final sample are never part of the timeline.
    func finish() {
        guard !finished else { return }
        finished = true
        if !tail.count.isMultiple(of: 2) { tail.removeLast() }
        tail.append(Data(count: Self.window * 2))
        process()
        tail.removeAll()
    }

    func pose(at sample: Int) -> LipPose {
        guard sample >= 0, sample < sampleCount, let last = frames.last else { return .rest }
        // Window 0 is centred at -5 ms. One hop of lead compensates for the
        // low-pass smoothing below. At a live packet edge, hold the latest pose.
        let position = Double(sample) / Double(Self.hop) + 1.5
        let index = Int(position) - firstFrame
        guard index >= 0 else { return .rest }
        guard index + 1 < frames.count else { return last }
        return frames[index].blend(to: frames[index + 1], fraction: position - floor(position))
    }

    /// Retire completed audio in batches, retaining overlap for interpolation.
    func discard(before sample: Int) {
        let n = min(frames.count - 1, sample / Self.hop - firstFrame)
        guard n >= 100 else { return }
        frames.removeFirst(n)
        firstFrame += n
    }

    private func process() {
        var offset = 0
        let length = Self.window * 2
        while tail.count - offset >= length {
            // An arbitrary Data slice may be unaligned, or split a 16-bit sample.
            // Both supported Mac architectures use native little-endian Int16.
            _ = raw.withUnsafeMutableBytes { target in
                tail.copyBytes(to: target, from: offset..<(offset + length))
            }
            let target = estimate()
            let previous = frames.last ?? .rest
            let pose = previous.blend(to: target, fraction: target == .rest ? 0.54 : 0.41)
            frames.append(target == .rest && max(pose.open, pose.round, pose.wide) < 0.02 ? .rest : pose)
            offset += Self.hop * 2
        }
        if offset > 0 { tail = tail.subdata(in: offset..<tail.count) }
    }

    private func estimate() -> LipPose {
        let n = vDSP_Length(Self.window)
        vDSP_vflt16(raw, 1, &signal, 1, n)
        var mean: Float = 0
        vDSP_meanv(signal, 1, &mean, n)
        var bias = -mean
        vDSP_vsadd(signal, 1, &bias, &signal, 1, n)
        vDSP_vmul(signal, 1, Self.hann, 1, &signal, 1, n)
        var rms: Float = 0
        vDSP_rmsqv(signal, 1, &rms, n)
        let level = Double(rms) / (32768 * sqrt(0.375))
        guard level > 0.003, let fft else { return .rest }

        let bins = vDSP_Length(Self.size / 2)
        real.withUnsafeMutableBufferPointer { r in
            imag.withUnsafeMutableBufferPointer { i in
                var spectrum = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                signal.withUnsafeBytes { bytes in
                    vDSP_ctoz(bytes.bindMemory(to: DSPComplex.self).baseAddress!, 2, &spectrum, 1, bins)
                }
                vDSP_fft_zrip(fft, &spectrum, 1, Self.log2Size, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&spectrum, 1, &power, 1, bins)
            }
        }
        vDSP_vmul(power, 1, Self.weights, 1, &power, 1, bins)

        // Soft membership in vowel families. F1 tends to rise as the jaw
        // lowers. A higher F2 favours spread lips (衣), a lower F2 favours
        // rounding (乌、哦). These are acoustic cues, not phoneme labels.
        func band(_ lo: Int, _ hi: Int) -> Double {
            let range = (lo * Self.size / 48_000)..<(hi * Self.size / 48_000)
            return Double(vDSP.sum(power[range]))
        }
        func ramp(_ x: Double, _ lo: Double, _ hi: Double) -> Double {
            let t = min(1, max(0, (x - lo) / (hi - lo)))
            return t * t * (3 - 2 * t)
        }
        let bass = band(100, 420), mid = band(420, 630), low = band(630, 1050)
        let back = band(1050, 1500), central = band(1500, 1940), front = band(1940, 3350)
        let high = band(3350, 9800)
        let first = bass + mid + low + 1e-10
        let vowels = first + back + central + front
        let fricative = ramp(high / (high + vowels), 0.42, 0.87)
        let jaw = ramp((low + 0.48 * mid) / first, 0.035, 0.55)
        let spread = ramp((front + 0.36 * central) / vowels, 0.035, 0.33)
        let rounded = (1 - ramp((0.7 * back + central + front) / vowels, 0.018, 0.18))
                    * ramp((low + 0.4 * mid) / first, 0.01, 0.14)
                    * (1 - 0.83 * ramp(low / first, 0.36, 0.9))
        let gate = ramp(level, 0.003, 0.017)
        let strength = 0.55 + 0.45 * ramp(level, 0.012, 0.085)
        let narrowing = rounded * (0.32 + 0.56 * ramp(bass / first, 0.1, 0.59))
        let opening = (0.32 + 0.64 * jaw * (1 - narrowing)) * strength
        // Sibilants can be louder than adjacent vowels despite a narrow mouth.
        return LipPose(open: gate * (opening * (1 - fricative) + 0.16 * fricative),
                       round: gate * rounded * (1 - fricative),
                       wide: gate * (spread * (1 - fricative) + 0.52 * fricative))
    }
}
