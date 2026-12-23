import Foundation
import XCTest
@testable import Lookout

final class PlaybackSpeechTests: XCTestCase {
    private var resources: URL {
        URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources")
    }
    private func makeFilter() throws -> PlaybackSpeech {
        try XCTUnwrap(PlaybackSpeech(weights:Data(contentsOf:resources.appendingPathComponent("Silero16k.bin"))))
    }
    // Exercise the app's offline synthesis without ever constructing a player.
    @MainActor private func sample() async throws -> (Data,[Data]) {
        let output = try await LocalPetSpeech.render()
        XCTAssertGreaterThanOrEqual(output.count, 95*960*2)
        var samples = [Int16](repeating:0, count:output.count/2)
        _ = samples.withUnsafeMutableBytes { output.copyBytes(to:$0) }
        var packets = [Data]()
        for i in 0..<(samples.count/960) {
            var pcm = [Int16]()
            for j in 0..<320 {
                let k = i*960 + j*3
                pcm.append(Int16((Int(samples[k])+Int(samples[k+1])+Int(samples[k+2])) / 5))
            }
            packets.append(pcm.withUnsafeBytes { Data($0) })
        }
        return (output,packets)
    }

    private func noise() -> [Data] {
        var result = [Data]()
        for i in 0..<95 {
            var samples = [Int16](repeating:0,count:320)
            for j in 0..<320 {
                let t = Double(i*320+j)/16000
                if i < 25 {
                    samples[j] = Int16(7800*sin(2 * .pi * 220*t))
                } else if i < 55 {
                    samples[j] = Int16(4300*sin(2 * .pi * 690*t)+3600*sin(2 * .pi * 1020*t))
                } else if i % 4 == 0 && j < 30 {
                    samples[j] = j.isMultiple(of:2) ? 16000 : -11000
                }
            }
            result.append(samples.withUnsafeBytes { Data($0) })
        }
        return result
    }

    @MainActor private func fixture(_ filter: PlaybackSpeech) async -> (MossProbe,MossVoice) {
        let p = MossProbe()
        let v = MossVoice(makeSocket:{p},makeAudio:{_ in p},permission:{true})
        v.makeFilter = { filter }
        v.start(key:"test-only",instructions:"中文",tools:VoiceRules.tools)
        for _ in 0..<100 where p.sendEvent == nil { await Task.yield() }
        p.event("session_attached")
        p.event("session.updated",["error":"","tools":VoiceRules.tools.compactMap{$0["name"] as? String}])
        v.speak("三号任务的报告。北京时间 8 月 17 日上午 10:35。")
        p.reply("response.created",["client_event_id":p.currentID])
        return (p,v)
    }

    @MainActor func testNoiseAndSpuriousRecognizerTextNeverHoldOrBecomeACommand() async throws {
        let filter = try makeFilter()
        let (p,v) = await fixture(filter)
        defer { v.stop() }
        v.onTool = { _,_ in XCTFail("No command"); return "" }
        v.onUserBegan = { XCTFail("Do not spend a conversation turn") }
        v.onTranscript = { _,user in XCTAssertFalse(user) }
        p.chunk("a")
        let input = noise()
        p.capture?(.init(packets:input,level:0.7))
        XCTAssertEqual(p.packets.count,input.count)
        XCTAssertTrue(p.packets.allSatisfy { $0 == Data(count:640) })
        for (i,text) in ["你好电视","敲击键盘声","停","让 Codex 写一首诗"].enumerated() {
            let turn = "noise\(i)"
            p.onset?()
            p.event("input.speech.started")
            p.event("input.transcript.updated",["text":text,"turn":turn,"stable_text":text])
            p.event("input.transcript.done",["text":text,"turn":turn])
            p.event("input.completed",["turn":turn,"run_id":turn,"outcome":"response"])
            p.event("response.function_call_arguments.done",["name":"start_job","response_id":turn,
                 "call_id":"call\(i)","arguments":#"{"agent":"codex","task":"写一首诗"}"#])
        }
        XCTAssertTrue(p.playback.isEmpty)
        XCTAssertEqual(filter.openings,0)
        p.reply("response.audio.done")
        p.finishes[0]()
        XCTAssertEqual(p.actions.filter { $0 == "playback.completed" }.count,1)
    }

    @MainActor func testDelayedSpeakerPickupIsNotUserSpeech() async throws {
        let (output,packets) = try await sample()
        let filter = try makeFilter()
        let (p,v) = await fixture(filter)
        defer { v.stop() }
        p.reply("response.audio.context",["chunk_id":"a"])
        p.output?(output)
        let delayed = [Data](repeating:Data(count:640),count:7) + packets
        for (i,packet) in delayed.enumerated() {
            p.position = (min((i+1)*960,output.count/2),output.count/2)
            p.capture?(.init(packets:[packet],level:0.3))
        }
        XCTAssertGreaterThan(filter.echoFrames,15)
        XCTAssertEqual(filter.openings,0)
        XCTAssertTrue(p.playback.isEmpty)
        XCTAssertTrue(p.packets.allSatisfy { $0 == Data(count:640) })
    }

    @MainActor func testSustainedSpeechHoldsOnceThenAcknowledgementResumes() async throws {
        let (_,packets) = try await sample()
        let filter = try makeFilter()
        let (p,v) = await fixture(filter)
        defer { v.stop() }
        let userSpeech = Array(packets.prefix(95))
        p.chunk("a")
        p.capture?(.init(packets:userSpeech,level:0.18))
        XCTAssertEqual(p.playback,["pause r"])
        XCTAssertEqual(p.packets.count,userSpeech.count)
        XCTAssertTrue(p.packets.contains { $0 != Data(count:640) })
        XCTAssertTrue(filter.recentVoice)
        v.onUserBegan = { XCTFail("An acknowledgement should not start a task") }
        p.event("input.speech.started")
        p.event("input.transcript.updated",["turn":"u","text":"等一下"])
        p.event("input.transcript.done",["turn":"u","text":"嗯"])
        p.event("input.completed",["turn":"u","outcome":"no_response"])
        XCTAssertEqual(p.playback,["pause r","resume r"])
        XCTAssertFalse(p.actions.contains("response.cancel"))
    }

    @MainActor func testBriefSpeechRequiresWordsAndDoesNotDuplicateStop() async throws {
        let (_,packets) = try await sample()
        let filter = try makeFilter()
        let (p,v) = await fixture(filter)
        defer { v.stop() }
        p.chunk("a")
        for packet in packets {
            p.capture?(.init(packets:[packet],level:0.1))
            if filter.recentVoice { break }
        }
        XCTAssertTrue(filter.recentVoice)
        XCTAssertTrue(p.playback.isEmpty)
        p.event("input.speech.started")
        p.event("input.transcript.updated",["turn":"u","text":"八月十七日下午十点","stable_text":"八月十七日"])
        XCTAssertTrue(p.playback.isEmpty)
        p.event("input.transcript.updated",["turn":"u","text":"停"])
        XCTAssertEqual(p.playback,["pause r"])
        p.event("input.transcript.done",["turn":"u","text":"停"])
        p.reply("response.audio.stop")
        p.reply("response.interrupted")
        XCTAssertEqual(p.playback,["pause r","release r"])
        XCTAssertEqual(p.actions.filter { $0 == "playback.stopped" }.count,1)
        XCTAssertFalse(p.actions.contains("playback.completed"))
    }

    func testUnprotectedAudioBypassesFilterAndShortTailExpires() throws {
        let f = try makeFilter()
        let input = Data(repeating:21,count:640)
        XCTAssertEqual(f.push(input,playing:false,reference:nil).packet,input)
        XCTAssertEqual(f.push(input,playing:true,reference:nil).packet,Data(count:640))
        for _ in 0..<20 { _ = f.push(Data(count:640),playing:false,reference:nil) }
        XCTAssertFalse(f.protected)
        XCTAssertEqual(f.push(input,playing:false,reference:nil).packet,input)
    }

    func testNoiseLabelsAreNotWords() {
        for s in ["键盘声","（电脑提示音）","叮咚。","[click]","呼吸声"] {
            XCTAssertTrue(SpokenInterjection.words(s).isEmpty)
        }
        XCTAssertFalse(SpokenInterjection.words("帮我关掉提示音").isEmpty)
    }
}
