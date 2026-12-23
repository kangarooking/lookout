import AVFoundation
import Foundation
import OSLog

// The input tap runs on an audio thread, outside the main actor. AVAudioConverter
// retains resampling state across callbacks. Silence follows the same path as speech.
final class MossPCMInput: @unchecked Sendable {
    // A tap normally delivers sequential callbacks. Never block a real-time
    // thread or process the same resampler concurrently during a route change.
    private let gate = NSLock()
    private let converter: AVAudioConverter
    private var remainder = Data()

    init?(format: AVAudioFormat) {
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else { return nil }
        converter.primeMethod = .none
        self.converter = converter
    }

    struct Batch {
        let packets: [Data]
        let level: Double
    }

    func convert(_ input: AVAudioPCMBuffer) -> Batch? {
        guard gate.try() else { return nil }
        defer { gate.unlock() }
        guard input.format == converter.inputFormat else { return nil }
        let count = ceil(Double(input.frameLength) * 16_000 / input.format.sampleRate)
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                            frameCapacity: AVAudioFrameCount(count) + 32) else { return nil }
        var supplied = false
        var error: NSError?
        let result = converter.convert(to: output, error: &error) { _, status in
            guard !supplied else { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        guard result != .error, let pcm = output.int16ChannelData?[0] else { return nil }
        let samples = UnsafeBufferPointer(start: pcm, count: Int(output.frameLength))
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        let rms = sqrt(energy / Double(max(1, samples.count))) / 32768
        remainder.append(UnsafeRawBufferPointer(samples).bindMemory(to: UInt8.self))
        var packets: [Data] = []
        while remainder.count >= 640 { // 320 mono samples, 20 ms
            packets.append(remainder.prefix(640))
            remainder.removeFirst(640)
        }
        return Batch(packets: packets, level: min(1, sqrt(rms) * 1.8))
    }
}

enum MossAudioError: Error {
    case unavailable, configurationChanged, invalidPacket, retryStandard
}

/// One scheduled buffer in the player's 48 kHz sample clock. Adjacent packets
/// share analysis windows. If a network gap drains the player, the next packet
/// starts a fresh stream at the new render position, without storing the gap.
struct MossPlaybackSpan {
    let start: Int
    let end: Int
    private let origin: Int
    private let lips: LipAnalyzer

    init(_ pcm: Data, rendered: Int, after previous: MossPlaybackSpan?) {
        if let previous, previous.end >= rendered {
            start = previous.end
            origin = previous.origin
            lips = previous.lips
        } else {
            start = rendered
            origin = rendered
            lips = LipAnalyzer()
        }
        end = start + pcm.count / 2
        lips.append(pcm)
    }

    func pose(at heard: Int) -> LipPose? {
        guard heard >= start, heard < end else { return nil }
        return lips.pose(at: heard - origin)
    }

    func retire() { lips.discard(before: end - origin) }
}

@MainActor
protocol MossAudioIO: AnyObject {
    var requiresOutputGate: Bool { get }
    /// nil when no output is playing, .rest during silence inside a clip.
    var currentLipPose: LipPose? { get }
    /// Source PCM position at the output, excluding any renderer underruns.
    func playbackPosition(_ run: String) -> (heard: Int, queued: Int)?
    func start(input: @escaping (MossPCMInput.Batch) -> Void, onset: @escaping () -> Void, fault: @escaping () -> Void) throws
    func expectDispatch(_ run: String)
    func toolStarted(_ run: String)
    func buffering(_ run: String) -> Bool
    func play(_ pcm: Data, run: String, finished: @escaping () -> Void) throws
    /// Nothing else to wait for (end of speech, or a brief backchannel).
    func flush(_ run: String)
    func release(_ run: String) -> Int
    func pause(_ run: String)
    func resume(_ run: String)
    func stop()
}

extension MossAudioIO {
    func expectDispatch(_ run: String) {}
    func toolStarted(_ run: String) {}
    func buffering(_ run: String) -> Bool { false }
    var requiresOutputGate: Bool { false }
    var currentLipPose: LipPose? { nil }
    func playbackPosition(_ run: String) -> (heard: Int, queued: Int)? { nil }
    func flush(_ run: String) {}
}

// The first packet sometimes contains just the beginning of a syllable.
// Wait once per response, never per packet. The lead is measured in playable
// 48 kHz frames, with a wall-clock bound even if the stream stalls.
struct MossPreroll {
    let target: Int
    let limitMS: Int

    init(firstFrames: Int, limit: Int) {
        // The longer (~300 ms) first packets in the field traces were followed
        // by gaps of up to 514 ms. Small evenly paced packets need less lead.
        let longPrefix = firstFrames >= 240 * 48
        target = (longPrefix ? 480 : 240) * 48
        limitMS = min(limit, longPrefix ? 560 : 180)
    }

    // Some replies start speaking before asking for the tool. Hold only
    // that opening, never ordinary conversation or a complete audio clip.
    init(dispatchStarted: Bool) {
        target = 3200 * 48
        limitMS = dispatchStarted ? 3600 : 1350
    }
}

@MainActor
final class MossAudio: MossAudioIO {
    // Fall back only for this connection. A newly selected device may support VPIO.
    let requiresOutputGate: Bool
    private let prerollLimitMS: Int
    private static let log = Logger(subsystem: "cn.lookout.agent", category: "Playback")

    init(standard: Bool = false, engine: AVAudioEngine = AVAudioEngine(), prerollLimitMS: Int = 560) {
        requiresOutputGate = standard
        self.engine = engine
        self.prerollLimitMS = prerollLimitMS
    }

    private var wake: DispatchSourceUserDataOr?
    private var detector: AVAudioSinkNode?
    private let engine: AVAudioEngine
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    // Keep the engine graph fixed while playing. A backchannel can overlap a reply.
    private var players = [AVAudioPlayerNode(), AVAudioPlayerNode()]
    private var tapInstalled = false
    private var change: NSObjectProtocol?
    private var dispatchOpenings = Set<String>()
    private var active: [String: Track] = [:]

    @MainActor private final class Track {
        let node: AVAudioPlayerNode
        var acknowledged = 0
        struct Chunk {
            let id: Int
            let sourceOffset: Int
            let span: MossPlaybackSpan
            let finished: () -> Void
        }
        var nextID = 0
        var sourceFrames = 0
        var played = Set<Int>()
        var queue: [Chunk] = []
        var preroll: MossPreroll
        var deadline: Task<Void, Never>?
        var ready = false
        var gaps = 0
        var missedFrames = 0
        var pauses = 0
        let firstPacket = ProcessInfo.processInfo.systemUptime
        var leadMS: Int?
        var pausedAt: Int?  // frozen render position; playerTime can be nil while paused
        var rendered: Int {
            guard ready else { return 0 }
            if let pausedAt { return pausedAt }
            guard let at = node.lastRenderTime, let t = node.playerTime(forNodeTime: at),
                  t.isSampleTimeValid, t.sampleRate > 0 else { return acknowledged }
            return max(0, Int(Double(t.sampleTime) * 48_000 / t.sampleRate))
        }
        var heard: Int {
            let latency = pausedAt == nil ? node.outputPresentationLatency : 0
            return rendered - (latency.isFinite ? Int(max(0, latency) * 48_000) : 0)
        }
        init(_ node: AVAudioPlayerNode, preroll: MossPreroll) {
            self.node = node
            self.preroll = preroll
        }

        func startIfReady() {
            guard ready, pausedAt == nil, !queue.isEmpty, !node.isPlaying else { return }
            if leadMS == nil {
                leadMS = Int((ProcessInfo.processInfo.systemUptime - firstPacket) * 1000)
            }
            node.play()
        }
    }

    var currentLipPose: LipPose? {
        guard !active.isEmpty, engine.isRunning else { return nil }
        var pose: LipPose?
        for track in active.values where track.pausedAt == nil && !track.queue.isEmpty && track.node.isPlaying {
            let sample = track.heard
            // A .dataPlayedBack callback can arrive one or more UI frames late.
            guard let chunk = track.queue.first(where: { $0.span.end > sample }),
                  let candidate = chunk.span.pose(at: sample) else { continue }
            // A short acknowledgement may overlap the main reply. Do not let
            // its silent tail mask the mouth movement of the other player.
            if candidate.open > (pose?.open ?? -1) { pose = candidate }
        }
        return pose
    }

    func playbackPosition(_ run: String) -> (heard: Int, queued: Int)? {
        guard let track = active[run], track.pausedAt == nil, engine.isRunning,
              track.node.isPlaying else { return nil }
        let sample = track.heard
        guard let chunk = track.queue.first(where: { $0.span.end > sample }),
              sample >= chunk.span.start else { return nil }
        return (chunk.sourceOffset + sample - chunk.span.start, track.sourceFrames)
    }

    func start(input: @escaping (MossPCMInput.Batch) -> Void, onset: @escaping () -> Void, fault: @escaping () -> Void) throws {
        if requiresOutputGate {
            try configure(voiceProcessing:false, input:input, onset:onset, fault:fault)
            return
        }
        do {
            try configure(voiceProcessing:true, input:input, onset:onset, fault:fault)
        } catch {
            // A failed VoiceProcessingIO unit cannot be reused. Rebuild the
            // graph, then let MossVoice gate capture while playing audio.
            stop()
            if engine.inputNode.isVoiceProcessingEnabled {
                try? engine.inputNode.setVoiceProcessingEnabled(false)
            }
            // CoreAudio releases the aggregate asynchronously. A new graph
            // created immediately can bind to a device reporting zero outputs.
            throw MossAudioError.retryStandard
        }
    }

    // VPIO's *client* streams must agree even when CoreAudio exposes e.g.
    // nine raw input/reference channels and a stereo built-in output.
    // Never use that aggregate's raw format as processed microphone PCM.
    nonisolated static func duplexFormat(rate: Double) throws -> AVAudioFormat {
        guard rate.isFinite, rate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate:rate,channels:1) else {
            throw MossAudioError.unavailable
        }
        return format
    }

    // Keep the same playback graph for device output and offline rendering.
    // Connecting it alone neither creates an input tap nor starts the engine.
    @discardableResult func connectPlayback() -> AVAudioFormat {
        for player in players {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        return format
    }

    private func configure(voiceProcessing:Bool, input:@escaping (MossPCMInput.Batch)->Void,
                           onset:@escaping ()->Void, fault:@escaping ()->Void) throws {
        _ = engine.outputNode.outputFormat(forBus:0)
        let mic = engine.inputNode
        let identity = ObjectIdentifier(engine)
        if voiceProcessing {
            try mic.setVoiceProcessingEnabled(true)
            guard mic.isVoiceProcessingEnabled else { throw MossAudioError.unavailable }
        }
        let hardware = mic.inputFormat(forBus: 0)
        guard hardware.channelCount > 0, hardware.sampleRate > 0,
              engine.outputNode.outputFormat(forBus: 0).channelCount > 0 else {
            throw MossAudioError.unavailable
        }
        let route = voiceProcessing ? try Self.duplexFormat(rate:engine.outputNode.outputFormat(forBus:0).sampleRate) : nil
        guard let encoder = MossPCMInput(format:route ?? mic.outputFormat(forBus:0)) else {
            throw MossAudioError.unavailable
        }
        connectPlayback()
        if let route {
            engine.connect(engine.mainMixerNode, to:engine.outputNode, format:route)
            let signal = DispatchSource.makeUserDataOrSource(queue: .main)
            signal.setEventHandler { [weak self] in
                guard let self, self.tapInstalled, ObjectIdentifier(self.engine) == identity else { return }
                onset()
            }
            signal.activate()
            wake = signal
            let sink = SpeechOnset(sampleRate: route.sampleRate).sink(wake: signal)
            detector = sink
            engine.attach(sink)
            engine.connect(mic, to: sink, format: route)
        }
        mic.installTap(onBus: 0, bufferSize: 960, format: route) { @Sendable [weak self] samples, _ in
            let batch = encoder.convert(samples)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.tapInstalled, ObjectIdentifier(self.engine) == identity else { return }
                if let batch { input(batch) } else { fault() }
            }
        }
        tapInstalled = true
        if let route {
            guard mic.outputFormat(forBus:0) == route, engine.outputNode.inputFormat(forBus:0) == route else {
                throw MossAudioError.unavailable
            }
        }
        engine.prepare()
        try engine.start()
        change = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { _ in
            DispatchQueue.main.async { fault() }
        }
    }

    nonisolated static func decoded(_ pcm: Data, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 960_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(pcm.count / 2)),
              let channel = buffer.floatChannelData?[0] else { throw MossAudioError.invalidPacket }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { bytes in
            for i in 0..<(pcm.count / 2) {
                let value = bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                channel[i] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        return buffer
    }

    func expectDispatch(_ run: String) {
        if active[run] == nil && prerollLimitMS > 0 { dispatchOpenings.insert(run) }
    }

    func buffering(_ run: String) -> Bool { active[run]?.ready == false }

    func toolStarted(_ run: String) {
        guard dispatchOpenings.remove(run) != nil, let track = active[run], !track.ready else { return }
        track.preroll = MossPreroll(dispatchStarted:true)
        armDeadline(run, track)
    }

    private func armDeadline(_ run: String, _ track: Track) {
        track.deadline?.cancel()
        // Bound the total wait from the first frame, including tool time.
        let elapsed = Int(1000 * (ProcessInfo.processInfo.systemUptime - track.firstPacket))
        let remaining = max(0, track.preroll.limitMS - elapsed)
        track.deadline = Task { [weak self, weak track] in
            do { try await Task.sleep(for: .milliseconds(remaining)) } catch { return }
            guard let self, let track, !Task.isCancelled, self.active[run] === track else { return }
            self.flush(run)
        }
    }

    func play(_ pcm: Data, run: String, finished: @escaping () -> Void) throws {
        guard engine.isRunning else { throw MossAudioError.configurationChanged }
        let buffer = try Self.decoded(pcm, format: format)
        if active[run] == nil {
            guard let player = players.first(where: { node in !active.values.contains { $0.node === node } })
            else { throw MossAudioError.unavailable }
            let lead = dispatchOpenings.contains(run) ? MossPreroll(dispatchStarted:false)
                : MossPreroll(firstFrames: pcm.count / 2, limit: prerollLimitMS)
            active[run] = Track(player, preroll: lead)
        }
        guard let track = active[run] else { throw MossAudioError.unavailable }
        let node = track.node
        let id = track.nextID
        track.nextID += 1
        let position = track.rendered
        let previous = track.queue.last?.span
        let late = position - (previous?.end ?? track.acknowledged)
        if id > 0 && late >= 10 * 48 {
            track.gaps += 1
            track.missedFrames += late
        }
        // Queue audio first. The main-actor completion below can only run
        // after the corresponding metadata and mouth poses are attached.
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self, weak track] _ in
            // Ignore callbacks flushed by a stop, and acknowledge in scheduling order.
            DispatchQueue.main.async {
                guard let self, let track, self.engine.isRunning, self.active[run] === track else { return }
                track.played.insert(id)
                while self.active[run] === track, let head = track.queue.first,
                      track.played.remove(head.id) != nil {
                    track.queue.removeFirst()
                    track.acknowledged = head.span.end
                    head.span.retire()
                    head.finished()
                }
            }
        }
        let span = MossPlaybackSpan(pcm, rendered: position, after: previous)
        track.queue.append(.init(id:id, sourceOffset:track.sourceFrames, span:span, finished:finished))
        track.sourceFrames += pcm.count / 2
        if track.ready {
            track.startIfReady()
        } else if span.end >= track.preroll.target || track.preroll.limitMS <= 0 {
            flush(run)
        } else if track.deadline == nil {
            armDeadline(run, track)
        }
    }

    func flush(_ run: String) {
        dispatchOpenings.remove(run)
        guard let track = active[run], !track.ready, engine.isRunning else { return }
        track.deadline?.cancel()
        track.deadline = nil
        track.ready = true
        // A timer or an audio.done must never talk over a user interjection.
        track.startIfReady()
    }

    func pause(_ run: String) {
        guard let track = active[run], track.pausedAt == nil, engine.isRunning else { return }
        track.pausedAt = track.rendered
        track.pauses += 1
        if track.node.isPlaying { track.node.pause() }
    }

    func resume(_ run: String) {
        guard let track = active[run], track.pausedAt != nil, engine.isRunning else { return }
        track.pausedAt = nil
        track.startIfReady()
    }

    // Return progress in the first unacknowledged chunk, never the whole response.
    @discardableResult
    func release(_ run: String) -> Int {
        dispatchOpenings.remove(run)
        guard let track = active.removeValue(forKey: run) else { return 0 }
        track.deadline?.cancel()
        let elapsed = track.queue.first.map { max(0, min($0.span.end, track.heard) - $0.span.start) / 48 } ?? 0
        track.node.stop()
        // No text, audio, session identifiers or credentials.
        Self.log.notice("chunks=\(track.nextID, privacy: .public) start_ms=\(track.leadMS ?? -1, privacy: .public) gaps=\(track.gaps, privacy: .public) gap_ms=\(track.missedFrames / 48, privacy: .public) pauses=\(track.pauses, privacy: .public)")
        return elapsed
    }

    func stop() {
        if let change { NotificationCenter.default.removeObserver(change); self.change = nil }
        wake?.cancel()
        wake = nil
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        dispatchOpenings.removeAll()
        for track in active.values { track.deadline?.cancel() }
        active.removeAll()
        for player in players { player.stop() }
        engine.stop()
        detector = nil
    }
}
