import AVFoundation
import XCTest
@testable import Lookout

final class SpokenCaptionTests: XCTestCase {
    func testPageBoundariesKeepPunctuationWordsAndGraphemeClusters() {
        let line = "  收到，新任务是整理照片。\n我们先看进度，然后确认结果！"
        let pages = SpokenCaption.split(line)
        XCTAssertEqual(pages.map(\.text), ["收到，新任务是整理照片。", "我们先看进度，", "然后确认结果！"])
        let english = "Open the project and check every single item"
        XCTAssertEqual(SpokenCaption.split(english).map(\.text).joined(separator: " "), english)
        let emoji = String(repeating: "👩🏼‍💻", count: 64)
        let split = SpokenCaption.split(emoji)
        XCTAssertEqual(split.map(\.text).joined(), emoji)
        XCTAssertTrue(split.allSatisfy { (1...20).contains($0.text.count) })
        XCTAssertTrue(SpokenCaption.split(" \n ").isEmpty)
    }

    func testNoSecretsInPagesAndNoRewindOnDurationCorrection() {
        let value = "secret=sampletoken"
        XCTAssertFalse(SpokenCaption.split(value).map(\.text).joined().contains("sampletoken"))
        var caption = SpokenCaption()
        let text = "做好第一件事，做好第二件事。"
        caption.update(text, final: true)
        XCTAssertEqual(caption.text(at: 0, total: nil), "做好第一件事，")
        XCTAssertEqual(caption.text(at: 96_000, total: nil), "做好第二件事。")
        XCTAssertEqual(caption.text(at: 94_976, total: 300_000), "做好第二件事。")
        caption.update("不能覆盖已确认的回答", final: false)
        XCTAssertEqual(caption.text(at: 240_000, total: 300_000), "做好第二件事。")
    }

    func testOffscreenUpdatesAreCoalescedAndFinalCorrectionsRemainRedacted() {
        var caption = SpokenCaption()
        let long = String(repeating: "检查任务详情。", count: 400)
        for i in 0..<1000 {
            caption.update("稍后第\(i)项。"+long, final: false)
        }
        XCTAssertNil(caption.text(at: -1, total: nil))
        XCTAssertEqual(caption.text(at: 0, total: nil), "稍后第999项。")
        caption.update("临时草稿", final: false)
        XCTAssertEqual(caption.text(at: 1, total: nil), "稍后第999项。")
        caption.update("secret=sampletoken", final: true)
        XCTAssertEqual(caption.text(at: 2, total: nil), "〈已隐藏〉")
    }

    func testLateCaptionLifetimeIsBounded() {
        var late = LateCaption(run: "r", turn: "t", completed: 0)
        late.receive("第一步。第二步。第三步。第四步。", now: 1)
        XCTAssertNil(late.text(now: 0.5))
        XCTAssertEqual(late.text(now: 1), "第一步。")
        XCTAssertEqual(late.text(now: 3), "第二步。")
        XCTAssertEqual(late.text(now: 5), "第三步…")
        XCTAssertNil(late.text(now: 6))
        var expired = LateCaption(run: "a", turn: "b", completed: 0)
        expired.receive("过时的字幕", now: 3)
        XCTAssertNil(expired.text(now: 3))
    }

    func testLateSuffixCompletesCurrentPageWithoutReplayingEarlierPages() {
        var caption = SpokenCaption()
        caption.update("第一句说完了。第二句话", final: false)
        XCTAssertEqual(caption.text(at: 0, total: nil), "第一句说完了。")
        XCTAssertEqual(caption.text(at: 96_000, total: nil), "第二句话")
        var late = LateCaption(run: "r", turn: "t", completed: 0, caption: caption)
        XCTAssertEqual(late.text(now: 0.1), "第二句话")
        late.receive("第一句说完了。第二句话没说完", now: 0.4, final: false)
        XCTAssertEqual(late.text(now: 0.4), "第二句话没说完")
        late.receive("第一句说完了。第二句话没说完。最后一句。", now: 0.5)
        XCTAssertEqual(late.text(now: 0.6), "第二句话没说完。")
        XCTAssertEqual(late.text(now: 2.2), "最后一句。")
        XCTAssertNil(late.text(now: 4))
    }

    func testCloudCadenceGroupsCharactersAndRetainsCompleteEnding() {
        // This answer's first two characters arrive 960 ms into playback.
        // The final characters come half a second *after* the speaker stops.
        let line = "收到，新任务是整理照片相册了。"
        let events = [(960,2), (1199,4), (1497,5), (1645,6), (1799,7),
                      (1904,8), (2105,9), (2199,10), (2300,11), (2510,12)]
        var caption = SpokenCaption()
        var last = "", changes = 0
        for ms in stride(from: 0, to: 2560, by: 10) {
            for (t, length) in events where t >= ms && t < ms + 10 {
                caption.update(String(line.prefix(length)), final: false)
            }
            let text = caption.text(at: ms * 48, total: 2560 * 48) ?? ""
            if text != last { last = text; changes += 1 }
        }
        XCTAssertTrue((3...5).contains(changes))
        var late = LateCaption(run: "r", turn: "t", completed: 2.56, caption: caption)
        XCTAssertNotNil(late.text(now: 2.57))
        late.receive(String(line.prefix(13)), now: 2.72, final: false)
        late.receive(line, now: 3.06)
        XCTAssertEqual(late.text(now: 4.5), line)
        XCTAssertNil(late.text(now: 4.8))
    }

    @MainActor func testSourceClockSkipsNetworkSilenceAndStaysHiddenDuringHold() async throws {
        // Explicit offline rendering never connects to a microphone or speaker.
        let engine = AVAudioEngine()
        let player = MossAudio(engine: engine, prerollLimitMS: 0)
        let format = player.connectPlayback()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 480)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        try engine.start()
        defer { player.stop() }
        func render(_ n: Int) throws {
            for _ in 0..<n { XCTAssertEqual(try engine.renderOffline(480, to: output), .success) }
        }
        try player.play(Data(count: 9_600), run: "r") {}
        try render(5)
        XCTAssertEqual(player.playbackPosition("r")?.heard, 2_400)
        XCTAssertNil(player.playbackPosition("other"))
        try render(10)
        XCTAssertNil(player.playbackPosition("r"))
        try player.play(Data(count: 9_600), run: "r") {}
        try render(3)
        XCTAssertEqual(player.playbackPosition("r")?.heard, 6_240)
        XCTAssertEqual(player.playbackPosition("r")?.queued, 9_600)
        player.pause("r")
        try render(10)
        XCTAssertNil(player.playbackPosition("r"))
        player.resume("r")
        try render(2)
        XCTAssertNotNil(player.playbackPosition("r"))
        player.release("r")
        XCTAssertNil(player.playbackPosition("r"))
    }
}
