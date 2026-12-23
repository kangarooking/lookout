import simd
import XCTest
@testable import Lookout

final class PetTouchTests: XCTestCase {
    private func mesh() throws -> RooMesh {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Kangaroo.rig")
        return try RooMesh(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    func testCrossingJitterAndReentryDoNotCountAsStrokes() {
        var tracker = PetTouchTracker()
        XCTAssertFalse(tracker.sample(x: 0, y: 0, inside: false, time: 0).active)
        for i in 0...60 {
            let x = i < 20 ? 0.42 + 0.01 * Double(i) : 0.62 + (i.isMultiple(of: 2) ? -0.005 : 0.005)
            let touch = tracker.sample(x: x, y: 0.6, inside: true, time: Double(i) / 30)
            XCTAssertTrue(touch.active)
            XCTAssertEqual(touch.affection, 0)
        }
        _ = tracker.sample(x: 0.72, y: 0.6, inside: true, time: 2.1)
        _ = tracker.sample(x: 0.60, y: 0.6, inside: false, time: 2.2)
        _ = tracker.sample(x: 0.54, y: 0.6, inside: true, time: 2.3)
        XCTAssertEqual(tracker.sample(x: 0.46, y: 0.6, inside: true, time: 2.4).affection, 0)
        XCTAssertEqual(tracker.sample(x: 0.64, y: 0.6, inside: true, time: 2.95).affection, 0)
    }

    func testRubbingAcrossBothAxesAtDifferentRatesAndEasingOut() {
        for fps in [15.0, 30.0, 60.0] {
            for vertical in [false, true] {
                var tracker = PetTouchTracker()
                var touch = PetTouch()
                for frame in 0...Int(fps) {
                    let t = Double(frame) / fps
                    let displacement = 0.065 * sin(4 * .pi * t)
                    touch = tracker.sample(x: 0.61 + (vertical ? 0 : displacement),
                                           y: 0.7 + (vertical ? displacement : 0), inside: true, time: t)
                    XCTAssertTrue((0...1).contains(touch.affection))
                }
                XCTAssertEqual(touch.affection, 1, accuracy: 0.01)
                for frame in 1...Int(fps * 1.5) {
                    let previous = touch.affection
                    touch = tracker.sample(x: 0, y: 0, inside: false, time: 1 + Double(frame) / fps)
                    XCTAssertLessThanOrEqual(touch.affection, previous)
                    if touch.affection > 0 { XCTAssertTrue(touch.active) }
                }
                XCTAssertEqual(touch.affection, 0)
                XCTAssertFalse(touch.active)
            }
        }
    }

    func testHeadPointsToCursorAndGloveAndTailReactLocally() throws {
        let parts = try mesh().parts
        func joint(_ name: String, _ point: SIMD4<Float>, x: Double, y: Double) throws -> SIMD4<Float> {
            var actor = RooAnimator()
            var tracker = PetTouchTracker()
            var frame = RooFrame()
            for i in 0...13 {
                let t = Double(i) / 30
                let hover = tracker.sample(x: x, y: y, inside: true, time: t)
                frame = actor.sample(.init(time: t, mood: .idle, elapsed: t, lip: .rest, touch: hover), parts: parts)
            }
            return try XCTUnwrap(frame.matrices[name]) * point
        }
        let snout: SIMD4<Float> = [2000, 1040, 958, 1]
        let left = try joint("Head", snout, x: 0.52, y: 0.7)
        let right = try joint("Head", snout, x: 0.72, y: 0.7)
        XCTAssertGreaterThan(right.x - left.x, 90)
        let up = try joint("Head", snout, x: 0.64, y: 0.86)
        let down = try joint("Head", snout, x: 0.64, y: 0.36)
        XCTAssertGreaterThan(down.y - up.y, 75) // model y increases down the screen
        let glove: SIMD4<Float> = [2600, 1210, 250, 1]
        let bump = try joint("GloveHigh", glove, x: 0.8, y: 0.55)
        let normal = try joint("GloveHigh", glove, x: 0.67, y: 0.55)
        XCTAssertGreaterThan(simd_distance(bump, normal), 36)
        let tip: SIMD4<Float> = [-120, 2664, -430, 1]
        let wag = try joint("Tail", tip, x: 0.18, y: 0.2)
        let rest = try joint("Tail", tip, x: 0.61, y: 0.62)
        XCTAssertGreaterThan(rest.y - wag.y, 35)
    }

    func testRubbingLeavesTheSpeechClockAndFacialAttachmentsIntact() throws {
        let parts = try mesh().parts
        var tracker = PetTouchTracker()
        var actor = RooAnimator()
        let vowel = LipPose(open: 0.8, round: 0.5, wide: 0.1)
        for frame in 0...30 {
            let t = Double(frame) / 30
            let touch = tracker.sample(x: 0.6 + 0.063 * sin(4 * .pi * t), y: 0.7, inside: true, time: t)
            let pose = PetPose(time: t, mood: .speaking, elapsed: t, lip: vowel, touch: touch)
            let output = actor.sample(pose, parts: parts)
            XCTAssertEqual(output.weights.x, 0.8)
            XCTAssertEqual(output.weights.y, 0.5)
            XCTAssertEqual(output.weights.z, 0.1)
            if frame == 30 {
                XCTAssertGreaterThan(output.weights.w, 0.80)
                XCTAssertGreaterThan(output.smile, 0.30)
            }
            let head = try XCTUnwrap(output.matrices["Head"])
            for part in ["Mouth", "Chin", "LidLeft", "LidRight"] {
                XCTAssertTrue(simd_equal(head, try XCTUnwrap(output.matrices[part])))
            }
        }
    }
}
