import Foundation
import VideoToolbox

/// One encoder per video source. Keep only the most recent pending image so
/// a camera burst cannot queue stale frames and the final screen change survives.
final class ShareEncoder: @unchecked Sendable {
    private let spec: ShareSpec
    private let emit: @Sendable (Data, Bool) -> Void
    private let fail: @Sendable (String) -> Void
    private let lock = NSLock()
    private var pending: CVPixelBuffer?
    private var scheduled = false
    private var closed = false

    // Only the worker accesses VideoToolbox sessions or timing.
    private let worker = DispatchQueue(label: "cn.lookout.h264", qos: .userInitiated)
    private var codec: VTCompressionSession?
    private var scaler: VTPixelTransferSession?
    private var width = 0, height = 0
    private var nextFrame = DispatchTime.now()

    init(spec: ShareSpec, emit: @escaping @Sendable (Data, Bool) -> Void,
         fail: @escaping @Sendable (String) -> Void) {
        self.spec = spec
        self.emit = emit
        self.fail = fail
    }

    func encode(_ pixel: CVPixelBuffer) {
        lock.withLock {
            guard !closed else { return }
            pending = pixel
            guard !scheduled else { return }
            scheduled = true
            worker.async { [self] in schedule() }
        }
    }

    func finish() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            pending = nil
            worker.async { [self] in releaseSessions() }
        }
    }

    deinit { releaseSessions() }

    private func schedule() {
        worker.asyncAfter(deadline: nextFrame) { [self] in
            let frame = lock.withLock { () -> CVPixelBuffer? in
                defer { pending = nil }
                return pending
            }
            guard let frame else { return }
            let now = DispatchTime.now()
            nextFrame = now + .nanoseconds(1_000_000_000 / max(1, spec.fps))
            let pts = CMTime(value: Int64(now.uptimeNanoseconds), timescale: 1_000_000_000)
            autoreleasepool {
                do { try compress(frame, at: pts) }
                catch {
                    if !lock.withLock({ closed }) {
                        finish()
                        fail("画面编码失败，请关闭共享后重试。")
                    }
                }
            }
            let again = lock.withLock {
                scheduled = pending != nil
                return scheduled
            }
            if again { schedule() }
        }
    }

    private func releaseSessions() {
        if let codec { VTCompressionSessionInvalidate(codec) }
        if let scaler { VTPixelTransferSessionInvalidate(scaler) }
        codec = nil
        scaler = nil
    }

    private enum Failure: Error { case encoder, conversion }
    private func prepare(width w: Int, height h: Int) throws {
        releaseSessions()
        let input: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary
        ]
        guard VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h),
                    codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                    imageBufferAttributes: input as CFDictionary, compressedDataAllocator: nil,
                    outputCallback: nil, refcon: nil, compressionSessionOut: &codec) == noErr,
              let codec, VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler) == noErr
        else { throw Failure.encoder }
        let options: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: spec.fps,
            kVTCompressionPropertyKey_AverageBitRate: spec.bitrateKbps * 1000,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: max(1, spec.fps * spec.keyframeMS / 1000),
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: Double(spec.keyframeMS) / 1000
        ]
        guard VTSessionSetProperties(codec, propertyDictionary: options as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(codec) == noErr else { throw Failure.encoder }
        width = w
        height = h
    }

    // The output handler may run on a different thread. CompleteFrames fences
    // this write before the worker reads it, including for one-shot captures.
    private final class FrameResult: @unchecked Sendable {
        var packet: (Data, Bool)?
    }

    private func compress(_ pixel: CVPixelBuffer, at time: CMTime) throws {
        let x = CVPixelBufferGetWidth(pixel), y = CVPixelBufferGetHeight(pixel)
        let scale = min(1, Double(spec.longSide) / Double(max(1, x, y)))
        let w = max(16, Int(Double(x) * scale) & ~1)
        let h = max(16, Int(Double(y) * scale) & ~1)
        let first = codec == nil || width != w || height != h
        if first { try prepare(width: w, height: h) }
        var converted: CVPixelBuffer?
        guard let codec, let scaler, let pool = VTCompressionSessionGetPixelBufferPool(codec),
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &converted) == kCVReturnSuccess,
              let converted, VTPixelTransferSessionTransferImage(scaler, from: pixel, to: converted) == noErr
        else { throw Failure.conversion }

        let result = FrameResult()
        let force = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        let status = VTCompressionSessionEncodeFrame(codec, imageBuffer: converted,
            presentationTimeStamp: time, duration: .invalid, frameProperties: first ? force : nil,
            infoFlagsOut: nil) { code, flags, sample in
                guard code == noErr, !flags.contains(.frameDropped), let sample else { return }
                result.packet = Self.annexB(sample)
            }
        guard status == noErr,
              VTCompressionSessionCompleteFrames(codec, untilPresentationTimeStamp: .invalid) == noErr,
              let (bytes, key) = result.packet, !first || key else { throw Failure.encoder }
        if !lock.withLock({ closed }) { emit(bytes, key) }
    }

    /// VideoToolbox returns length-prefixed NAL units (AVCC). MOSS takes
    /// one Annex B access unit per frame, with parameter sets at every IDR.
    private static func annexB(_ sample: CMSampleBuffer) -> (Data, Bool)? {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var count = 0, header: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
                parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header) == noErr,
              (1...4).contains(header) else { return nil }

        let length = CMBlockBufferGetDataLength(block)
        guard length > header else { return nil }
        var avcc = Data(count: length)
        let status = avcc.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
        }
        guard status == noErr else { return nil }
        let start: [UInt8] = [0,0,0,1]
        var output = Data(capacity: length)
        var offset = 0, key = false
        while offset < length {
            guard length - offset >= Int(header) else { return nil }
            var size = 0
            for _ in 0..<header {
                size = (size << 8) | Int(avcc[offset])
                offset += 1
            }
            guard size > 0, size <= length - offset else { return nil }
            if avcc[offset] & 0x1F == 5 { key = true }
            output.append(contentsOf: start)
            output.append(avcc[offset..<(offset + size)])
            offset += size
        }
        if !key { return (output, false) }
        guard count >= 2 else { return nil }
        var prefix = Data()
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                  let pointer, size > 0 else { return nil }
            prefix.append(contentsOf: start)
            prefix.append(pointer, count: size)
        }
        return (prefix + output, true)
    }
}
