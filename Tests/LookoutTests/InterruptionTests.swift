import XCTest
@testable import Lookout

final class InterruptionTests: XCTestCase {
    @MainActor func testRepeatedRoomNoiseAndFillerNeverPauseOrConsumeSpeech() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        v.onUserBegan = { XCTFail("No command turn for filler") }
        v.onTranscript = { _, user in if user { XCTFail("Not a user command") } }
        v.onState = { label, _ in XCTAssertNotEqual(label, "播报已暂停") }
        v.speak("Codex 已经返回搜索结果", priority:true, topic:.dispatchHint)
        p.reply("response.created", ["client_event_id":p.currentID])
        // 164 packets with false VAD, sharp noises and acknowledgements.
        let ambient = ["", "……", "�", "嗯。", "嗯嗯。", "对", "好的", "咳咳。", "（咳嗽声）", "[noise]", "【音乐】"]
        for i in 0..<164 {
            p.chunk(String(i))
            p.onset?()
            if i % 14 == 0 {
                let turn = String(i), text = ambient[(i / 14) % ambient.count]
                p.event("input.speech.started")
                p.event("input.transcript.updated", ["turn": turn, "text": text, "stable_text": text])
                p.event("input.speech.stopped")
                p.event("input.transcript.done", ["turn": turn, "text": text])
                p.event("input.completed", ["turn": turn, "outcome": "no_response"])
            }
            p.finishes[i]()
        }
        p.reply("response.audio.done")
        XCTAssertEqual(p.playback, ["release r"])
        XCTAssertEqual(p.actions.filter { $0 == "playback.chunk.completed" }.count, 164)
        XCTAssertEqual(p.actions.filter { $0 == "playback.completed" }.count, 1)
        XCTAssertFalse(p.actions.contains("playback.stopped"))
        XCTAssertFalse(p.actions.contains("response.cancel"))
    }

    @MainActor func testTentativeTextRequiresEvidenceAndNoResponseResumesOnce() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        var log: [String] = []
        v.onUserBegan = { log.append("turn") }
        v.onTranscript = { words, _ in log.append(words) }
        p.reply("response.created")
        p.chunk("a")
        p.event("input.speech.started")
        p.event("input.transcript.updated", ["turn":"t1","text":"有点"])
        p.event("input.transcript.updated", ["turn":"t1","text":"我想"])
        p.event("input.transcript.updated", ["turn":"unrelated","text":"停"])
        XCTAssertTrue(p.playback.isEmpty)
        p.event("input.transcript.updated", ["turn":"t1","text":"我想问"])
        p.event("input.transcript.updated", ["turn":"t1","text":"我想问一下"])
        XCTAssertEqual(p.playback, ["pause r"])
        XCTAssertTrue(log.isEmpty)
        p.event("input.speech.stopped")
        p.event("input.transcript.done", ["turn":"t1","text":"我想问一下"])
        p.event("input.completed", ["turn":"t1","outcome":"no_response"])
        XCTAssertEqual(log, ["turn", "我想问一下"])
        p.event("input.speech.started")
        p.event("input.transcript.updated", ["turn":"t1","text":"停"])
        p.event("input.transcript.done", ["turn":"t1","text":"停"])
        p.event("input.completed", ["outcome":"no_response"])
        XCTAssertEqual(p.playback, ["pause r","resume r"])
        XCTAssertEqual(log, ["turn", "我想问一下"])
    }

    @MainActor func testMatchingOutputFragmentDoesNotPauseButNewWordsDo() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        p.reply("response.created")
        p.chunk("a")
        p.reply("output.transcript.updated", ["text":"我找到了一些今天的新闻"])
        p.onset?()
        p.event("input.speech.started")
        p.event("input.transcript.updated", ["text":"今天的新闻","turn":"1","stable_text":"今天"])
        XCTAssertTrue(p.playback.isEmpty)
        p.event("input.transcript.updated", ["text":"今天的新闻，先别说","turn":"1","stable_text":"今天的新闻"])
        XCTAssertEqual(p.playback, ["pause r"])
        p.event("input.completed", ["outcome":"no_response"])
        XCTAssertEqual(p.playback, ["pause r","resume r"])
    }

    @MainActor func testRemoteStopIsAuthoritativeEvenWithoutInputText() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        p.reply("response.created")
        p.chunk("a")
        p.onset?()
        p.event("input.speech.started")
        p.reply("response.audio.stop")
        p.reply("response.interrupted")
        p.finishes[0]()
        p.event("input.completed", ["outcome":"no_response"])
        XCTAssertEqual(p.playback, ["release r"])
        XCTAssertEqual(p.actions.filter { $0 == "playback.stopped" }.count, 1)
        XCTAssertFalse(p.actions.contains("playback.completed"))
    }

    @MainActor func testCoughCannotUsePriorCommandOrConsumeAWaitingAgent() async throws {
        let p = MossProbe()
        let v = MossVoice(makeSocket:{p},makeAudio:{_ in p},permission:{true})
        let env = try DeskFixture(voice:v)
        defer { env.cleanUp() }
        v.start(key:"test-only",instructions:VoiceRules.instructions,tools:VoiceRules.tools)
        for _ in 0..<100 where p.sendEvent == nil { await Task.yield() }
        p.event("session_attached")
        p.event("session.updated",["error":"","tools":VoiceRules.tools.compactMap{$0["name"] as? String}])
        func speak(_ id:String, _ text:String) {
            p.event("input.speech.started")
            p.event("input.transcript.done",["turn":id,"text":text])
            p.event("input.completed",["turn":id,"run_id":id,"outcome":"response"])
        }
        func task(_ id:String) {
            p.event("response.function_call_arguments.done", [
                "response_id":id,"call_id":UUID().uuidString,"name":"start_job",
                "arguments":#"{"agent":"codex","task":"画一条龙"}"#])
        }
        speak("1","请让 Codex 画一条龙")
        speak("2","嗯嗯。")
        task("1")
        task("2")
        XCTAssertTrue(env.agents.isEmpty)
        speak("3","给 Codex 派个活")
        speak("4","咳咳。")
        task("4")
        XCTAssertTrue(env.agents.isEmpty)
        speak("5","帮我画一条龙")
        task("5")
        XCTAssertEqual(env.agents.map(\.engine), [.codex])
        XCTAssertEqual(env.agents.first?.prompts, ["画一条龙"])
    }
}
