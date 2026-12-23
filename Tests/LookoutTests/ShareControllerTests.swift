import Foundation
import XCTest
@testable import Lookout

// Retain retired callbacks on purpose: late permission results, old devices
// and writes from a previous socket must never resume sharing.
@MainActor private final class CaptureProbe: ShareCapture {
    struct Attempt {
        let source: ShareSource
        let spec: ShareSpec
        let emit: @MainActor (SharePayload) -> Void
        let fail: @MainActor (String) -> Void
    }
    var attempts: [Attempt] = []
    var stops: [ShareSource] = []
    var deny = Set<ShareSource>()
    var blocked: MacPermission?
    var holdPermission = false
    var permission: CheckedContinuation<Void,Never>?
    func start(_ source: ShareSource, spec: ShareSpec, emit: @escaping @MainActor (SharePayload) -> Void,
               fail: @escaping @MainActor (String) -> Void) async throws {
        attempts.append(Attempt(source:source,spec:spec,emit:emit,fail:fail))
        if holdPermission { await withCheckedContinuation { permission = $0 } }
        if let blocked { throw AccessFailure(blocked) }
        if deny.contains(source) { throw NSError(domain:"fake",code:1,userInfo:[NSLocalizedDescriptionKey:"权限未授予"]) }
    }
    func stop(_ source: ShareSource) { stops.append(source) }
    func release() { permission?.resume(); permission = nil }
}

// A deliberately slow writer. The acknowledgement can arrive even after
// cancellation, unlike the default in-memory transport.
@MainActor private final class SuspendedWriter: MossTransport {
    var discarded = [ShareSource]()
    var buffered = [ShareSource]()
    var written: (@MainActor () -> Void)?
    var refuse = false
    func open(key:String,receive:@escaping (Object)->Void,audio:@escaping (Data)->Void,end:@escaping (String)->Void) {}
    func send(_ event:Object) {}
    func sendPCM(_ data:Data) {}
    func sendShared(_ data:Data,from source:ShareSource,written:(@MainActor ()->Void)?) -> Bool {
        guard !refuse else { return false }
        buffered.append(source)
        self.written = written
        return true
    }
    func discardShared(_ source:ShareSource) {
        discarded.append(source)
        buffered.removeAll { $0 == source }
    }
    func close() {}
}

@MainActor private final class ShareRig {
    let p = MossProbe()
    let device = CaptureProbe()
    let share: ShareController
    let voice: MossVoice
    let pcm = Data(repeating:0x11,count:640)
    let key = Data([0,0,0,1,0x65,0x88])
    let delta = Data([0,0,0,1,0x41,0x33])
    let spec = ShareSpec(fps:6,bitrateKbps:800,longSide:768,keyframeMS:3000)

    init() {
        let controller = ShareController(capture:device)
        share = controller
        p.requiresOutputGate = true
        voice = MossVoice(share:controller,makeSocket:{ [p] in p },makeAudio:{ [p] _ in p },permission:{ true })
        voice.onTool = { name,_ in XCTFail("Unexpected dispatch to another tool: " + name); return "" }
    }
    func connect(retry: Bool = false) async throws {
        p.retryAudio = retry
        p.sendEvent = nil
        p.capture = nil
        voice.start(key:"test-only",instructions:VoiceRules.instructions,tools:VoiceRules.tools)
        try await eventually { self.p.sendEvent != nil }
        p.event("session_attached")
        p.event("session.updated",["error":"","tools":VoiceRules.tools.compactMap { $0["name"] as? String }])
        try await eventually { self.p.capture != nil }
    }
    func close() { voice.stop(); device.release() }
    func eventually(_ test: () -> Bool, file:StaticString = #filePath,line:UInt = #line) async throws {
        let end = ContinuousClock.now.advanced(by:.seconds(4))
        while !test() && ContinuousClock.now < end { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertTrue(test(),file:file,line:line)
    }
    func ready(codec:String = "h264",fps:Int? = nil) {
        let stream:Object = ["codec":codec,"fps":fps ?? spec.fps,"max_long_side":spec.longSide,
                             "bitrate_kbps":spec.bitrateKbps,"keyframe_interval_ms":spec.keyframeMS]
        p.event("media.configured",["error":"","video":["stream":stream]])
    }
    func attempt(_ source:ShareSource, number:Int = 1) async throws -> CaptureProbe.Attempt {
        try await eventually { self.device.attempts.filter { $0.source == source }.count >= number }
        return try XCTUnwrap(device.attempts.filter { $0.source == source }.last)
    }
    func say(_ n:Int, _ words:String) {
        p.event("input.speech.started")
        p.event("input.speech.stopped")
        p.event("input.transcript.done",["turn":"t\(n)","text":words])
        p.event("input.completed",["turn":"t\(n)","run_id":"r\(n)","outcome":"response"])
    }
    func call(_ n:Int, _ source:String, _ mode:String = "start", id:String? = nil) throws {
        let raw = try JSONEncoder().encode(["source":source,"mode":mode])
        p.event("response.function_call_arguments.done",[
            "call_id":id ?? "c\(n)", "name":"share_media", "response_id":"r\(n)",
            "arguments":String(decoding:raw,as:UTF8.self)])
    }
    func reply(_ id:String) -> Object? {
        p.sent.compactMap { $0["item"] as? Object }.first { $0["call_id"] as? String == id }
    }
    func state(_ source:String) -> [Object] {
        p.sent.filter { $0["action"] as? String == "video.state" && $0["source"] as? String == source }
    }
    var focus:[String] {
        p.sent.filter { $0["action"] as? String == "video.stream_focus" }.compactMap { $0["source"] as? String }
    }
    var wake:[String] {
        p.sent.compactMap { (($0["session"] as? Object)?["wake_policy"] as? Object)?["type"] as? String }
    }
    func microphone() { p.capture?(.init(packets:[pcm],level:0.13)) }
}

final class ShareControllerTests: XCTestCase {
    @MainActor func testNoCaptureOrMediaHandshakeUntilRequestAndNoAutoResume() async throws {
        let r = ShareRig(); defer { r.close() }
        for source in ShareSource.allCases { r.share.toggle(source) }
        XCTAssertTrue(r.share.pending.isEmpty)
        try await r.connect()
        r.ready()
        r.microphone()
        XCTAssertTrue(r.device.attempts.isEmpty)
        XCTAssertTrue(r.share.active.isEmpty)
        XCTAssertFalse(r.p.actions.contains("media.mode"))
        XCTAssertFalse(r.p.actions.contains("video.state"))
        XCTAssertEqual(r.p.packets,[r.pcm])
        r.share.toggle(.screen)
        XCTAssertEqual(Array(r.p.actions.suffix(2)),["media.mode","media.configure"])
        XCTAssertEqual(r.p.sent.dropLast().last?["binary_protocol"] as? String,"tagged-v1")
        XCTAssertTrue(r.device.attempts.isEmpty)
        r.ready()
        let first = try await r.attempt(.screen)
        XCTAssertEqual(first.spec,r.spec)
        first.emit(.video(r.key,true))
        XCTAssertEqual(r.share.active,[.screen])
        let oldAudio = r.p.capture
        r.p.disconnect?("offline")
        XCTAssertEqual(r.device.stops,[.screen])
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty)
        try await r.connect()
        let count = r.p.packets.count
        oldAudio?(.init(packets:[r.pcm],level:0))
        first.emit(.video(r.key,true))
        r.microphone()
        XCTAssertEqual(Array(r.p.packets.dropFirst(count)),[r.pcm])
        XCTAssertEqual(r.device.attempts.count,1)
        XCTAssertEqual(r.p.actions.filter { $0 == "media.mode" }.count,1)
    }

    @MainActor func testVoiceSnapshotWaitsForMatchingImageReceiptWithoutVideoOrAudioReframing() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.say(1,"我现在屏幕上面有什么？")
        try r.call(1,"snapshot")
        try r.call(1,"snapshot") // Duplicate tool event
        XCTAssertEqual(r.share.pending,[.snapshot])
        XCTAssertNil(r.reply("c1"))
        let attempt = try await r.attempt(.snapshot)
        attempt.emit(.audio(r.pcm))
        attempt.emit(.video(r.key,true))
        attempt.emit(.jpeg(Data()))
        XCTAssertTrue(r.p.packets.isEmpty && r.state("screen").isEmpty)
        let image = Data([0xff,0xd8,0xff,0xd9])
        attempt.emit(.jpeg(image))
        attempt.emit(.jpeg(image))
        let events = r.p.sent.compactMap { $0["item"] as? Object }
        XCTAssertEqual(events.count,1)
        let item = try XCTUnwrap(events.first)
        XCTAssertEqual(item["type"] as? String,"message")
        XCTAssertEqual(item["role"] as? String,"user")
        let parts = try XCTUnwrap(item["content"] as? [Object])
        XCTAssertTrue((parts.first?["text"] as? String)?.contains("我现在屏幕上面有什么") == true)
        XCTAssertEqual(parts.last?["type"] as? String,"input_image")
        XCTAssertEqual(parts.last?["image_url"] as? String,"data:image/jpeg;base64,"+image.base64EncodedString())
        XCTAssertFalse(r.p.actions.contains("media.mode"))
        XCTAssertFalse(r.p.actions.contains("video.state"))
        r.microphone()
        XCTAssertEqual(r.p.packets,[r.pcm])
        r.p.event("conversation.item.created",["item":["id":"stale","type":"message"]])
        XCTAssertNil(r.reply("c1"))
        XCTAssertEqual(r.share.pending,[.snapshot])
        r.p.event("conversation.item.created",["item":item])
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty)
        try await r.eventually { r.reply("c1") != nil }
        let result = try XCTUnwrap(r.reply("c1"))
        XCTAssertTrue((result["output"] as? String)?.contains("截图") == true)
        r.p.event("conversation.item.created",["item":result])
        XCTAssertEqual((r.p.sent.last?["response"] as? Object)?["call_ids"] as? [String],["c1"])
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty)
        XCTAssertEqual(r.device.stops,[.snapshot])
        attempt.emit(.jpeg(image))
        XCTAssertEqual(r.p.packets.count,1)
    }

    @MainActor func testSeparateVisualChannelsMicSampleClockAndFocusRestoration() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.microphone()
        r.share.toggle(.screen)
        r.share.toggle(.camera)
        r.microphone()
        XCTAssertEqual(r.p.packets,[r.pcm,Data([0])+r.pcm])
        XCTAssertEqual(r.p.actions.filter { $0 == "media.configure" }.count,1)
        r.ready()
        let screen = try await r.attempt(.screen)
        let camera = try await r.attempt(.camera)
        screen.emit(.video(r.key,true))
        camera.emit(.video(r.delta,false))
        XCTAssertTrue(r.state("camera").isEmpty)
        camera.emit(.video(r.key,true))
        camera.emit(.video(r.delta,false))
        let clock = Data([128,2,0,0,0,0,0,0]) // 640 samples little-endian
        let expected = [Data([6])+clock+Data([1])+r.key,Data([5])+clock+Data([1])+r.key,Data([5])+clock+Data([0])+r.delta]
        XCTAssertEqual(Array(r.p.packets.dropFirst(2)),expected)
        XCTAssertEqual(r.focus,["screen","camera"])
        XCTAssertNil(r.state("camera").first?["audio"])
        XCTAssertEqual(r.wake,["speech","speech_and_vision"])
        r.share.toggle(.camera)
        XCTAssertEqual(r.focus,["screen","camera","screen"])
        camera.emit(.video(r.delta,false))
        XCTAssertEqual(r.p.packets.count,5)
        r.share.toggle(.snapshot)
        let still = try await r.attempt(.snapshot)
        still.emit(.jpeg(Data([0xff,0xd8,0xff,0xd9])))
        let image = try XCTUnwrap(r.p.sent.last?["item"] as? Object)
        r.p.event("conversation.item.created", ["item":image])
        XCTAssertEqual(r.device.attempts.count,3)
        XCTAssertEqual(r.share.active,[.screen])
        XCTAssertEqual(r.state("screen").count,1)
        XCTAssertTrue(r.share.pending.isEmpty)
        r.share.stopAll()
        XCTAssertEqual(r.wake.last,"speech")
        XCTAssertEqual(r.state("camera").last?["enabled"] as? Bool,false)
        XCTAssertEqual(r.state("screen").last?["enabled"] as? Bool,false)
    }

    @MainActor func testSystemSoundHasItsOwnPacketsAndSurvivesStoppingScreen() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.say(1,"听听电脑正在放的声音")
        try r.call(1,"systemAudio")
        r.ready()
        let audio = try await r.attempt(.systemAudio)
        audio.emit(.audio(Data(count:639)))
        audio.emit(.video(r.key,true))
        XCTAssertTrue(r.p.packets.isEmpty)
        audio.emit(.audio(r.pcm))
        audio.emit(.audio(r.pcm))
        XCTAssertEqual(r.p.packets,[Data([7,0,0,0,0,0,0,0,0])+r.pcm,Data([7,64,1,0,0,0,0,0,0])+r.pcm])
        XCTAssertEqual(r.share.active,[.systemAudio])
        XCTAssertEqual(r.state("screen").last?["audio"] as? Bool,true)
        XCTAssertTrue(r.focus.isEmpty)
        XCTAssertEqual(r.wake,["speech"])
        r.say(2,"接下来一直看着主屏幕")
        try r.call(2,"screen")
        let live = try await r.attempt(.screen)
        live.emit(.video(r.key,true))
        r.say(3,"不用再看屏幕了")
        try r.call(3,"screen","stop")
        XCTAssertEqual(r.share.active,[.systemAudio])
        audio.emit(.audio(r.pcm))
        XCTAssertEqual(r.p.packets.last?.first,7)
        XCTAssertEqual(r.state("screen").last?["enabled"] as? Bool,true)
        r.say(4,"所有共享都关掉")
        try r.call(4,"all","stop")
        XCTAssertTrue(r.share.active.isEmpty)
        XCTAssertEqual(r.state("screen").last?["enabled"] as? Bool,false)
        XCTAssertEqual(r.state("screen").last?["audio"] as? Bool,false)
        r.microphone()
        XCTAssertEqual(r.p.packets.last,Data([0])+r.pcm)
    }

    @MainActor func testManualOverrideAndLatePermissionCannotResurrectPreviousSource() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.device.holdPermission = true
        r.say(1,"帮我看看周围是什么")
        try r.call(1,"camera")
        r.ready()
        let previous = try await r.attempt(.camera)
        r.say(2,"打开摄像头")
        r.share.stopAll()
        try r.call(2,"camera")
        XCTAssertTrue(r.share.pending.isEmpty)
        r.device.holdPermission = false
        r.share.toggle(.camera)
        let replacement = try await r.attempt(.camera,number:2)
        r.device.release()
        previous.emit(.video(r.key,true))
        previous.fail("上一次设备已关闭")
        XCTAssertTrue(r.p.packets.isEmpty)
        XCTAssertEqual(r.share.pending,[.camera])
        replacement.emit(.video(r.key,true))
        XCTAssertEqual(r.share.active,[.camera])
        replacement.fail("摄像头已断开")
        XCTAssertTrue(r.share.active.isEmpty)
        XCTAssertEqual(r.state("camera").last?["enabled"] as? Bool,false)
    }

    @MainActor func testRefusalsStaleVoiceAndNonSpeechResponsesCannotStartCapture() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        try r.call(0,"camera")
        r.p.event("output.transcript.done",["text":"打开摄像头"])
        try r.call(0,"screen",id:"assistant")
        r.say(1,"打开摄像头")
        r.say(2,"先别开摄像头")
        try r.call(1,"camera")
        try r.call(2,"camera")
        r.say(3,"打开��摄像头")
        try r.call(3,"camera")
        r.say(4,"打开摄像头")
        try r.call(4,"all")
        r.say(5,"打开摄像头")
        try r.call(5,"unknown")
        for (i,text) in ["好的","嗯","对","不要开摄像头","请你先关闭摄像头","别再看我"].enumerated() {
            r.say(i+10,text)
            try r.call(i+10,"camera")
        }
        var receipt: String?
        r.share.request(["source":"screen","mode":"start"],words:"请持续观察",began:Date().addingTimeInterval(-90)) { receipt = $0 }
        XCTAssertNotNil(receipt)
        XCTAssertFalse(r.p.actions.contains("media.mode"))
        XCTAssertTrue(r.device.attempts.isEmpty && r.share.pending.isEmpty)
    }

    @MainActor func testNegotiationFailureDoesNotKillMicAndFailedPermissionNeverEnablesVideo() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect(retry:true)
        r.microphone()
        r.share.toggle(.screen)
        r.ready(codec:"vp9")
        XCTAssertTrue(r.share.pending.isEmpty)
        r.microphone()
        XCTAssertEqual(r.p.packets,[r.pcm,Data([0])+r.pcm])
        r.share.toggle(.camera)
        r.ready(fps:0)
        XCTAssertTrue(r.device.attempts.isEmpty)
        r.device.deny = [.camera]
        r.share.toggle(.camera)
        r.ready()
        try await r.eventually { !r.device.attempts.isEmpty && r.share.pending.isEmpty }
        XCTAssertEqual(r.device.stops.last,.camera)
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty)
        XCTAssertFalse(r.p.actions.contains("video.state"))
        XCTAssertEqual(r.p.actions.filter { $0 == "media.mode" }.count,1)
        XCTAssertEqual(r.p.actions.filter { $0 == "media.configure" }.count,3)
        r.microphone()
        XCTAssertEqual(r.p.packets.last,Data([0])+r.pcm)
    }

    @MainActor func testPermissionRecoveryNeverStartsCaptureOnItsOwn() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.device.blocked = .screen
        r.share.toggle(.snapshot)
        try await r.eventually { r.share.blockedPermission == .screen }
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty)
        XCTAssertFalse(r.p.actions.contains("conversation.item.create"))
        r.share.clearBlock(.camera)
        XCTAssertEqual(r.share.blockedPermission, .screen)
        r.device.blocked = nil
        r.share.clearBlock(.screen)
        XCTAssertNil(r.share.blockedPermission)
        XCTAssertNil(r.share.note)
        XCTAssertEqual(r.device.attempts.count, 1)
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty)
        r.device.blocked = .camera
        r.share.toggle(.camera)
        r.ready()
        try await r.eventually { r.share.blockedPermission == .camera }
        XCTAssertFalse(r.p.actions.contains("video.state"))
        r.voice.stop()
        XCTAssertNil(r.share.blockedPermission)
    }

    @MainActor func testShutdownDuringSetupRejectsLateAcknowledgementsAndOldCallbacks() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.share.toggle(.camera)
        r.share.toggle(.camera)
        r.ready()
        XCTAssertTrue(r.device.attempts.isEmpty)
        r.say(1,"一直看着屏幕")
        try r.call(1,"screen")
        try r.call(1,"camera",id:"second")
        let first = try await r.attempt(.screen)
        first.emit(.video(r.key,true))
        XCTAssertEqual(r.share.active,[.screen])
        r.share.toggle(.systemAudio)
        let pending = try await r.attempt(.systemAudio)
        let staleReceive = r.p.sendEvent
        r.voice.stop()
        XCTAssertTrue(r.p.closed && r.p.stopped)
        XCTAssertTrue(r.share.pending.isEmpty && r.share.active.isEmpty)
        XCTAssertEqual(Set(r.device.stops),[.screen,.camera,.systemAudio])
        XCTAssertEqual(Set(r.device.attempts.map(\.source)),[.screen,.systemAudio])
        let sent = r.p.sent.count
        staleReceive?(["action":"media.configured","data":[:]])
        pending.emit(.audio(r.pcm))
        first.emit(.video(r.delta,false))
        XCTAssertEqual(r.p.sent.count,sent)
        XCTAssertEqual(r.p.packets.count,1)
        XCTAssertNil(r.reply("c1"))
    }

    @MainActor func testExplicitRefusalOrConflictingSourceBlocksAnErroneousTool() async throws {
        let examples = [
            ("刚才那张截图里面什么颜色","snapshot"), ("上一张截图里有什么","screen"),
            ("刚才那张图片的图案是什么","camera"),
            ("我不想让你开摄像头","camera"), ("摄像头不要开","camera"), ("不要开摄像头","camera"),
            ("打开摄像头","screen"), ("打开摄像头","systemAudio"), ("看看我周围的世界","screen"),
            ("听一下电脑声音","camera"), ("截一张图","camera"), ("网页上写着打开摄像头","camera"), ("你有没有看屏幕的功能","screen")
        ]
        for (i,example) in examples.enumerated() {
            let r = ShareRig(); defer { r.close() }
            try await r.connect()
            r.say(i+1,example.0)
            try r.call(i+1,example.1)
            XCTAssertTrue(r.share.pending.isEmpty,example.0)
            XCTAssertNotNil(r.reply("c\(i+1)"),example.0)
            XCTAssertFalse(r.p.actions.contains("media.mode"),example.0)
            XCTAssertTrue(r.device.attempts.isEmpty)
        }
    }

    @MainActor func testFailedSpokenConfirmationReflectsLocalStateWithoutReopening() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.say(1,"停止所有共享")
        try r.call(1,"all","stop")
        r.p.event("response.ended",["run_id":"r1","turn_id":"t1","status":"failed"])
        XCTAssertTrue(r.share.note?.contains("没有持续共享") == true)
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty && r.device.attempts.isEmpty)
    }

    @MainActor func testCurrentDisplayQuestionCannotGrantContinuousCapture() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.say(1,"我现在屏幕上写着什么，显示的是什么内容")
        try r.call(1,"screen")
        XCTAssertEqual(r.share.pending,[.snapshot])
        r.ready()
        try await r.eventually { !r.device.attempts.isEmpty }
        XCTAssertEqual(r.device.attempts.map(\.source),[.snapshot])
    }

    @MainActor func testRevisedRefusalWhileWaitingForPermissionRevokesTheOriginalTurn() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        r.device.holdPermission = true
        r.say(1,"打开摄像头")
        try r.call(1,"camera")
        r.ready()
        let old = try await r.attempt(.camera)
        r.p.event("input.transcript.revised",["turn":"t1","text":"不要打开摄像头"])
        r.device.release()
        old.emit(.video(r.key,true))
        XCTAssertTrue(r.share.pending.isEmpty && r.share.active.isEmpty)
        XCTAssertEqual(r.device.stops,[.camera])
        XCTAssertFalse(r.p.actions.contains("video.state"))
        XCTAssertTrue(r.p.packets.isEmpty)
    }

    @MainActor func testStopPurgesQueuedFramesAndNetworkRefusalCutsCapture() async throws {
        let r = ShareRig(); defer { r.close() }
        try await r.connect()
        let writer = SuspendedWriter()
        r.share.attach(writer) { _ in }
        r.say(1,"持续盯着我的屏幕")
        try r.call(1,"screen")
        r.ready()
        let shot = try await r.attempt(.screen)
        shot.emit(.video(r.key,true))
        XCTAssertEqual(writer.buffered,[.screen])
        XCTAssertNil(r.reply("c1"))
        let staleWrite = try XCTUnwrap(writer.written)
        r.share.stopAll()
        XCTAssertTrue(writer.buffered.isEmpty)
        XCTAssertEqual(writer.discarded,[.screen])
        r.share.toggle(.screen)
        let next = try await r.attempt(.screen,number:2)
        staleWrite()
        XCTAssertEqual(r.share.pending,[.screen])
        writer.refuse = true
        next.emit(.video(r.key,true))
        XCTAssertTrue(r.share.active.isEmpty && r.share.pending.isEmpty)
        XCTAssertEqual(r.device.stops,[.screen,.screen])
        XCTAssertTrue(writer.buffered.isEmpty)
    }
}
