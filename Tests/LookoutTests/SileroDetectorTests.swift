import Foundation
import XCTest
@testable import Lookout

final class SileroDetectorTests: XCTestCase {
    private func weights() throws -> Data {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("Resources/Silero16k.bin"))
    }

    func testSequenceMatchesONNXRuntimeAndReset() throws {
        let detector = try XCTUnwrap(SileroDetector(weights: try weights()))
        // Golden values from silero_vad_16k_op15.onnx in ONNX Runtime, with
        // a silent first frame followed by a synthetic three-harmonic sweep.
        // Each call advances both the LSTM and the 64-sample input context.
        let expected: [Float] = [
            0.00166982, 0.66325271, 0.74215424, 0.44913515, 0.18207079, 0.11397159,
            0.08364519, 0.06696293, 0.06739780, 0.05799404, 0.04618546, 0.04041559
        ]
        for _ in 0..<2 {
            for (frame, reference) in expected.enumerated() {
                let samples: [Float] = (0..<512).map { (i: Int) -> Float in
                    if frame == 0 { return 0 }
                    let t = Double(frame * 512 + i) / 16_000
                    let a: Double = 2 * Double.pi * (170 * t + 75 * t * t)
                    let pair: Double = 0.08 * sin(a) + 0.2 * sin(3 * a)
                    return Float(pair + 0.03 * sin(8 * a))
                }
                XCTAssertEqual(detector.score(samples), reference, accuracy: 0.00005, "frame \(frame)")
            }
            detector.reset()
        }
    }

    func testRejectsBadModelAndFrames() throws {
        var data = try weights()
        XCTAssertNil(SileroDetector(weights: data.dropLast()))
        let detector = try XCTUnwrap(SileroDetector(weights: data))
        data[data.count / 2] ^= 1
        XCTAssertNil(SileroDetector(weights: data))
        XCTAssertEqual(detector.score([0]), 0)
        XCTAssertEqual(detector.score(Array(repeating: .nan, count: 512)), 0)
        XCTAssertEqual(detector.score(Array(repeating: 0, count: 512)), 0.00166982, accuracy: 0.00001)
    }
}
