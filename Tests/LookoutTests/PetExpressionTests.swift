import simd
import XCTest
@testable import Lookout

final class PetExpressionTests: XCTestCase {
    @MainActor func testReactionWaitsForAudioAndDoesNotSwitchToAnUnheardQueuedReport() async throws {
        let p = MossProbe(), voice = await p.openVoice()
        defer { voice.stop() }
        voice.speak("任务完成。", priority:true, petMood:.success)
        p.reply("response.created", ["client_event_id":p.currentID])
        p.chunk("a")
        p.reply("response.audio.done")
        XCTAssertNil(voice.petReportMood)
        p.position = (3_000, 48_000)
        XCTAssertEqual(voice.petReportMood,.success)
        voice.speak("另一个任务失败了。", priority:true, petMood:.failure)
        XCTAssertEqual(voice.petReportMood,.success)
        p.position = nil
        XCTAssertNil(voice.petReportMood)
        p.position = (15_000, 48_000)
        XCTAssertEqual(voice.petReportMood,.success)
        p.reply("response.interrupted")
        XCTAssertNil(voice.petReportMood)
        try XCTUnwrap(p.finishes.first)()
        XCTAssertNil(voice.petReportMood)
    }

    private func mesh() throws -> [RooPart] {
        let url = URL(fileURLWithPath:#filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Kangaroo.rig")
        return try RooMesh(data:Data(contentsOf:url, options:.mappedIfSafe)).parts
    }

    private let vowel = LipPose(open:0.71, round:0.24, wide:0.13)

    private func frame(_ parts: [RooPart], _ expression: PetExpression, at end: Int = 18) -> RooFrame {
        var actor = RooAnimator()
        var frame = RooFrame()
        for i in 0...end {
            let t = Double(i) / 30
            frame = actor.sample(.init(time:t, mood:.speaking, elapsed:t, lip:vowel,
                                       expression:expression), parts:parts)
        }
        return frame
    }

    func testEmotionStrengthPersonalityAndAudibleQuestionChangeExpressionButNotVowels() throws {
        let parts = try mesh()
        func sample(_ emotion:VoiceEmotion, _ level:Double = 1,
                    _ personality:VoicePersonality = .professional, _ phrase:String? = nil) -> RooFrame {
            frame(parts, .init(personality:personality, emotion:emotion, intensity:level, phrase:phrase))
        }
        let cheerful = sample(.cheerful)
        let sad = sample(.sad)
        let excited = sample(.excited)
        XCTAssertGreaterThan(cheerful.smile, 0.72)
        XCTAssertLessThan(sad.smile, -0.45)
        XCTAssertGreaterThan(sample(.serious).smile, sad.smile)
        XCTAssertGreaterThan(excited.smile, sample(.excited,0.4).smile)
        XCTAssertEqual(sample(.excited,0).smile, sample(.sad,0).smile)
        XCTAssertTrue(sample(.calm,.nan).smile.isFinite)
        XCTAssertGreaterThan(sample(.adaptive,1,.playful).smile, sample(.adaptive,1,.cool).smile)
        let question = sample(.adaptive,1,.witty,"你好？")
        let statement = sample(.adaptive,1,.witty,"你好。")
        XCTAssertFalse(simd_equal(try XCTUnwrap(question.matrices["Head"]),
                                  try XCTUnwrap(statement.matrices["Head"])))
        for result in [cheerful,sad,excited,question,statement] {
            XCTAssertEqual(result.weights.x, Float(vowel.open))
            XCTAssertEqual(result.weights.y, Float(vowel.round))
            XCTAssertEqual(result.weights.z, Float(vowel.wide))
        }
    }

    func testSpokenTaskOutcomesOverrideContradictoryTonesAndInterruptionClosesMouth() throws {
        let parts = try mesh()
        let failure = PetExpression(personality:.playful, emotion:.excited, intensity:1, report:.failure)
        let success = PetExpression(personality:.cool, emotion:.sad, intensity:1, report:.success)
        let approval = PetExpression(personality:.custom, emotion:.adaptive, intensity:1, report:.question)
        let failed = frame(parts, failure)
        let done = frame(parts, success)
        let ask = frame(parts, approval)
        XCTAssertLessThan(failed.smile, -0.4)
        XCTAssertGreaterThan(done.smile, 0.85)
        XCTAssertFalse(simd_equal(try XCTUnwrap(ask.matrices["Head"]),
                                  try XCTUnwrap(done.matrices["Head"])))
        for expression in [failure,success,approval] {
            var actor = RooAnimator()
            for i in 0...60 {
                let paused = i == 21 || i == 30
                let pose = PetPose(time:Double(i)/30, mood:paused ? .listening : .speaking,
                                   elapsed:Double(i)/30, lip:vowel, dock:1, expression:expression)
                let render = actor.sample(pose, parts:parts)
                XCTAssertEqual(render.weights.x,paused ? 0 : Float(vowel.open))
                XCTAssertEqual(render.weights.y,paused ? 0 : Float(vowel.round))
                XCTAssertEqual(render.weights.z,paused ? 0 : Float(vowel.wide))
                XCTAssertTrue(simd_equal(try XCTUnwrap(render.matrices["Mouth"]),
                                         try XCTUnwrap(render.matrices["Head"])))
            }
        }
    }

    func testFirstGloveActionSettlesIntoWork() throws {
        let parts = try mesh()
        let start = PetExpression(personality:.gentle, emotion:.calm, intensity:0.7, report:.working)
        let glove = SIMD4<Float>(2600,1210,250,1)
        let first = try XCTUnwrap(frame(parts,start).matrices["GloveHigh"]) * glove
        let steady = try XCTUnwrap(frame(parts,start,at:84).matrices["GloveHigh"]) * glove
        XCTAssertGreaterThan(simd_distance(first,steady), 150)
    }

    func testDrowsinessNeedsQuietAndNeverCompetesWithInteractionOrSpeech() throws {
        var clock = PetRestClock()
        XCTAssertNil(clock.yawn(at:1,mood:.idle,busy:false))
        XCTAssertNil(clock.yawn(at:60.9,mood:.idle,busy:false))
        let phase = try XCTUnwrap(clock.yawn(at:63,mood:.idle,busy:false))
        XCTAssertEqual(phase,2)
        var expression = PetExpression()
        expression.yawnTime = phase
        var actor = RooAnimator()
        var result = RooFrame()
        let parts = try mesh()
        for i in 0...15 {
            result = actor.sample(.init(time:Double(i)/30,mood:.idle,elapsed:62,lip:.rest,
                                        expression:expression),parts:parts)
        }
        XCTAssertGreaterThan(result.weights.x,0.8)
        XCTAssertGreaterThan(result.weights.w,0.87)
        var contact = PetTouch()
        contact.active = true
        let woke = actor.sample(.init(time:0.53,mood:.idle,elapsed:62,lip:.rest,touch:contact,
                                      expression:expression),parts:parts)
        XCTAssertEqual(woke.weights.x,0)
        let spoke = actor.sample(.init(time:0.57,mood:.speaking,elapsed:0,lip:vowel,
                                       expression:expression),parts:parts)
        XCTAssertEqual(spoke.weights.x,Float(vowel.open))
        XCTAssertNil(clock.yawn(at:64,mood:.ready,busy:true))
        XCTAssertNil(clock.yawn(at:65,mood:.ready,busy:false))
        XCTAssertNil(clock.yawn(at:114,mood:.working,busy:false))
        XCTAssertNil(clock.yawn(at:130,mood:.ready,busy:false))
        XCTAssertNotNil(clock.yawn(at:192,mood:.ready,busy:false))
        XCTAssertNil(clock.yawn(at:193,mood:.listening,busy:false))
        XCTAssertNil(clock.yawn(at:194,mood:.ready,busy:false))
    }
}
