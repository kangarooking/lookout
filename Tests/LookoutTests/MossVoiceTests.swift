import AVFoundation
import XCTest
@testable import Lookout

// No real microphone, speaker, credentials or network. "finish" represents the
// audio device callback, deliberately independent of network message ordering.
@MainActor final class MossProbe: MossTransport, MossAudioIO {
    var sendEvent: ((Object) -> Void)?
    var output: ((Data) -> Void)?
    var disconnect: ((String) -> Void)?
    var capture: ((MossPCMInput.Batch) -> Void)?
    var finishes: [() -> Void] = []
    var sent: [Object] = []
    var packets: [Data] = []
    var stopped = false
    var closed = false
    var retryAudio = false
    var requiresOutputGate = false
    var onset: (() -> Void)?
    var position: (heard: Int, queued: Int)?
    func playbackPosition(_ run: String) -> (heard: Int, queued: Int)? { position }
    var playback: [String] = []
    var dispatchLeads = [String]()
    func expectDispatch(_ run:String) { dispatchLeads.append(run) }
    var flushed: [String] = []
    func flush(_ run: String) { flushed.append(run) }
    func pause(_ run:String) { playback.append("pause " + run) }
    func resume(_ run:String) { playback.append("resume " + run) }
    var allowed = true
    var actions: [String] { sent.compactMap { $0["action"] as? String } }
    var currentID: String { sent.last?["event_id"] as? String ?? "" }

    func open(key: String, receive: @escaping (Object) -> Void, audio: @escaping (Data) -> Void,
              end: @escaping (String) -> Void) {
        sendEvent = receive
        output = audio
        disconnect = end
    }
    func send(_ event: Object) {
        XCTAssertTrue(JSONSerialization.isValidJSONObject(event))
        sent.append(event)
    }
    func sendPCM(_ data: Data) { packets.append(data) }
    func close() { closed = true }
    func start(input: @escaping (MossPCMInput.Batch) -> Void, onset: @escaping () -> Void, fault: @escaping () -> Void) throws {
        if retryAudio { retryAudio = false; throw MossAudioError.retryStandard }
        self.onset = onset
        capture = input
    }
    func play(_ pcm: Data, run: String, finished: @escaping () -> Void) throws {
        finishes.append(finished)
    }
    func release(_ run: String) -> Int { playback.append("release " + run); return 11 }
    func stop() { stopped = true }
    func event(_ action: String, _ data: Object = [:]) {
        sendEvent?(["action": action, "data": data])
    }
    func reply(_ action: String, _ extra: Object = [:]) {
        event(action, extra.merging(["run_id": "r", "turn_id": "t"]) { a, _ in a })
    }
    func chunk(_ id: String) {
        reply("response.audio.context", ["chunk_id": id])
        output?(Data([0, 0, 0, 0]))
    }

    func openVoice(configure: Bool = true) async -> MossVoice {
        let voice = MossVoice(makeSocket: { self }, makeAudio: { _ in self }, permission: { self.allowed })
        voice.start(key: "test-only", instructions: "中文", tools: [
            ["type": "function", "name": "status", "description": "查询进度",
             "parameters": ["type": "object", "required": ["agent"],
                            "properties": ["agent": ["type": "string", "enum": ["codex"]] as Object]] as Object]
        ])
        for _ in 0..<50 where sendEvent == nil { await Task.yield() }
        event("session_attached")
        if configure { event("session.updated", ["error": "", "tools": ["status"]]) }
        return voice
    }
}

final class MossVoiceTests: XCTestCase {
    @MainActor func testCaptionForAppSpeechUsesPlayedFramesAndDoesNotEchoAfterCompletion() async {
        let p = MossProbe(), voice = await p.openVoice()
        defer { voice.stop() }
        let text = "晚风拂散云间雾，一轮清月落人间。"
        voice.speak(text)
        p.reply("response.created", ["client_event_id":p.currentID])
        p.chunk("a")
        p.reply("output.transcript.updated", ["text":"晚风"])
        p.reply("response.audio.done")
        XCTAssertNil(voice.petCaption, "Waiting for real speaker output")
        p.position = (0, 192_000)
        XCTAssertEqual(voice.petCaption, "晚风拂散云间雾，")
        p.onset?()
        XCTAssertEqual(voice.petCaption, "晚风拂散云间雾，")
        p.event("input.speech.started")
        p.event("input.transcript.done", ["turn":"1","text":"对"])
        XCTAssertEqual(voice.petCaption, "晚风拂散云间雾，")
        p.event("input.completed", ["turn":"1","outcome":"no_response"])
        XCTAssertEqual(voice.petCaption, "晚风拂散云间雾，")
        p.position = (120_000, 192_000)
        XCTAssertEqual(voice.petCaption, "一轮清月落人间。")
        p.finishes[0]()
        p.reply("output.transcript.done", ["text":text])
        XCTAssertNil(voice.petCaption)
    }

    @MainActor func testLiveCaptionsAreCumulativeSeparateFromChatLogAndNeverShowInput() async {
        let p = MossProbe(), voice = await p.openVoice()
        defer { voice.stop() }
        var answers: [String] = []
        voice.onTranscript = { if !$1 { answers.append($0) } }
        p.reply("response.created")
        p.chunk("a")
        p.position = (0, 48_000)
        p.event("input.transcript.done", ["text":"不要显示这行","turn":"1"])
        p.reply("output.transcript.updated", ["text":"别的回答","turn_id":"earlier"])
        XCTAssertNil(voice.petCaption)
        p.event("output.transcript.updated", ["text":"今天"])
        XCTAssertEqual(voice.petCaption, "今天")
        p.position = (24_000, 48_000)
        p.reply("output.transcript.updated", ["text":"今天的任务完成了。"])
        XCTAssertEqual(voice.petCaption, "今天的任务完成了。")
        XCTAssertEqual(answers, [])
        p.reply("output.transcript.done", ["text":"今天的任务完成了！"])
        XCTAssertEqual(voice.petCaption, "今天的任务完成了！")
        XCTAssertEqual(answers, ["今天的任务完成了！"])
        p.reply("response.audio.stop")
        p.reply("output.transcript.done", ["text":"迟到的字幕"])
        XCTAssertNil(voice.petCaption)
        p.finishes[0]()
        XCTAssertNil(voice.petCaption)
    }

    @MainActor func testUncaptionedPlaybackCanAcceptOneMatchingLateFinalUntilNextEvent() async {
        for action in ["response.created", "input.speech.started", "response.interrupted", "silence", "stop"] {
            let p = MossProbe(), voice = await p.openVoice()
            defer { voice.stop() }
            p.reply("response.created")
            p.chunk("a")
            p.reply("response.audio.done")
            p.finishes[0]()
            p.reply("output.transcript.done", ["text":"不是这轮", "run_id":"stale"])
            XCTAssertNil(voice.petCaption)
            p.reply("output.transcript.done", ["text":"稍晚的回答。"])
            p.reply("output.transcript.done", ["text":"重复的回答。"])
            XCTAssertEqual(voice.petCaption, "稍晚的回答。")
            switch action {
            case "silence": voice.silence()
            case "stop": voice.stop()
            default: p.event(action, ["run_id":"other", "turn_id":"new"])
            }
            p.reply("output.transcript.done", ["text":"稍晚的回答。"])
            XCTAssertNil(voice.petCaption, action)
        }
    }

    @MainActor func testCaptionNeverGuessesBetweenVoicesOrAttachesBackchannelToMainReply() async {
        let p = MossProbe(), voice = await p.openVoice()
        defer { voice.stop() }
        p.reply("response.created")
        p.chunk("a")
        p.position = (0, 48_000)
        p.event("response.audio.started", ["turn_id":"t","run_id":"ack","kind":"backchannel"])
        p.event("output.transcript.updated", ["text":"不确定的文本"])
        p.event("output.transcript.updated", ["text":"嗯","run_id":"ack","turn_id":"t"])
        XCTAssertNil(voice.petCaption)
        p.reply("output.transcript.updated", ["text":"原本的回答。"])
        XCTAssertEqual(voice.petCaption, "原本的回答。")
    }

    @MainActor func testFinalBetweenLastFrameAndDeviceCallbackCompletesLastPhrase() async {
        for presented in [false, true] {
            let p = MossProbe(), voice = await p.openVoice()
            defer { voice.stop() }
            p.reply("response.created")
            p.chunk("a")
            p.reply("response.audio.done")
            p.position = (30_000, 32_000)
            p.reply("output.transcript.updated", ["text":"收到了"])
            if presented { XCTAssertEqual(voice.petCaption, "收到了") }
            p.reply("output.transcript.done", ["text":"收到了。"])
            p.finishes[0]()
            XCTAssertEqual(voice.petCaption, "收到了。")
        }
    }

    @MainActor func testHandshakeAndStandby() async {
        let probe = MossProbe()
        let voice = await probe.openVoice(configure: false)
        XCTAssertNil(probe.capture)
        XCTAssertEqual(probe.actions, ["session.update"])
        let settings = probe.sent.first?["session"] as? Object
        XCTAssertEqual(settings?["idle_timeout_s"] as? Int, 20)
        XCTAssertEqual((settings?["wake_policy"] as? Object)?["type"] as? String, "speech")
        var statuses: [String] = []
        voice.onState = { text, live in if live { statuses.append(text) } }
        probe.event("session.updated", ["error": "", "tools": ["status"]])
        XCTAssertEqual(probe.actions.last, "mic_state")
        probe.event("session.paused")
        voice.context("已有两件工作")
        voice.speak("需要确认")
        XCTAssertEqual(Array(probe.actions.suffix(2)), ["session.thinking.append", "response.create"])
        probe.event("session.resumed")
        XCTAssertEqual(statuses, ["正在聆听", "语音待机", "正在聆听"])
        probe.capture?(.init(packets: [Data(count: 640)], level: 0))
        XCTAssertEqual(probe.packets.map(\.count), [640])
        voice.stop()
        probe.capture?(.init(packets: [Data(count: 640)], level: 0))
        XCTAssertEqual(probe.packets.count, 1)
        XCTAssertTrue(probe.stopped && probe.closed)
    }

    @MainActor func testDeniedMicrophoneOrBadConfigNeverStartsCapture() async {
        let denied = MossProbe()
        denied.allowed = false
        let first = await denied.openVoice()
        XCTAssertNil(denied.sendEvent)
        first.stop()
        let probe = MossProbe()
        let second = await probe.openVoice(configure: false)
        probe.event("session.updated", ["error": "invalid tool"])
        XCTAssertTrue(probe.closed)
        XCTAssertNil(probe.capture)
        second.stop()
    }

    @MainActor func testTranscriptsTrackLatestTurnOnly() async {
        let probe = MossProbe()
        let voice = await probe.openVoice()
        var values: [String] = []
        voice.onUserBegan = { values.append("start") }
        voice.onTranscript = { text, isUser in values.append(isUser ? text : "AI " + text) }
        probe.event("input.speech.started")
        probe.event("input.transcript.updated", ["text": "unconfirmed"])
        probe.event("input.transcript.done", ["text": "A", "turn": "1"])
        probe.event("input.transcript.revised", ["text": "B", "turn": "1"])
        probe.event("input.speech.started")
        probe.event("input.transcript.revised", ["text": "stale", "turn": "1"])
        probe.event("output.transcript.done", ["text": "C"])
        XCTAssertEqual(values, ["start", "A", "B", "AI C"])
    }

    @MainActor func testToolCallsExecuteOnceAndWaitForAck() async {
        let probe = MossProbe()
        let voice = await probe.openVoice()
        var calls = [String]()
        voice.onTool = { name, args in
            calls.append(name)
            XCTAssertEqual(args["agent"] as? String, "codex")
            return "进行中"
        }
        let call: Object = ["type": "function_call", "name": "status", "call_id": "c",
                            "arguments": #"{"agent":"codex"}"#]
        probe.event("response.function_call_arguments.done", call)
        probe.event("response.done", ["response": ["output": [call]]])
        XCTAssertEqual(calls, ["status"])
        XCTAssertEqual(probe.actions.last, "conversation.item.create")
        XCTAssertEqual((probe.sent.last?["item"] as? Object)?["output"] as? String, "进行中")
        for _ in 0..<2 {
            probe.event("conversation.item.created", ["item": ["type": "function_call_output", "call_id": "c"]])
        }
        XCTAssertEqual(probe.actions.filter { $0 == "response.create" }.count, 1)
        probe.event("response.function_call_arguments.done", ["name": "status", "call_id": "b", "arguments": "[]"])
        probe.event("response.function_call_arguments.done", ["name": "other", "call_id": "d", "arguments": "{}"])
        probe.event("response.function_call_arguments.done", ["name": "status", "call_id": "f", "arguments": "{}"])
        probe.event("response.function_call_arguments.done", ["name": "status", "call_id": "g", "arguments": #"{"agent":"unknown"}"#])
        probe.event("response.function_call_arguments.done", ["name": "status", "call_id": "h", "arguments": #"{"agent":"codex","other":1}"#])
        XCTAssertEqual(calls.count, 1)
        probe.disconnect?("offline")
        probe.event("response.function_call_arguments.done", ["name": "status", "call_id": "e", "arguments": "{}"])
        XCTAssertEqual(calls.count, 1)
    }

    @MainActor func testShortSpeechFlushesOnDoneAndBackchannelFlushesImmediately() async {
        let probe = MossProbe()
        let voice = await probe.openVoice()
        defer { voice.stop() }
        probe.reply("response.created")
        probe.chunk("a")
        XCTAssertTrue(probe.flushed.isEmpty)
        probe.event("response.audio.context", ["turn_id":"t","run_id":"ack","kind":"backchannel","chunk_id":"b"])
        probe.output?(Data(count: 3200))
        XCTAssertEqual(probe.flushed, ["ack"])
        probe.reply("response.audio.done")
        XCTAssertEqual(probe.flushed, ["ack","r"])
        XCTAssertFalse(probe.actions.contains("playback.completed"))
        probe.finishes[0]()
        XCTAssertEqual(probe.actions.last, "playback.completed")
    }

    @MainActor func testSpokenRequiresRealPlaybackAndMatchingRequest() async {
        let probe = MossProbe()
        let voice = await probe.openVoice()
        var heard: [String] = []
        voice.onSpoken = { heard.append($0) }
        voice.speak("确认本次操作吗？")
        probe.reply("response.created", ["client_event_id": probe.currentID])
        probe.chunk("a")
        probe.chunk("b")
        probe.reply("response.audio.done")
        XCTAssertTrue(heard.isEmpty)
        probe.finishes[0]()
        XCTAssertTrue(heard.isEmpty)
        probe.finishes[1]()
        XCTAssertEqual(heard, ["确认本次操作吗？"])
        XCTAssertEqual(Array(probe.actions.suffix(3)), ["playback.chunk.completed", "playback.chunk.completed", "playback.completed"])
        probe.finishes[1]()
        XCTAssertEqual(heard.count, 1)
    }

    @MainActor func testLocalAndRemoteInterruptionNeverArmAnApproval() async {
        for local in [true, false] {
            let probe = MossProbe()
            let voice = await probe.openVoice()
            voice.onSpoken = { _ in XCTFail("Interrupted announcement") }
            voice.speak("是否同意？")
            probe.reply("response.created", ["client_event_id": probe.currentID])
            probe.chunk("a")
            if local { voice.silence() } else { probe.reply("response.audio.stop") }
            probe.finishes[0]()
            probe.reply("response.audio.done")
            XCTAssertEqual(probe.actions.last, "playback.stopped")
            XCTAssertEqual(probe.sent.last?["played_audio_ms"] as? Int, 11)
            XCTAssertFalse(probe.stopped)
        }
    }

    @MainActor func testPendingQuestionPrecedesQueuedProgressAndSilenceClearsRemainder() async {
        let probe = MossProbe()
        let voice = await probe.openVoice()
        voice.speak("正在开始")
        let first = probe.currentID
        for i in 1...12 { voice.speak("第 \(i) 步") }
        voice.speak("需要答复", priority: true)
        XCTAssertEqual(probe.actions.filter { $0 == "response.create" }.count, 1)
        probe.reply("response.created", ["client_event_id": first])
        probe.chunk("a")
        probe.finishes[0]()
        probe.reply("response.audio.done")
        for _ in 0..<30 where probe.actions.last != "response.create" { await Task.yield() }
        XCTAssertEqual((probe.sent.last?["response"] as? Object)?["speech"] as? String, "需要答复")
        let second = probe.currentID
        voice.silence()
        probe.event("response.cancelled", ["client_event_id": second])
        XCTAssertEqual(probe.actions.last, "response.cancel")
        XCTAssertEqual(probe.actions.filter { $0 == "response.create" }.count, 2)
    }

    @MainActor func testIncompleteAudioCannotArmAnApproval() async {
        let probe = MossProbe()
        let voice = await probe.openVoice()
        voice.onSpoken = { _ in XCTFail("Missing chunk was not heard") }
        voice.speak("请核对")
        probe.reply("response.created", ["client_event_id": probe.currentID])
        probe.chunk("a")
        probe.finishes[0]()
        probe.reply("response.audio.context", ["chunk_id": "b"])
        probe.reply("response.audio.done")
        XCTAssertTrue(probe.closed)
        XCTAssertFalse(probe.actions.contains("playback.completed"))
    }

    func testSyntheticAudioAtDifferentDeviceRates() throws {
        for rate in [44_100.0, 48_000.0] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let encoder = try XCTUnwrap(MossPCMInput(format: format))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(rate / 10)))
            buffer.frameLength = buffer.frameCapacity
            for i in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData?[0][i] = Float(0.2 * sin(Double(i) * 440 * 2 * .pi / rate))
            }
            var packets = [Data]()
            for _ in 0..<10 {
                let batch = try XCTUnwrap(encoder.convert(buffer))
                XCTAssertGreaterThan(batch.level, 0.1)
                packets += batch.packets
            }
            XCTAssertTrue((49...50).contains(packets.count))
            XCTAssertTrue(packets.allSatisfy { $0.count == 640 })
        }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let decoded = try MossAudio.decoded(Data([0, 128, 0, 64]), format: format)
        XCTAssertEqual(decoded.floatChannelData?[0][0], -1)
        XCTAssertEqual(decoded.floatChannelData?[0][1], 0.5)
        XCTAssertThrowsError(try MossAudio.decoded(Data([2]), format: format))
    }

    @MainActor func testSpeakWaitsForSpeechAndActiveReplyToFinish() async {
        let p = MossProbe(), v = await p.openVoice()
        p.event("input.speech.started")
        v.speak("一号已结束",priority:true)
        XCTAssertFalse(p.actions.contains("response.create"))
        p.event("input.transcript.done", ["turn":"1","text":"让反重力写一首诗"])
        p.reply("response.created")
        p.event("input.completed", ["turn":"1","run_id":"r","outcome":"response"])
        XCTAssertFalse(p.actions.contains("response.create"))
        p.chunk("1")
        p.reply("response.audio.done")
        p.finishes[0]()
        for _ in 0..<60 where p.actions.last != "response.create" { try? await Task.sleep(for:.milliseconds(20)) }
        XCTAssertEqual(p.actions.last,"response.create")
        v.stop()
    }
    @MainActor func testDelayedCallUsesOriginalSentenceAndRejectsUnboundMutations() async {
        let p = MossProbe()
        let v = MossVoice(makeSocket:{p},makeAudio:{_ in p},permission:{true})
        v.start(key:"test-only",instructions:"test",tools:VoiceRules.tools)
        for _ in 0..<50 where p.sendEvent == nil { await Task.yield() }
        p.event("session_attached")
        p.event("session.updated",["error":"","tools":VoiceRules.tools.compactMap{$0["name"] as? String}])
        var received = [String]()
        v.onTool = { _,_ in
            if let context = v.command, !context.consumed {
                received.append(context.text)
                context.consumed = true
            }
            return "ok"
        }
        for (id,words) in [("1","停止二号"),("2","现在进度如何")] {
            p.event("input.speech.started")
            p.event("input.transcript.done",["turn":id,"text":words])
            p.event("input.completed",["turn":id,"run_id":"r"+id,"outcome":"response"])
        }
        for (id,run) in [("a","r1"),("b","r1"),("c","bad")] {
            p.event("response.function_call_arguments.done",["call_id":id,"response_id":run,"name":"cancel_job","arguments":#"{"job":"2"}"#])
        }
        XCTAssertEqual(received,["停止二号"])
        XCTAssertNil(v.command)
        v.stop()
    }
    @MainActor func testInterruptionWithNoTurnIDAndStaleCancel() async {
        let p = MossProbe(), v = await p.openVoice()
        v.onSpoken = { _ in XCTFail("Interrupted playback") }
        v.speak("请确认")
        p.reply("response.created",["client_event_id":p.currentID])
        p.chunk("1")
        p.event("response.interrupted",["run_id":"r"])
        p.reply("response.audio.done")
        p.finishes[0]()
        XCTAssertEqual(p.actions.last,"playback.stopped")
        p.event("error", ["error":["code":"unknown_response"]])
        XCTAssertFalse(p.closed)
        v.speak("收到")
        XCTAssertEqual(p.actions.last,"response.create")
        v.stop()
    }
    @MainActor func testBadAcknowledgementDoesNotCapture() async {
        for broken: Object in [[:], ["error":""], ["tools":["status"]], ["tools":["wrong"], "error":""]] {
            let p = MossProbe(), v = await p.openVoice(configure:false)
            p.event("session.updated",broken)
            XCTAssertNil(p.capture)
            XCTAssertTrue(p.closed)
            v.stop()
        }
    }

    @MainActor func testOutputGateSendsOnlySilenceDuringPlaybackAndRestoresInput() async {
        let p = MossProbe()
        p.requiresOutputGate = true
        let v = await p.openVoice()
        let speech = Data(repeating: 17,count:640)
        let batch = MossPCMInput.Batch(packets:[speech],level:0.1)
        p.capture?(batch)
        p.reply("response.created")
        p.chunk("a")
        p.capture?(batch)
        p.reply("response.audio.done")
        p.finishes[0]()
        p.capture?(batch)
        try? await Task.sleep(for:.milliseconds(390))
        p.capture?(batch)
        XCTAssertEqual(p.packets,[speech, Data(count:640), Data(count:640), speech])
        v.stop()
    }

    @MainActor func testAudioResetAndStopDuringRetry() async {
        let p = MossProbe(), q = MossProbe()
        p.retryAudio = true
        q.retryAudio = true
        let first = await p.openVoice(), stopped = await q.openVoice()
        XCTAssertNil(p.capture)
        stopped.stop()
        try? await Task.sleep(for:.milliseconds(950))
        XCTAssertNotNil(p.capture)
        XCTAssertEqual(p.actions.filter{$0 == "mic_state"}.count,1)
        XCTAssertNil(q.capture)
        XCTAssertFalse(q.actions.contains("mic_state"))
        first.stop()
    }

    func testDuplexRouteUsesMonoFloatAtDeviceRate() throws {
        for rate in [44_100.0, 48_000.0] {
            let route = try MossAudio.duplexFormat(rate: rate)
            XCTAssertEqual(route.channelCount, 1)
            XCTAssertEqual(route.sampleRate, rate)
            XCTAssertEqual(route.commonFormat, .pcmFormatFloat32)
            XCTAssertNotNil(MossPCMInput(format: route))
        }
        XCTAssertThrowsError(try MossAudio.duplexFormat(rate: 0))
        XCTAssertThrowsError(try MossAudio.duplexFormat(rate: .nan))
    }

    @MainActor func testSpokenWordsPauseLocallyAndStreamVoiceBeforeStoppingExactlyOnce() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        v.onSpoken = { _ in XCTFail("Never confirm an interrupted prompt") }
        v.speak("一号请求查看目录",priority:true)
        p.reply("response.created",["client_event_id":p.currentID])
        p.chunk("a")
        let voice = Data(repeating: 23, count: 640)
        p.capture?(.init(packets:[voice],level:0.38))
        XCTAssertEqual(p.packets.last,voice)
        p.onset?()
        p.event("input.speech.started")
        XCTAssertTrue(p.playback.isEmpty)
        p.event("input.transcript.updated", ["turn":"u", "text":"帮我"])
        XCTAssertEqual(p.playback,["pause r"])
        XCTAssertFalse(p.actions.contains("playback.stopped"))
        p.reply("response.audio.stop",["reason":"barge-in"])
        p.reply("response.interrupted")
        p.finishes[0]()
        p.chunk("late")
        p.reply("response.audio.done")
        XCTAssertEqual(p.finishes.count,1)
        XCTAssertEqual(p.playback,["pause r","release r"])
        XCTAssertEqual(p.actions.filter { $0 == "playback.stopped" }.count,1)
        XCTAssertFalse(p.actions.contains("playback.completed"))
        p.capture?(.init(packets:[voice],level:0.5))
        XCTAssertEqual(p.packets,[voice,voice])
    }

    @MainActor func testAcknowledgementPlaysThroughWithoutStopping() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        v.speak("介绍进度")
        p.reply("response.created",["client_event_id":p.currentID])
        p.chunk("a")
        p.event("input.speech.started")
        p.event("input.transcript.done",["turn":"8","text":"嗯"])
        p.event("input.completed",["turn":"8","outcome":"no_response"])
        XCTAssertTrue(p.playback.isEmpty)
        p.reply("response.audio.done")
        p.finishes[0]()
        XCTAssertEqual(p.actions.last,"playback.completed")
        XCTAssertFalse(p.actions.contains("playback.stopped"))
    }

    @MainActor func testStaleCancelAndOldTicketCannotResumeAfterInterjection() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        v.speak("请求一",priority:true,topic:.ticket(1))
        let event = p.currentID
        v.speak("请求一",priority:true,topic:.ticket(1))
        v.speak("请求二",priority:true,topic:.ticket(2))
        v.withdraw(.ticket(2))
        v.withdraw(.ticket(1))
        p.event("error",["error":["code":"unknown_response","client_event_id":event]])
        p.reply("response.created",["client_event_id":event])
        p.chunk("a")
        XCTAssertEqual(p.actions.filter { $0 == "response.create" }.count,1)
        XCTAssertTrue(p.finishes.isEmpty)
    }

    @MainActor func testServerCancellationReleasesIdentifiedPlayback() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        v.onSpoken = { _ in XCTFail("No cancelled question is complete") }
        v.speak("请确认",priority:true)
        let event = p.currentID
        p.reply("response.created",["client_event_id":event])
        p.chunk("a")
        p.event("response.cancelled",["client_event_id":event])
        p.reply("response.audio.done")
        p.finishes[0]()
        XCTAssertEqual(p.actions.last,"playback.stopped")
        XCTAssertFalse(p.closed)
    }

    @MainActor func testLateInputCannotRearmAnInterruptedCommand() async {
        let p = MossProbe()
        let v = MossVoice(makeSocket:{ p }, makeAudio:{ _ in p }, permission:{ true })
        defer { v.stop() }
        v.start(key:"test-only",instructions:"test",tools:VoiceRules.tools)
        for _ in 0..<50 where p.sendEvent == nil { await Task.yield() }
        p.event("session_attached")
        p.event("session.updated",["error":"","tools":VoiceRules.tools.compactMap{$0["name"] as? String}])
        v.onTool = { _,_ in XCTFail("Cancelled tool ran"); return "unexpected" }
        p.event("input.speech.started")
        p.event("input.transcript.done",["turn":"1","text":"停止二号"])
        p.reply("response.created")
        p.reply("response.interrupted")
        p.event("input.completed",["turn":"1","run_id":"r","outcome":"response"])
        p.event("response.function_call_arguments.done",["call_id":"a","response_id":"r","name":"cancel_job","arguments":#"{"job":"2"}"#])
        XCTAssertEqual(p.actions.last,"conversation.item.create")
    }

    @MainActor func testPauseKeepsNewChunksAndResumesOnceOnNoResponse() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        var heard: [String] = []
        v.onSpoken = { heard.append($0) }
        v.speak("完整播报")
        p.reply("response.created", ["client_event_id":p.currentID])
        p.chunk("a")
        p.onset?()
        p.onset?()
        p.event("input.speech.started")
        p.event("input.transcript.updated", ["turn":"8","text":"我知道"])
        p.chunk("b")
        p.reply("response.audio.done")
        p.event("input.speech.stopped")
        p.event("input.transcript.done", ["turn":"8","text":"我知道了。"])
        p.event("input.completed", ["turn":"7","outcome":"no_response"])
        XCTAssertEqual(p.playback,["pause r"])
        XCTAssertFalse(p.actions.contains("playback.stopped"))
        XCTAssertFalse(p.actions.contains("playback.completed"))
        XCTAssertEqual(p.finishes.count,2)
        p.event("input.completed", ["turn":"8","outcome":"no_response"])
        p.event("input.completed", ["turn":"8","outcome":"no_response"])
        XCTAssertEqual(p.playback,["pause r","resume r"])
        p.finishes[0]()
        XCTAssertTrue(heard.isEmpty)
        p.finishes[1]()
        XCTAssertEqual(heard,["完整播报"])
        XCTAssertEqual(p.actions.last,"playback.completed")
    }

    @MainActor func testMissingDecisionTimeoutCannotResurrectCancelledPlayback() async {
        let p = MossProbe(), v = await p.openVoice()
        let q = MossProbe(), w = await q.openVoice()
        defer { v.stop(); w.stop() }
        for x in [p,q] {
            x.reply("response.created")
            x.chunk("a")
            x.onset?()
            x.event("input.speech.started")
            x.event("input.transcript.done", ["turn":"1", "text":"听到了"])
        }
        w.silence()
        try? await Task.sleep(for:.milliseconds(1700))
        XCTAssertEqual(p.playback,["pause r","resume r"])
        XCTAssertEqual(q.playback,["pause r","release r"])
        XCTAssertFalse(p.actions.contains("playback.stopped"))
    }

    @MainActor func testPausedVoiceDoesNotOverlapNewAnswerOrCancelIt() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        p.reply("response.created")
        p.chunk("a")
        p.onset?()
        p.event("input.speech.started")
        p.event("input.transcript.done",["turn":"7","text":"现在进度如何"])
        p.event("response.created",["turn_id":"7","run_id":"other"])
        p.event("input.completed",["turn":"7","outcome":"response","run_id":"other"])
        p.reply("response.audio.stop")
        p.reply("response.interrupted")
        p.event("response.audio.context",["run_id":"other","turn_id":"7","chunk_id":"audio"])
        p.output?(Data(count:64))
        p.event("response.audio.done",["run_id":"other","turn_id":"7"])
        p.finishes[0]()
        p.finishes[1]()
        XCTAssertEqual(p.playback,["pause r","release r","release other"])
        XCTAssertEqual(p.actions.filter{$0 == "playback.stopped"}.count,1)
        XCTAssertEqual(p.actions.last,"playback.completed")
    }

    @MainActor func testGateNeverFreezesPlaybackAndOldSessionCannotPause() async {
        let p = MossProbe()
        p.requiresOutputGate = true
        let v = await p.openVoice()
        let old = p.onset
        p.reply("response.created")
        p.chunk("a")
        p.onset?()
        p.event("input.speech.started")
        XCTAssertTrue(p.playback.isEmpty)
        v.stop()
        p.requiresOutputGate = false
        old?()
        XCTAssertTrue(p.playback.isEmpty)
    }

    func testStrongOnsetRequiresTwoVoicedWindowsAndRearms() {
        for sampleRate in [16000,44100,48000] {
            let detector = SpeechOnset(sampleRate:Double(sampleRate))
            let n = sampleRate/100
            func submit(_ samples:[Float]) -> Bool {
                samples.withUnsafeBufferPointer { detector.process($0) }
            }
            let omega = 2 * Double.pi * 230 / Double(sampleRate)
            let tone = (0..<n).map { i in Float(0.15 * sin(omega * Double(i))) }
            let quiet = [Float](repeating:0,count:n)
            var click = quiet
            click[3] = 0.8
            XCTAssertFalse(submit(click))
            XCTAssertFalse(submit(quiet))
            XCTAssertFalse(submit(tone))
            XCTAssertTrue(submit(tone))
            XCTAssertFalse(submit(tone))
            for _ in 0..<14 { XCTAssertFalse(submit(quiet)) }
            XCTAssertFalse(submit(tone))
            XCTAssertTrue(submit(tone))
        }
    }

    func testSoftBurstsDoNotTriggerVoicedCandidateButSustainedSpeechDoes() {
        for rate in [16000,44100,48000] {
            let n = rate / 100
            let detector = SpeechOnset(sampleRate: Double(rate))
            func pulse(_ amplitude: Float) -> Bool {
                let samples = (0..<n).map { amplitude * Float(sin(2 * Double.pi * 200 * Double($0) / Double(rate))) }
                return samples.withUnsafeBufferPointer { detector.process($0) }
            }
            for _ in 0..<300 { XCTAssertFalse(pulse(0.012)) }
            for _ in 0..<5 { XCTAssertFalse(pulse(0.070)) }
            XCTAssertFalse(pulse(0))
            for _ in 0..<10 { XCTAssertFalse(pulse(0.036)) }
            XCTAssertTrue(pulse(0.036))
            for _ in 0..<14 { XCTAssertFalse(pulse(0)) }
            for _ in 0..<5 { XCTAssertFalse(pulse(0.070)) }
            XCTAssertTrue(pulse(0.070))
        }
    }

    func testAperiodicNoiseDoesNotTriggerVoicedCandidateButAPitchedVoiceDoes() {
        for rate in [16000, 44100, 48000] {
            let detector = SpeechOnset(sampleRate: Double(rate))
            var seed: UInt32 = 123
            let noisy = (0..<(rate / 4)).map { _ -> Float in
                seed = 1664525 &* seed &+ 1013904223
                return 0.2 * Float(Int32(bitPattern: seed)) / Float(Int32.max)
            }
            XCTAssertFalse(noisy.withUnsafeBufferPointer { detector.process($0) })
            for frequency in [95.0, 180.0, 320.0] {
                let silence = [Float](repeating: 0, count: rate / 5)
                XCTAssertFalse(silence.withUnsafeBufferPointer { detector.process($0) })
                let step = 2 * Double.pi * frequency / Double(rate)
                let voice = (0..<(rate / 25)).map { Float(0.18 * sin(step * Double($0))) }
                var hits = 0
                voice.withUnsafeBufferPointer { buffer in
                    for i in stride(from: 0, to: buffer.count, by: 137) {
                        if detector.process(UnsafeBufferPointer(rebasing: buffer[i..<min(i+137,buffer.count)])) {
                            hits += 1
                        }
                    }
                }
                XCTAssertEqual(hits, 1, "rate=\(rate) hz=\(frequency)")
            }
        }
    }

    @MainActor func testSpeechDuringNetworkGapPausesNextPacketUntilDecision() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        p.reply("response.created")
        p.chunk("a")
        p.finishes[0]()
        p.event("input.speech.started")
        p.event("input.transcript.updated", ["turn":"1", "text":"我想说", "stable_text":"我想"])
        p.chunk("b")
        XCTAssertEqual(p.playback, ["pause r"])
        p.event("input.transcript.done", ["turn":"1", "text":"我想说。"])
        p.event("input.completed", ["turn":"1", "outcome":"no_response"])
        XCTAssertEqual(p.playback, ["pause r", "resume r"])
    }

    @MainActor func testUnconfirmedLocalNoiseDoesNotBlockServerOrNextReply() async {
        let p = MossProbe(), v = await p.openVoice()
        defer { v.stop() }
        p.reply("response.created")
        p.chunk("a")
        for _ in 0..<20 { p.onset?() }
        p.event("input.speech.started")
        XCTAssertTrue(p.playback.isEmpty)
        p.event("input.transcript.updated",["turn":"10","text":"等一下"])
        XCTAssertEqual(p.playback.last,"pause r")
        p.event("input.transcript.done",["turn":"10","text":"对"])
        XCTAssertEqual(p.playback.last,"resume r")
        p.event("input.completed",["turn":"10","outcome":"no_response"])
        XCTAssertEqual(p.playback.last,"resume r")
        p.reply("response.audio.done")
        p.finishes[0]()
        p.event("response.audio.context",["run_id":"next","turn_id":"two","chunk_id":"b"])
        p.output?(Data(count:640))
        p.onset?()
        XCTAssertEqual(p.playback.last,"release r")
        p.event("input.speech.started")
        p.event("input.transcript.updated",["turn":"11","text":"停"])
        XCTAssertEqual(p.playback.last,"pause next")
    }

}

extension MossVoiceTests {
    @MainActor func testCompatibilityIsScopedToASingleConnection() async throws {
        var modes: [Bool] = []
        let p = MossProbe()
        let v = MossVoice(makeSocket:{ p }, makeAudio:{ standard in modes.append(standard);return p }, permission:{true})
        defer {v.stop()}
        for standard in [true,false] {
            p.sendEvent = nil
            if standard {v.start(key:"test-only",instructions:"中文",tools:[],compatible:true)}
            else {v.start(key:"test-only",instructions:"中文",tools:[])}
            for _ in 0..<80 where p.sendEvent == nil {await Task.yield()}
            p.event("session_attached")
            p.event("session.updated", ["error":"","tools":[String]()])
            v.stop()
        }
        XCTAssertEqual(modes,[true,false])
    }
}

extension MossVoiceTests {
    @MainActor func testOnlyNamedDispatchHoldsPreambleNotChatOrResult() async throws {
        for words in ["请让 Muse 帮我计算三十七加二十六等于多少？只回复数字，不要做其他操作。",
                      "请让 Grobbot 帮我计算八十四减二十九等于多少？只回复数字，不要做其他操作。",
                      "三十七加二十六等于多少？", "有什么新消息？"] {
            let p=MossProbe()
            let voice=MossVoice(makeSocket:{p},makeAudio:{ _ in p },permission:{true})
            let fixture=try DeskFixture(voice:voice)
            defer { fixture.cleanUp() }
            voice.start(key:"test-only",instructions:VoiceRules.instructions,tools:VoiceRules.tools)
            for _ in 0..<80 where p.sendEvent == nil {await Task.yield()}
            p.event("session_attached")
            p.event("session.updated", ["error":"","tools":VoiceRules.tools.compactMap{$0["name"] as? String}])
            p.event("input.speech.started")
            p.event("input.speech.stopped")
            p.event("input.transcript.done",["turn":"1","text":words])
            p.event("input.completed",["turn":"1","run_id":"r","outcome":"response"])
            p.chunk("a")
            p.chunk("b")
            XCTAssertEqual(p.dispatchLeads,words.hasPrefix("请让") ? ["r"] : [],words)
            XCTAssertTrue(fixture.agents.isEmpty)
            p.event("response.audio.context",["chunk_id":"other","run_id":"report","turn_id":"outside","client_event_id":"event"])
            p.output?(Data([0,0]))
            XCTAssertFalse(p.dispatchLeads.contains("report"))
        }
    }
}
