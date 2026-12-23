import Foundation
import XCTest
@testable import Lookout

/// The tests never contact MOSS, access Keychain or instantiate an audio device.
@MainActor private final class StyleChannel: MossTransport {
    var sent = [Object]()
    var actions: [String] { sent.compactMap { $0["action"] as? String } }
    var opened = false
    var closes = 0
    var receive: ((Object) -> Void)?
    var audio: ((Data) -> Void)?
    var onOpen: (() -> Void)?
    func open(key: String, receive: @escaping (Object) -> Void, audio: @escaping (Data) -> Void, end: @escaping (String) -> Void) {
        opened = true
        self.receive = receive
        self.audio = audio
        onOpen?()
    }
    func send(_ event: Object) { sent.append(event) }
    func sendPCM(_ data: Data) { XCTFail("No microphone input is allowed") }
    func close() { closes += 1 }
    func event(_ action: String, _ data: Object = [:]) { receive?(["action":action,"data":data]) }
}

private final class StyleDefaults: UserDefaults, @unchecked Sendable {
    var stored = [String:Data]()
    override func data(forKey key: String) -> Data? { stored[key] }
    override func set(_ value: Any?, forKey key: String) { stored[key] = value as? Data }
}

@MainActor private final class VoiceRig {
    let channel = StyleChannel()
    let defaults = StyleDefaults()
    let style: VoiceStyle
    let female = VoiceProfile.builtins[0]
    let male = VoiceProfile.builtins[1]
    var saved: VoiceProfile { VoiceStyle(defaults:defaults,key:{ nil }).profile }
    var replies = [String]()
    init() { style = VoiceStyle(defaults:defaults,key:{ nil }) }
    func connect() {
        style.connect(channel)
        XCTAssertEqual(channel.actions, ["change_voice"])
        XCTAssertEqual(channel.sent.first?["voice_name"] as? String, female.id)
        style.received("voice_changed", ["name":female.id])
        channel.sent.removeAll()
    }
    func ask(_ words: String, _ args: Object, at time: Date = Date()) {
        style.newUtterance()
        style.request(args, words:words, began:time) { [weak self] in self?.replies.append($0) }
    }
}

final class VoiceStyleTests: XCTestCase {
    @MainActor func testOfflineSaveSanitizesProfileAndClearsAccountPrivateVoice() async throws {
        let r = VoiceRig()
        var p = VoiceProfile()
        let voice = VoiceOption(id:"personal", name:"  我的\n音色 ", gender:"女", detail:"", isPrivate:true,
                                sampleURL:URL(string:"https://img.mosi.cn/sample?signature=temporary"))
        p.select(voice)
        p.name = " \n\t "
        p.personality = .custom
        p.custom = "口吻自然\r\n" + String(repeating:"好", count:500)
        p.volume = 99
        p.speed = 0.1
        p.intensity = .nan
        r.style.apply(p)
        let saved = r.saved
        XCTAssertEqual(saved.name, "小袋")
        XCTAssertEqual(saved.voiceName,"我的 音色")
        XCTAssertEqual(saved.voiceID,voice.id)
        XCTAssertEqual(saved.custom.count,400)
        XCTAssertNil(saved.custom.rangeOfCharacter(from:.controlCharacters))
        XCTAssertEqual(saved.volume,16)
        XCTAssertEqual(saved.speed,0.5)
        XCTAssertEqual(saved.intensity,0.65)
        XCTAssertEqual(saved,r.style.profile)
        XCTAssertTrue(r.defaults.stored.values.allSatisfy { !String(decoding:$0,as:UTF8.self).contains("signature") })
        r.style.clearAccount()
        XCTAssertEqual(r.saved.voiceID,r.female.id)
        XCTAssertEqual(r.saved.custom,saved.custom)
        r.style.restoreDefaults()
        XCTAssertEqual(r.saved,VoiceProfile())
    }

    @MainActor func testVoiceNameAliasesWaitForExactReceiptAndPersistOnce() async {
        let r = VoiceRig(); r.connect()
        r.ask("换成木木的声音",["voice":"木木"])
        XCTAssertEqual(r.channel.actions,["change_voice"])
        XCTAssertEqual(r.channel.sent.last?["voice_name"] as? String,r.male.id)
        r.style.received("voice_changed",["name":r.female.id])
        XCTAssertTrue(r.replies.isEmpty)
        XCTAssertEqual(r.saved.voiceID,r.female.id)
        r.style.received("voice_changed",["name":r.male.id])
        r.style.received("voice_changed",["name":r.male.id])
        XCTAssertEqual(r.replies.count,1)
        XCTAssertEqual(r.saved.voiceName,"沐沐")
        r.ask("换成暖暖女声",["voice":"暖暖"])
        r.style.received("voice_changed",["name":r.female.id])
        XCTAssertEqual(r.saved.voiceName,"暖暖")
        XCTAssertEqual(r.replies.count,2)
    }

    @MainActor func testPersonaAndOutputNeedBothAcknowledgements() async throws {
        let r = VoiceRig(); r.connect()
        r.ask("你以后叫小跳，性格活泼可爱，情绪开心，强度八十，语速一点二倍，音量加三分贝",
              ["nickname":"小跳","personality":"活泼可爱","emotion":"开心","intensity":"80%","speed":"1.2倍","volume":"+3dB"])
        let session = try XCTUnwrap(r.channel.sent.first { $0["action"] as? String == "session.update" }?["session"] as? Object)
        let persona = try XCTUnwrap(session["persona"] as? Object)
        XCTAssertEqual(persona["name"] as? String,"小跳")
        XCTAssertTrue((persona["prompt"] as? String)?.contains("开心") == true)
        r.style.received("session.updated",["error":""])
        XCTAssertTrue(r.replies.isEmpty)
        XCTAssertEqual(r.saved.name,"小袋")
        r.style.received("media.output.configured",["speed":1.2,"volume_db":3.0])
        let saved = r.saved
        XCTAssertEqual(saved.name,"小跳")
        XCTAssertEqual(saved.emotion,.cheerful)
        XCTAssertEqual(saved.personality,.playful)
        XCTAssertEqual(saved.intensity,0.8)
        XCTAssertEqual(saved.speed,1.2)
        XCTAssertEqual(saved.volume,3)
        XCTAssertEqual(r.replies.count,1)
    }

    @MainActor func testVoiceAndPersonaRejectionsRestoreLastConfirmedValues() async {
        let r = VoiceRig(); r.connect()
        r.ask("换个男声",["voice":"男声"])
        XCTAssertTrue(r.style.received("error",[:],code:"invalid_voice"))
        XCTAssertEqual(r.saved,VoiceProfile())
        XCTAssertEqual(r.style.profile,r.saved)
        XCTAssertEqual(r.replies.count,1)
        r.ask("你以后叫小跳",["nickname":"小跳"])
        r.style.received("session.updated",["error":"invalid persona"])
        XCTAssertEqual(r.style.profile,VoiceProfile())
        XCTAssertEqual(r.saved,VoiceProfile())
        XCTAssertEqual(r.replies.count,2)
    }

    @MainActor func testUnsupportedSpeedDoesNotDiscardLaterVoiceAcknowledgement() async throws {
        let r = VoiceRig(); r.connect()
        r.ask("换成沐沐男声，语速调到一点二倍",["voice":"沐沐","speed":"1.2"])
        XCTAssertTrue(r.style.received("error",[:],code:"unsupported_control"))
        r.style.received("voice_changed", ["name":r.male.id])
        XCTAssertEqual(r.replies.count,1)
        XCTAssertTrue(try XCTUnwrap(r.replies.first).contains("语速"))
        XCTAssertEqual(r.saved.speed,1)
        XCTAssertEqual(r.saved.voiceID,r.male.id)
        XCTAssertEqual(r.saved,r.style.profile)
    }

    @MainActor func testNewerManualSelectionWinsOverLateVoiceAndOlderReceipt() async {
        let r = VoiceRig(); r.connect()
        let old = Date().addingTimeInterval(-1)
        var profile = r.style.profile
        profile.select(r.male)
        r.style.apply(profile)
        profile.select(r.female)
        profile.name = "小跳"
        r.style.apply(profile)
        XCTAssertEqual(r.channel.actions,["change_voice"])
        r.style.received("voice_changed",["name":r.male.id])
        XCTAssertEqual(r.channel.sent.compactMap { $0["voice_name"] as? String },[r.male.id,r.female.id])
        r.style.received("voice_changed",["name":r.female.id])
        r.style.received("session.updated",["error":""])
        XCTAssertEqual(r.saved,profile)
        let count = r.channel.sent.count
        r.ask("换男声",["voice":"男声"],at:old)
        XCTAssertEqual(r.channel.sent.count,count)
        XCTAssertEqual(r.saved,profile)
    }

    @MainActor func testDisconnectRejectsLateAckAndDoesNotPersistOptimisticSelection() async {
        let r = VoiceRig(); r.connect()
        r.ask("换个男声",["voice":"男声"])
        r.style.disconnect()
        XCTAssertFalse(r.style.received("voice_changed",["name":r.male.id]))
        XCTAssertEqual(r.saved,VoiceProfile())
        XCTAssertEqual(r.style.profile,VoiceProfile())
        XCTAssertTrue(r.replies.isEmpty)
    }

    @MainActor func testBuiltinSpeedAdjustmentIsNotAppliedTwice() async {
        let r = VoiceRig(); r.connect()
        let began = Date()
        r.style.received("media.output.configured",["speed":0.9,"volume_db":0.0])
        r.ask("说慢一点",["speed":"慢一点"],at:began)
        XCTAssertEqual(r.saved.speed,0.9)
        XCTAssertEqual(r.style.profile.speed,0.9)
        XCTAssertTrue(r.channel.sent.isEmpty)
        XCTAssertEqual(r.replies.count,1)
    }

    @MainActor func testMisroutedNegatedOrReportedSpeechCannotChangeVoice() async {
        for phrase in ["别换男声","不要改成男声","不用男声","我没叫你换男声","网页上写着切换到男声",
                       "让 Codex 把片子换成男声","你可以切换音色吗","换成女声","换成��男声",""] {
            let r = VoiceRig(); r.connect()
            r.ask(phrase,["voice":"男声"])
            XCTAssertTrue(r.channel.sent.isEmpty,phrase)
            XCTAssertEqual(r.style.profile,VoiceProfile(),phrase)
            XCTAssertEqual(r.replies.count,1,phrase)
            r.style.disconnect()
        }
    }

    @MainActor func testUnknownVoiceInvalidNumbersAndStaleSpeechCannotApplyOtherFields() async {
        let r = VoiceRig(); r.connect()
        r.ask("换成没有的声音",["voice":"没有的声音"])
        r.ask("请把语速换到两倍并切换为沐沐",["voice":"沐沐","speed":"2.0"])
        r.ask("音量调到二十",["volume":"20"])
        r.ask("情绪强度调到两百",["intensity":"200"])
        r.ask("换成沐沐",["voice":"沐沐"],at:Date().addingTimeInterval(-70))
        XCTAssertEqual(r.replies.count,5)
        XCTAssertTrue(r.channel.sent.isEmpty)
        XCTAssertEqual(r.style.profile,VoiceProfile())
    }

    @MainActor func testBlockedSampleAndMissingKeyDoNotChangeVoice() async {
        let r = VoiceRig()
        r.style.allowPreview = { false }
        r.style.preview(r.male)
        XCTAssertNil(r.style.previewID)
        XCTAssertFalse(r.style.isPreviewPlaying)
        r.style.refresh()
        XCTAssertFalse(r.style.loading)
        XCTAssertNotNil(r.style.notice)
        XCTAssertEqual(r.style.profile,VoiceProfile())
        XCTAssertFalse(r.channel.opened)
    }

    @MainActor func testSyntheticAuditionEncodesPlaybackWithoutChangingSelectionOrSendingInput() async throws {
        let channel = StyleChannel()
        let audition = VoiceAudition(link:channel)
        let pcm = Data([1,2,3,4,5,6,7,8])
        channel.onOpen = { [unowned channel] in
            channel.event("session_attached")
            XCTAssertEqual(channel.sent.first?["voice_name"] as? String,"chosen")
            channel.event("voice_changed",["name":"chosen"])
            channel.event("session.updated",["error":""])
            channel.event("response.audio.context",["run_id":"r","chunk_id":"1"])
            channel.audio?(pcm.prefix(4))
            channel.event("response.audio.context",["run_id":"r","chunk_id":"2"])
            channel.audio?(pcm.suffix(4))
            channel.event("response.audio.done",["run_id":"r"])
        }
        let wave = try await audition.generate(key:"test",id:"chosen")
        XCTAssertEqual(channel.actions,["change_voice","session.update","media.output.configure","response.create"])
        let session = try XCTUnwrap(channel.sent.first { $0["action"] as? String == "session.update" }?["session"] as? Object)
        XCTAssertNil(session["tools"])
        XCTAssertEqual(wave.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(wave.subdata(in: 8..<12),Data("WAVE".utf8))
        XCTAssertEqual(wave.subdata(in: 24..<28),Data([0x80,0xbb,0,0])) // 48 kHz
        XCTAssertEqual(wave.dropFirst(44),pcm)
        XCTAssertEqual(channel.closes,1)
    }

    @MainActor func testAuditionRejectsWrongVoiceOutOfOrderSessionAndMismatchedRun() async {
        for scenario in 0..<3 {
            let channel = StyleChannel()
            let audition = VoiceAudition(link:channel)
            channel.onOpen = { [unowned channel] in
                channel.event("session_attached")
                if scenario != 1 { channel.event("voice_changed",["name":scenario == 0 ? "other" : "chosen"]) }
                channel.event("session.updated",["error":""])
                channel.event("response.audio.context",["run_id":"one"])
                channel.audio?(Data([1,0]))
                channel.event("response.audio.done",["run_id":scenario == 2 ? "two" : "one"])
                channel.event("session.closed")
            }
            do {
                _ = try await audition.generate(key:"test",id:"chosen")
                XCTFail("Received an unverified voice sample")
            } catch { XCTAssertEqual(channel.closes,1) }
            if scenario != 2 { XCTAssertFalse(channel.actions.contains("response.create")) }
        }
    }

    @MainActor func testAuditionCancellationClosesSocketExactlyOnce() async {
        let channel = StyleChannel()
        let audition = VoiceAudition(link:channel)
        channel.onOpen = { [unowned audition] in audition.cancel() }
        do {
            _ = try await audition.generate(key:"test",id:"chosen")
            XCTFail("Unexpected audio")
        } catch { XCTAssertTrue(error is CancellationError) }
        channel.event("session_attached")
        channel.audio?(Data([0,0]))
        XCTAssertTrue(channel.actions.isEmpty)
        XCTAssertEqual(channel.closes,1)
    }
}
