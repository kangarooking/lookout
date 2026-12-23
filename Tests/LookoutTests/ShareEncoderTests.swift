import XCTest
import os
import VideoToolbox
@testable import Lookout

final class ShareEncoderTests: XCTestCase {
    private let spec = ShareSpec(fps: 8, bitrateKbps: 640, longSide: 320, keyframeMS: 2000)

    private func pixel(_ width: Int, _ height: Int,
                       format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
        var raw: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, attributes, &raw), kCVReturnSuccess)
        let buffer = try XCTUnwrap(raw)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        if CVPixelBufferIsPlanar(buffer) {
            for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
                let n = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
                memset(CVPixelBufferGetBaseAddressOfPlane(buffer, plane), plane == 0 ? 180 : 128, n)
            }
        } else {
            let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for row in 0..<height {
                memset(data.advanced(by: stride * row), Int32(row % 256), stride)
            }
        }
        return buffer
    }

    private static func units(_ data: Data) -> [[UInt8]] {
        var units = [[UInt8]]()
        let bytes = Array(data)
        var index = 0
        while index < bytes.count {
            if index + 4 <= bytes.count, bytes[index..<(index + 4)].elementsEqual([0, 0, 0, 1]) {
                units.append([])
                index += 4
            } else {
                guard !units.isEmpty else { return [] }
                units[units.count - 1].append(bytes[index])
                index += 1
            }
        }
        return units
    }

    private static func assertIDR(_ data: Data, width: Int32, height: Int32) throws {
        let nals = units(data)
        let kinds = nals.compactMap { $0.first.map { $0 & 31 } }
        XCTAssertEqual(Array(kinds.prefix(2)), [7, 8])
        XCTAssertTrue(kinds.contains(5))
        guard nals.count >= 3 else { return XCTFail("Missing H.264 parameter sets or IDR") }
        var description: CMFormatDescription?
        let status = nals[0].withUnsafeBufferPointer { sps in
            nals[1].withUnsafeBufferPointer { pps in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil,
                    parameterSetCount: 2, parameterSetPointers: [sps.baseAddress!, pps.baseAddress!],
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description)
            }
        }
        XCTAssertEqual(status, noErr)
        let dims = CMVideoFormatDescriptionGetDimensions(try XCTUnwrap(description))
        XCTAssertEqual(dims.width, width)
        XCTAssertEqual(dims.height, height)
    }

    func testSingleScreenshotImmediatelyProducesAnIndependentFrame() throws {
        let got = expectation(description: "Single frame, no second input or finish")
        let encoder = ShareEncoder(spec: spec, emit: { data, key in
            XCTAssertTrue(key)
            do { try Self.assertIDR(data, width: 320, height: 180) }
            catch { XCTFail("Invalid snapshot: \(error)") }
            got.fulfill()
        }, fail: { XCTFail($0) })
        encoder.encode(try pixel(641, 361))
        wait(for: [got], timeout: 5)
        encoder.finish()
    }

    func testCameraInputAndOrientationChangeGetNewParameterSets() throws {
        let got = expectation(description: "Video and reset")
        got.expectedFulfillmentCount = 2
        let first = expectation(description: "First landscape frame")
        let state = OSAllocatedUnfairLock(initialState: true)
        let encoder = ShareEncoder(spec: spec, emit: { data, key in
            XCTAssertTrue(key)
            let landscape = state.withLock { value in
                defer { value = false }
                return value
            }
            do { try Self.assertIDR(data, width: landscape ? 320 : 180, height: landscape ? 180 : 320) }
            catch { XCTFail("Invalid camera frame: \(error)") }
            if landscape { first.fulfill() }
            got.fulfill()
        }, fail: { XCTFail($0) })
        encoder.encode(try pixel(640, 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange))
        wait(for: [first], timeout: 5)
        encoder.encode(try pixel(360, 640, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        wait(for: [got], timeout: 5)
        encoder.finish()
    }

    func testFinishCancelsQueuedAndFutureFrames() throws {
        let got = expectation(description: "No frames after stop")
        got.isInverted = true
        let started = expectation(description: "First frame")
        let first = OSAllocatedUnfairLock(initialState: true)
        let encoder = ShareEncoder(spec: spec, emit: { _, _ in
            let initial = first.withLock { value in
                defer { value = false }
                return value
            }
            if initial { started.fulfill() } else { got.fulfill() }
        }, fail: { XCTFail($0) })
        let frame = try pixel(320, 180)
        encoder.encode(frame)
        wait(for: [started], timeout: 5)
        encoder.encode(frame)
        encoder.finish()
        encoder.finish()
        encoder.encode(frame)
        wait(for: [got], timeout: 0.2)
    }
}
