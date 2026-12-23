import Accelerate
import CryptoKit
import Foundation

/// Fixed-shape, single-stream inference for the 16 kHz Silero VAD 6.2.0
/// network. Feed consecutive 512-sample (32 ms) frames on one serial queue.
/// The model tracks speech probability, not speaker identity or intent.
final class SileroDetector {
    // Layout and convolution kernel order are defined in Tools/ExportSilero.py.
    private static let digest = "a9e7169a40a57022743afe08fc1bbc35eabefe3fa4d1399b37365762ad61e986"
    private static let layers = [
        (channels: 129, filters: 128, frames: 4, stride: 1),
        (channels: 128, filters: 64,  frames: 2, stride: 2),
        (channels: 64,  filters: 64,  frames: 1, stride: 2),
        (channels: 64,  filters: 128, frames: 1, stride: 1)
    ]
    private let parameters: [Float]
    private var signal = [Float](repeating: 0, count: 64 + 512 + 64)
    private var spectrum = [Float](repeating: 0, count: 258)
    private var features = [Float](repeating: 0, count: 6 * 129)
    private var scratch = [Float](repeating: 0, count: 6 * 129)
    private var hidden = [Float](repeating: 0, count: 128)
    private var cell = [Float](repeating: 0, count: 128)
    private var gates = [Float](repeating: 0, count: 512)

    init?(weights: Data) {
        // Validate both the shape and exact version before using fixed offsets.
        guard weights.count == 8 + 309_121 * 4,
              SHA256.hash(data: weights).map({ String(format: "%02x", $0) }).joined() == Self.digest
        else { return nil }
        var values = [Float](repeating: 0, count: 309_121)
        _ = values.withUnsafeMutableBytes { weights.dropFirst(8).copyBytes(to: $0) }
        parameters = values
    }

    func reset() {
        for i in 0..<64 { signal[i] = 0 }
        for i in 0..<128 { hidden[i] = 0; cell[i] = 0 }
    }

    private static func multiply(_ matrix: UnsafePointer<Float>, rows: Int, columns: Int,
                                 _ input: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>,
                                 accumulate: Bool = false) {
        cblas_sgemv(CblasRowMajor, CblasNoTrans, Int32(rows), Int32(columns), 1,
                    matrix, Int32(columns), input, 1, accumulate ? 1 : 0, output, 1)
    }

    private static func sigmoid(_ x: Float) -> Float { 1 / (1 + expf(-x)) }

    func score(_ samples: [Float]) -> Float {
        guard samples.count == 512, samples.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else {
            reset()
            return 0
        }
        // Left context from the preceding block, then right reflection padding.
        for i in 0..<512 { signal[64 + i] = samples[i] }
        for i in 0..<64 { signal[576 + i] = samples[510 - i] }
        return parameters.withUnsafeBufferPointer { buffer in
            var cursor = buffer.baseAddress!
            func take(_ count: Int) -> UnsafePointer<Float> {
                defer { cursor += count }
                return cursor
            }
            let basis = take(258 * 256)
            for i in 0..<129 { features[i] = 0; features[5 * 129 + i] = 0 }
            signal.withUnsafeBufferPointer { input in
                for t in 0..<4 {
                    Self.multiply(basis, rows: 258, columns: 256,
                                  input.baseAddress! + t * 128, into: &spectrum)
                    for i in 0..<129 {
                        let re = spectrum[i], im = spectrum[129 + i]
                        features[(t + 1) * 129 + i] = (re * re + im * im).squareRoot()
                    }
                }
            }
            for i in 0..<64 { signal[i] = samples[448 + i] }

            // Time-major features allow each 3-tap convolution to operate on
            // one contiguous vector, including one zero frame on either side.
            for layer in Self.layers {
                let width = layer.channels * 3, count = layer.filters
                let matrix = take(count * width), bias = take(count)
                features.withUnsafeBufferPointer { x in
                    scratch.withUnsafeMutableBufferPointer { y in
                        for i in 0..<count {
                            y[i] = 0
                            y[(layer.frames + 1) * count + i] = 0
                        }
                        for t in 0..<layer.frames {
                            let frame = x.baseAddress! + t * layer.stride * layer.channels
                            let output = y.baseAddress! + (t + 1) * count
                            Self.multiply(matrix, rows: count, columns: width, frame, into: output)
                            for i in 0..<count { output[i] = max(0, output[i] + bias[i]) }
                        }
                    }
                }
                swap(&features, &scratch)
            }

            // LSTMCell. Its recurrent input uses the signed hidden state,
            // while the scalar classifier sees the rectified hidden state.
            features.withUnsafeBufferPointer {
                Self.multiply(take(512 * 128), rows: 512, columns: 128,
                              $0.baseAddress! + 128, into: &gates)
            }
            Self.multiply(take(512 * 128), rows: 512, columns: 128,
                          hidden, into: &gates, accumulate: true)
            let bias = take(512), classifier = take(128)
            var logit = take(1).pointee
            for i in 0..<128 {
                let input = Self.sigmoid(gates[i] + bias[i])
                let forget = Self.sigmoid(gates[128 + i] + bias[128 + i])
                let update = tanhf(gates[256 + i] + bias[256 + i])
                let output = Self.sigmoid(gates[384 + i] + bias[384 + i])
                cell[i] = forget * cell[i] + input * update
                hidden[i] = output * tanhf(cell[i])
                logit += classifier[i] * max(0, hidden[i])
            }
            assert(cursor == buffer.baseAddress! + buffer.count)
            return Self.sigmoid(logit)
        }
    }
}
