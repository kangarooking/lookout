import AVFoundation
import XCTest
@testable import Lookout

// Use the real player nodes, including their pause and reuse behaviour. Only
// advance the offline mixer explicitly. No session, microphone or speaker.
@MainActor private final class OfflineOutput {
    let engine = AVAudioEngine()
    let audio: MossAudio
    let buffer: AVAudioPCMBuffer
    init(limit: Int = 560) throws {
        audio = MossAudio(engine: engine, prerollLimitMS: limit)
        let format = audio.connectPlayback()
        buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 480)
        try engine.start()
    }
    func packet(_ ms: Int, value: Int16 = 4000, run: String = "r") throws {
        let data = Array(repeating: value, count: ms * 48).withUnsafeBytes { Data($0) }
        try audio.play(data, run: run) {}
    }
    func render(_ ms: Int) throws -> [Int16] {
        var result = [Int16]()
        for t in stride(from: 0, to: ms, by: 10) {
            let frames = min(ms-t, 10) * 48
            XCTAssertEqual(try engine.renderOffline(AVAudioFrameCount(frames), to: buffer), .success)
            let floats = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: frames)
            result.append(contentsOf: floats.map { Int16(clamping: Int($0 * 32768)) })
        }
        return result
    }
}

final class PlayoutTests: XCTestCase {
    @MainActor func testWaitOnceForLateSecondPacketThenPlayContiguously() async throws {
        let p = try OfflineOutput()
        defer { p.audio.stop() }
        try p.packet(300)
        XCTAssertTrue(try p.render(415).allSatisfy { $0 == 0 })
        XCTAssertNil(p.audio.currentLipPose)
        try p.packet(300, value: 8100)
        let a = try p.render(340)
        XCTAssertEqual(a.prefix(300*48).filter { $0 == 4000 }.count, 300*48)
        XCTAssertTrue(a.suffix(40*48).allSatisfy { $0 == 8100 })
        try p.packet(50, value: 1200)
        let b = try p.render(310)
        XCTAssertTrue(b.prefix(260*48).allSatisfy { $0 == 8100 })
        XCTAssertTrue(b.suffix(50*48).allSatisfy { $0 == 1200 })
    }

    @MainActor func testDonePlaysShortReplyWithoutWaitingForDeadline() async throws {
        let p = try OfflineOutput()
        defer { p.audio.stop() }
        try p.packet(80)
        p.audio.flush("r")
        XCTAssertTrue(try p.render(80).allSatisfy { $0 == 4000 })
        XCTAssertTrue(try p.render(10).allSatisfy { $0 == 0 })
    }

    @MainActor func testInterruptWhileWaitingPreventsTimerAndDoneFromRestarting() async throws {
        let p = try OfflineOutput(limit: 30)
        defer { p.audio.stop() }
        try p.packet(150)
        p.audio.pause("r")
        try await Task.sleep(for: .milliseconds(80))
        try p.packet(150, value: 8300)
        p.audio.flush("r")
        XCTAssertTrue(try p.render(110).allSatisfy { $0 == 0 })
        XCTAssertNil(p.audio.currentLipPose)
        p.audio.resume("r")
        let samples = try p.render(300)
        XCTAssertTrue(samples.prefix(150*48).allSatisfy { $0 == 4000 })
        XCTAssertTrue(samples.suffix(150*48).allSatisfy { $0 == 8300 })
    }

    @MainActor func testTimeoutStartsOnceAndCancelledNodeCannotLeakIntoNextReply() async throws {
        let p = try OfflineOutput(limit: 40)
        defer { p.audio.stop() }
        try p.packet(120)
        XCTAssertEqual(p.audio.release("r"), 0)
        try p.packet(80, value: 1300, run: "next")
        XCTAssertTrue(try p.render(20).allSatisfy { $0 == 0 })
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try p.render(80).allSatisfy { $0 == 1300 })
        XCTAssertTrue(try p.render(20).allSatisfy { $0 == 0 })
    }

    @MainActor func testBriefBackchannelDoesNotFlushMainReply() async throws {
        let p = try OfflineOutput()
        defer { p.audio.stop() }
        try p.packet(300)
        try p.packet(60, value: 500, run: "aside")
        p.audio.flush("aside")
        XCTAssertTrue(try p.render(60).allSatisfy { $0 == 500 })
        XCTAssertTrue(try p.render(40).allSatisfy { $0 == 0 })
        XCTAssertEqual(p.audio.release("r"),0)
    }
}

extension PlayoutTests {
    @MainActor func testDispatchPreambleAndReceiptStayAdjacentAcrossLongToolWait() async throws {
        let p = try OfflineOutput()
        defer { p.audio.stop() }
        p.audio.expectDispatch("r")
        try p.packet(300)
        try p.packet(300)
        XCTAssertTrue(try p.render(800).allSatisfy { $0 == 0 })
        XCTAssertTrue(p.audio.buffering("r"))
        XCTAssertNil(p.audio.currentLipPose)
        p.audio.toolStarted("r")
        // Advancing the manual output clock while a tool is outstanding must
        // not consume the lead or put that gap into the lip timeline.
        XCTAssertTrue(try p.render(3461).allSatisfy { $0 == 0 })
        try p.packet(460,value:8100)
        p.audio.flush("r")
        let speech = try p.render(1060)
        XCTAssertTrue(speech.prefix(600*48).allSatisfy { $0 == 4000 })
        XCTAssertTrue(speech.suffix(460*48).allSatisfy { $0 == 8100 })
        XCTAssertFalse(p.audio.buffering("r"))
    }

    @MainActor func testDispatchBuffersOnlyAPreambleAndDoesNotDelayOrdinaryResponses() async throws {
        let p = try OfflineOutput()
        defer { p.audio.stop() }
        p.audio.toolStarted("r")
        try p.packet(300)
        try p.packet(300)
        XCTAssertFalse(p.audio.buffering("r"))
        XCTAssertTrue(try p.render(50).allSatisfy { $0 == 4000 })
        _ = p.audio.release("r")
        p.audio.expectDispatch("r")
        try p.packet(80)
        p.audio.toolStarted("r")
        p.audio.pause("r")
        p.audio.flush("r")
        XCTAssertTrue(try p.render(100).allSatisfy { $0 == 0 })
        _ = p.audio.release("r")
        p.audio.resume("r")
        XCTAssertTrue(try p.render(50).allSatisfy { $0 == 0 })
        p.audio.expectDispatch("next")
        try p.packet(3200,run:"next")
        XCTAssertFalse(p.audio.buffering("next"))
    }
}
