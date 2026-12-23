import AVFoundation
import XCTest
@testable import Lookout

final class LipSyncTests: XCTestCase {
    // Equal-amplitude test signals. Their two resonance peaks move while the
    // fundamental and duration stay fixed, so RMS alone cannot pass the test.
    private func vowel(_ first: Double, _ second: Double, samples: Int = 9600) -> Data {
        let pcm = (0..<samples).map { i -> Int16 in
            let t = Double(i) * 2 * Double.pi / 48_000
            let x = sin(170 * t) + sin(first * t) + 0.4 * sin(second * t)
            return Int16(4800 * x).littleEndian
        }
        return pcm.withUnsafeBytes { Data($0) }
    }

    func testDifferentResonancesAndSibilant() {
        func estimate(_ first: Double, _ second: Double) -> LipPose {
            let analyzer = LipAnalyzer()
            analyzer.append(vowel(first, second))
            return analyzer.pose(at: 4800)
        }
        let a = estimate(800, 1350), i = estimate(315, 2700)
        let u = estimate(270, 840), o = estimate(425, 920)
        XCTAssertGreaterThan(a.open, 0.8)
        XCTAssertGreaterThan(i.wide, 0.8)
        XCTAssertLessThan(i.round, 0.15)
        XCTAssertGreaterThan(u.round, 0.8)
        XCTAssertLessThan(u.wide, 0.15)
        XCTAssertGreaterThan(o.round, 0.7)
        XCTAssertGreaterThan(o.open, u.open + 0.15)
        XCTAssertLessThan(estimate(420, 4560).open, 0.25)
    }

    func testStreamingAcrossArbitraryByteBoundariesMatchesOffline() {
        let pcm = vowel(315, 2700) + vowel(800, 1350) + vowel(270, 840, samples: 5983)
        let whole = LipAnalyzer(), stream = LipAnalyzer()
        whole.append(pcm)
        var remaining = pcm[...]
        while !remaining.isEmpty {
            stream.append(remaining.prefix(733))
            remaining = remaining.dropFirst(733)
        }
        stream.append(Data([0xff])) // ignore an incomplete final sample
        whole.finish()
        stream.finish()
        stream.finish()
        XCTAssertEqual(stream.sampleCount, pcm.count / 2)
        for n in stride(from: 0, to: stream.sampleCount, by: 113) {
            XCTAssertEqual(whole.pose(at: n), stream.pose(at: n))
        }
        XCTAssertGreaterThan(stream.pose(at: stream.sampleCount - 1).round, 0.4)
        XCTAssertEqual(stream.pose(at: stream.sampleCount), .rest)
        XCTAssertEqual(stream.pose(at: -1), .rest)
    }

    func testSilenceDCAndHistoryRetirement() {
        let analyzer = LipAnalyzer()
        analyzer.append(vowel(800, 1350, samples: 72_000))
        analyzer.append(Data(count: 9600))
        analyzer.append(Data(repeating: 0x45, count: 9600))
        analyzer.append(vowel(315, 2700))
        // Check the steady part of each interval, outside the 30 ms windows
        // straddling the large discontinuities at either end of the DC signal.
        XCTAssertEqual(analyzer.pose(at: 74_880), .rest)
        XCTAssertEqual(analyzer.pose(at: 79_680), .rest)
        let after = analyzer.pose(at: 87_000)
        XCTAssertGreaterThan(after.wide, 0.8)
        analyzer.discard(before: 72_000)
        XCTAssertEqual(analyzer.pose(at: 12_000), .rest)
        XCTAssertEqual(analyzer.pose(at: 87_000), after)
        analyzer.append(vowel(270, 840))
        XCTAssertGreaterThan(analyzer.pose(at: 96_000).round, 0.8)
    }

    func testQueuedPacketsAndNetworkGapUseThePlayerClock() throws {
        let start = MossPlaybackSpan(vowel(800, 1350), rendered: 0, after: nil)
        let second = MossPlaybackSpan(vowel(315, 2700), rendered: 1600, after: start)
        XCTAssertEqual(second.start, start.end)
        XCTAssertNil(start.pose(at: -100))
        XCTAssertNil(start.pose(at: start.end))
        XCTAssertNil(second.pose(at: 1600))
        XCTAssertGreaterThan(try XCTUnwrap(second.pose(at: second.start + 4800)).wide, 0.8)
        let late = MossPlaybackSpan(vowel(270, 840), rendered: 70_000, after: second)
        XCTAssertEqual(late.start, 70_000)
        XCTAssertNil(late.pose(at: 69_999))
        XCTAssertGreaterThan(try XCTUnwrap(late.pose(at: 74_800)).round, 0.8)
        let silent = MossPlaybackSpan(Data(count: 9600), rendered: 80_000, after: late)
        XCTAssertEqual(silent.pose(at: 82_000), .rest)
    }

    @MainActor func testPlayerNodeTracksOfflineRenderAcrossPauseGapAndRestart() async throws {
        let engine = AVAudioEngine()
        // This test exercises the playback clock from sample zero. Network
        // prebuffering and its interaction with pauses have separate coverage.
        let audio = MossAudio(engine: engine, prerollLimitMS: 0)
        let format = audio.connectPlayback()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 480)
        guard engine.isInManualRenderingMode else { return XCTFail("Offline rendering unavailable") }
        try engine.start()
        defer { audio.stop() }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        func advance(_ hops: Int) throws {
            for _ in 0..<hops {
                XCTAssertEqual(try engine.renderOffline(480, to: buffer), .success)
            }
        }
        let first = vowel(800, 1350), second = vowel(315, 2700)
        let expected = LipAnalyzer()
        expected.append(first + second)
        for run in ["first", "reused"] {
            try audio.play(first, run: run) {}
            try advance(8)
            XCTAssertEqual(audio.currentLipPose, expected.pose(at: 8 * 480))
            audio.pause(run)
            try audio.play(second, run: run) {}
            try advance(42)
            XCTAssertNil(audio.currentLipPose)
            audio.resume(run)
            try advance(3)
            XCTAssertEqual(audio.currentLipPose, expected.pose(at: 11 * 480))
            try advance(18)
            XCTAssertEqual(audio.currentLipPose, expected.pose(at: 29 * 480))
            try advance(17)
            XCTAssertNil(audio.currentLipPose)
            try audio.play(first, run: run) {}
            try advance(8)
            XCTAssertEqual(audio.currentLipPose, expected.pose(at: 8 * 480))
            audio.release(run)
            XCTAssertNil(audio.currentLipPose)
        }
    }

    @MainActor func testPauseResumeCancellationAndStaleSession() async {
        let probe = LipDeviceProbe()
        let voice = MossVoice(makeSocket: { probe }, makeAudio: { _ in probe }, permission: { true })
        defer { voice.stop() }
        await probe.connect(voice)
        XCTAssertFalse(voice.petListening)
        XCTAssertFalse(voice.petSpeaking)
        probe.chunk("a", vowel(800, 1350))
        probe.position = 4800
        let original = voice.petLipPose
        XCTAssertGreaterThan(original.open, 0.8)
        XCTAssertTrue(voice.petSpeaking)
        probe.onset?()
        XCTAssertFalse(voice.petListening)
        XCTAssertTrue(voice.petSpeaking)
        probe.event("input.speech.started")
        XCTAssertTrue(voice.petSpeaking)
        probe.event("input.transcript.updated", ["turn": "1", "text": "我听到了"])
        XCTAssertTrue(voice.petListening)
        XCTAssertFalse(voice.petSpeaking)
        probe.chunk("b", vowel(315, 2700))
        XCTAssertEqual(voice.petLipPose, .rest)
        probe.event("input.transcript.done", ["turn": "1", "text": "嗯"])
        probe.event("input.completed", ["turn": "1", "outcome": "no_response"])
        XCTAssertFalse(voice.petListening)
        XCTAssertEqual(voice.petLipPose, original)
        probe.position = 14_400
        XCTAssertGreaterThan(voice.petLipPose.wide, 0.8)
        let stale = probe.receive
        probe.event("response.interrupted", ["run_id": "r"])
        XCTAssertEqual(voice.petLipPose, .rest)
        XCTAssertFalse(voice.petSpeaking)
        probe.event("input.speech.started")
        XCTAssertTrue(voice.petListening)
        voice.stop()
        await probe.connect(voice)
        stale?(["action": "input.speech.started"])
        XCTAssertFalse(voice.petListening)
        XCTAssertEqual(voice.petLipPose, .rest)
    }
}

/// Simulates an output clock with controllable sample positions. No microphone,
/// audio device, credential or socket is opened.
@MainActor private final class LipDeviceProbe: MossTransport, MossAudioIO {
    var receive: ((Object) -> Void)?
    var output: ((Data) -> Void)?
    var onset: (() -> Void)?
    var position = 0
    private var paused = false
    private var spans = [MossPlaybackSpan]()
    var currentLipPose: LipPose? {
        if paused { return nil }
        return spans.first { $0.end > position }?.pose(at: position)
    }

    func connect(_ voice: MossVoice) async {
        voice.start(key: "offline", instructions: "中文", tools: [])
        for _ in 0..<50 where receive == nil { await Task.yield() }
        event("session_attached")
        event("session.updated", ["error": "", "tools": [String]()])
    }
    func open(key: String, receive: @escaping (Object) -> Void, audio: @escaping (Data) -> Void,
              end: @escaping (String) -> Void) {
        self.receive = receive
        output = audio
    }
    func event(_ action: String, _ data: Object = [:]) {
        receive?(["action": action, "data": data])
    }
    func chunk(_ id: String, _ data: Data) {
        event("response.audio.context", ["chunk_id": id, "turn_id": "t", "run_id": "r"])
        output?(data)
    }
    func send(_ event: Object) {}
    func sendPCM(_ data: Data) {}
    func close() { receive = nil; output = nil }
    func start(input: @escaping (MossPCMInput.Batch) -> Void, onset: @escaping () -> Void,
               fault: @escaping () -> Void) throws { self.onset = onset }
    func play(_ pcm: Data, run: String, finished: @escaping () -> Void) throws {
        spans.append(MossPlaybackSpan(pcm, rendered: position, after: spans.last))
    }
    func pause(_ run: String) { paused = true }
    func resume(_ run: String) { paused = false }
    func release(_ run: String) -> Int { stop(); return 0 }
    func stop() { spans.removeAll(); paused = false; position = 0 }
}
