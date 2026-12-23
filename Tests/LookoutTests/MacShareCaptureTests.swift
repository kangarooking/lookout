import XCTest
import AVFoundation
import ImageIO
import ScreenCaptureKit
@testable import Lookout

// No screen, camera, microphone, or system audio permissions required.
final class MacShareCaptureTests: XCTestCase {
    @MainActor func testDisplayAndAudioConfigurationsAreSeparate() async {
        let spec = ShareSpec(fps:5,bitrateKbps:960,longSide:960,keyframeMS:1000)
        for source in [ShareSource.screen, .snapshot] {
            let display = MacShareCapture.configuration(source,width:1512,height:982,spec:spec)
            XCTAssertFalse(display.capturesAudio)
            if #available(macOS 15.0, *) { XCTAssertFalse(display.captureMicrophone) }
            XCTAssertEqual(display.width,960)
            XCTAssertEqual(display.height,622)
            XCTAssertEqual(display.minimumFrameInterval.seconds,0.2,accuracy:0.001)
        }
        let sound = MacShareCapture.configuration(.systemAudio,width:1512,height:982,spec:spec)
        XCTAssertTrue(sound.capturesAudio)
        if #available(macOS 15.0, *) { XCTAssertFalse(sound.captureMicrophone) }
        XCTAssertTrue(sound.excludesCurrentProcessAudio)
        XCTAssertEqual(sound.channelCount,1)
        XCTAssertEqual(sound.sampleRate,48_000)
    }

    func testSyntheticSnapshotJPEGRoundTripPreservesDimensionsAndColor() throws {
        let colorSpace = try XCTUnwrap(CGColorSpace(name:CGColorSpace.sRGB))
        let rgba = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let canvas = try XCTUnwrap(CGContext(data:nil,width:96,height:64,bitsPerComponent:8,
                                             bytesPerRow:96*4,space:colorSpace,bitmapInfo:rgba))
        canvas.setFillColor(red:1,green:0,blue:0,alpha:1)
        canvas.fill(CGRect(x:0,y:0,width:96,height:64))
        let jpeg = try MacShareCapture.snapshotJPEG(XCTUnwrap(canvas.makeImage()))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData,nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        XCTAssertEqual(CGImageSourceGetCount(source),1)
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source,0,nil))
        XCTAssertEqual(decoded.width,96)
        XCTAssertEqual(decoded.height,64)
        let sample = try XCTUnwrap(CGContext(data:nil,width:1,height:1,bitsPerComponent:8,
                                             bytesPerRow:4,space:colorSpace,bitmapInfo:rgba))
        sample.draw(decoded,in:CGRect(x:0,y:0,width:1,height:1))
        let pixel = try XCTUnwrap(sample.data).assumingMemoryBound(to:UInt8.self)
        XCTAssertGreaterThan(pixel[0],240)
        XCTAssertLessThan(pixel[1],15)
        XCTAssertLessThan(pixel[2],15)
    }

    func testSyntheticSystemAudioPacketsKeepPartialBuffersAndResampleTo20ms() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate:48_000,channels:1))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:480))
        input.frameLength = 480
        let pcm = try XCTUnwrap(input.floatChannelData?[0])
        for i in 0..<480 { pcm[i] = Float(sin(Double(i) * .pi / 24) * 0.3) }
        let timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:48000),
                                        presentationTimeStamp:.zero,decodeTimeStamp:.invalid)
        let sample = try CMSampleBuffer(dataBuffer:nil,formatDescription:format.formatDescription,
                                        numSamples:480,sampleTimings:[timing],sampleSizes:[4])
        try sample.setDataBuffer(fromAudioBufferList:input.audioBufferList)
        var audio = SystemSoundPackets()
        XCTAssertTrue(try audio.convert(sample).isEmpty)
        var received = [Data]()
        for _ in 1..<21 { received += try audio.convert(sample) }
        XCTAssertEqual(received.count,10)
        XCTAssertTrue(received.allSatisfy { $0.count == 640 && $0.contains(where: { $0 != 0 }) })
    }
}
