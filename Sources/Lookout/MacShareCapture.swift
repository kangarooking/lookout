import AVFoundation
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

private struct CaptureFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Each start has a unique lifetime. A permission dialog, driver, or encoder
// may finish after a stop and even after a new start of the same source.
@MainActor final class MacShareCapture: ShareCapture {
    private final class Run {
        var stopHardware: (() -> Void)?
        var encoder: ShareEncoder?
        func close() {
            stopHardware?()
            stopHardware = nil
            encoder?.finish()
            encoder = nil
        }
        deinit { close() }
    }
    private var runs: [ShareSource:Run] = [:]

    func stop(_ source: ShareSource) {
        runs.removeValue(forKey:source)?.close()
    }

    func start(_ source: ShareSource, spec: ShareSpec,
               emit: @escaping @MainActor (SharePayload) -> Void,
               fail: @escaping @MainActor (String) -> Void) async throws {
        stop(source)
        let run = Run()
        runs[source] = run
        let deliver: @Sendable (SharePayload) -> Void = { [weak self, weak run] payload in
            DispatchQueue.main.async {
                guard let self, let run, self.runs[source] === run else { return }
                if source == .snapshot { self.stop(source) }
                emit(payload)
            }
        }
        let abort: @Sendable (String) -> Void = { [weak self, weak run] message in
            DispatchQueue.main.async {
                guard let self, let run, self.runs[source] === run else { return }
                self.stop(source)
                fail(message)
            }
        }
        if source == .screen || source == .camera {
            run.encoder = ShareEncoder(spec: spec, emit: { deliver(.video($0, $1)) }, fail: abort)
        }
        func check() throws {
            guard runs[source] === run, !Task.isCancelled else { throw CancellationError() }
        }
        do {
            try check()
            if source == .camera {
                guard let encoder = run.encoder else { throw CancellationError() }
                let status = await MacPermission.camera.ensureAccess()
                try check()
                guard status == .allowed else { throw AccessFailure(.camera, restricted:status == .restricted) }
                let driver = CameraDriver(encoder:encoder, fail:abort)
                run.stopHardware = { driver.stop() }
                try await driver.start()
                try check()
                return
            }

            // This call may present the macOS screen/system audio permission
            // dialog. No sample output is registered until it succeeds.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true)
            try check()
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
                throw CaptureFailure("找不到主显示器，请检查显示器连接后重试。")
            }
            let filter = SCContentFilter(display:display, excludingWindows:[])
            let audio = source == .systemAudio
            let config = Self.configuration(source, width:display.width, height:display.height, spec:spec)
            if source == .snapshot {
                let shot = try await SCScreenshotManager.captureImage(contentFilter:filter, configuration:config)
                try check()
                let data = try await Task.detached(priority:.userInitiated) { try Self.snapshotJPEG(shot) }.value
                try check()
                deliver(.jpeg(data))
                return
            }

            let output = DisplayOutput(audio:audio, encoder:run.encoder, deliver:deliver, fail:abort)
            let stream = SCStream(filter:filter, configuration:config, delegate:output)
            // Audio-only streams subscribe to no video output and have no
            // encoder. A screen-only stream similarly receives no sound.
            let type: SCStreamOutputType = audio ? .audio : .screen
            try stream.addStreamOutput(output, type:type, sampleHandlerQueue:output.queue)
            run.stopHardware = {
                try? stream.removeStreamOutput(output,type:type)
                stream.stopCapture(completionHandler:nil)
            }
            try await stream.startCapture()
            if runs[source] !== run {
                // stopCapture can fail while the driver is still starting.
                try? await stream.stopCapture()
            }
            try check()
        } catch {
            guard runs[source] === run else { throw CancellationError() }
            stop(source)
            if error is CancellationError || error is CaptureFailure || error is AccessFailure { throw error }
            if source == .camera { throw CaptureFailure("摄像头启动失败，请检查设备连接和占用情况。") }
            if MacPermission.isScreenDenial(error) || !CGPreflightScreenCaptureAccess() {
                throw AccessFailure(.screen)
            }
            throw CaptureFailure("\(source.title)启动失败（\((error as NSError).code)），请检查主屏幕或设备状态后重试。")
        }
    }

    nonisolated static func snapshotJPEG(_ image: CGImage) throws -> Data {
        let buffer = NSMutableData()
        guard let to = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString,1,nil) else {
            throw CaptureFailure("无法创建截图。")
        }
        let properties = [kCGImageDestinationLossyCompressionQuality:0.86] as CFDictionary
        CGImageDestinationAddImage(to,image,properties)
        guard CGImageDestinationFinalize(to), buffer.length > 0, buffer.length < 8*1024*1024 else {
            throw CaptureFailure("无法生成合适大小的截图。")
        }
        return buffer as Data
    }

    static func configuration(_ source: ShareSource, width:Int, height:Int, spec:ShareSpec) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.queueDepth = 3
        config.showsCursor = source == .screen || source == .snapshot
        if #available(macOS 15.0, *) { config.captureMicrophone = false }
        config.capturesAudio = source == .systemAudio
        if source == .systemAudio {
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 1
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value:1,timescale:1)
        } else {
            let scale = min(1, Double(spec.longSide) / Double(max(1,width,height)))
            config.width = max(2, Int(Double(width) * scale) & ~1)
            config.height = max(2, Int(Double(height) * scale) & ~1)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.minimumFrameInterval = CMTime(value:1,timescale:CMTimeScale(max(1,spec.fps)))
        }
        return config
    }
}

// Confined to the SCStream audio delivery queue. Keep the resampler state
// across callbacks and start a new one if the input format changes.
struct SystemSoundPackets {
    private var format: AVAudioFormat?
    private var converter: MossPCMInput?

    mutating func convert(_ sample: CMSampleBuffer) throws -> [Data] {
        guard let description = sample.formatDescription, description.mediaType == .audio,
              description.mediaSubType.rawValue == kAudioFormatLinearPCM,
              sample.numSamples > 0 else { return [] }
        let input = AVAudioFormat(cmAudioFormatDescription:description)
        if input != format {
            format = input
            converter = MossPCMInput(format:input)
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat:input,frameCapacity:AVAudioFrameCount(sample.numSamples)) else {
            throw CaptureFailure("无法读取系统音频。")
        }
        buffer.frameLength = buffer.frameCapacity
        try sample.copyPCMData(fromRange:0..<sample.numSamples,into:buffer.mutableAudioBufferList)
        guard let batch = converter?.convert(buffer) else { throw CaptureFailure("无法转换系统音频。") }
        return batch.packets
    }
}

private final class DisplayOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    let queue = DispatchQueue(label:"cn.lookout.capture.display",qos:.userInitiated)
    private let audio: Bool
    private let encoder: ShareEncoder?
    private let deliver: @Sendable (SharePayload) -> Void
    private let fail: @Sendable (String) -> Void
    private var packets = SystemSoundPackets()

    init(audio:Bool, encoder:ShareEncoder?, deliver:@escaping @Sendable (SharePayload) -> Void,
         fail:@escaping @Sendable (String) -> Void) {
        self.audio = audio
        self.encoder = encoder
        self.deliver = deliver
        self.fail = fail
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if MacPermission.isScreenDenial(error) || !CGPreflightScreenCaptureAccess() {
            fail(MacPermission.screen.guidance)
        } else {
            fail(audio ? "系统音频共享已停止。" : "屏幕共享已停止。")
        }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sample.isValid, sample.dataReadiness == .ready else { return }
        if audio, type == .audio {
            do {
                for packet in try packets.convert(sample) { deliver(.audio(packet)) }
            } catch {
                fail("无法处理系统音频，已停止共享。")
            }
        } else if !audio, type == .screen, let frame = sample.imageBuffer {
            if let info = CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary:false)
                as? [[SCStreamFrameInfo:Any]], let value = info.first?[.status] as? Int,
               value != SCFrameStatus.complete.rawValue, value != SCFrameStatus.started.rawValue { return }
            encoder?.encode(frame)
        }
    }
}

// Camera setup and startRunning/stopRunning are blocking operations. Keep
// them on a dedicated queue, away from the microphone and main UI.
private final class CameraDriver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label:"cn.lookout.capture.camera",qos:.userInitiated)
    private let frames = DispatchQueue(label:"cn.lookout.capture.camera.frames",qos:.userInitiated)
    private let encoder: ShareEncoder
    private let fail: @Sendable (String) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var session: AVCaptureSession?
    private var observers = [NSObjectProtocol]()

    init(encoder:ShareEncoder, fail:@escaping @Sendable (String) -> Void) {
        self.encoder = encoder
        self.fail = fail
    }
    func start() async throws {
        try await withCheckedThrowingContinuation { (resume:CheckedContinuation<Void,Error>) in
            queue.async {
                do {
                    try self.open()
                    resume.resume()
                } catch { resume.resume(throwing:error) }
            }
        }
    }
    private func open() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
        guard let camera = AVCaptureDevice.default(for:.video) else { throw CaptureFailure("未找到摄像头。") }
        let input = try AVCaptureDeviceInput(device:camera)
        let video = AVCaptureVideoDataOutput()
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA]
        video.alwaysDiscardsLateVideoFrames = true
        let session = AVCaptureSession()
        guard session.canAddInput(input) else { throw CaptureFailure("无法使用当前摄像头。") }
        session.addInput(input)
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        guard session.canAddOutput(video) else { throw CaptureFailure("无法读取摄像头画面。") }
        session.addOutput(video)
        video.setSampleBufferDelegate(self,queue:frames)
        self.session = session
        for event in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName:event,object:session,queue:nil) { [weak self] _ in
                self?.fail("摄像头连接已中断，已停止共享。")
            })
        }
        if lock.withLock({ cancelled }) { throw CancellationError() }
        session.startRunning()
        guard session.isRunning else { throw CaptureFailure("无法启动摄像头，请检查设备是否被占用。") }
    }
    func stop() {
        lock.withLock { cancelled = true }
        queue.async {
            self.observers.forEach(NotificationCenter.default.removeObserver)
            self.observers.removeAll()
            if let session = self.session {
                session.outputs.compactMap { $0 as? AVCaptureVideoDataOutput }.forEach {
                    $0.setSampleBufferDelegate(nil,queue:nil)
                }
                session.stopRunning()
                self.session = nil
            }
        }
    }
    func captureOutput(_ output:AVCaptureOutput, didOutput sample:CMSampleBuffer, from connection:AVCaptureConnection) {
        if !lock.withLock({ cancelled }), let pixel = sample.imageBuffer { encoder.encode(pixel) }
    }
}
