import AppKit
import AVFAudio
import SwiftUI

// Render Apple's installed compact Mandarin voice into memory. No speech
// provider extensions, downloaded voices, audio device or network session.
@MainActor enum LocalPetSpeech {
    static let first = "晚风拂散云间雾，"
    static let second = "一轮清月落人间。"

    static func render() async throws -> Data {
        try Task.checkCancellation()
        guard let voice = AVSpeechSynthesisVoice.speechVoices().first(where: {
            $0.identifier == "com.apple.voice.compact.zh-CN.Tingting"
        }) else { throw CocoaError(.featureUnsupported) }
        let speech = AVSpeechSynthesizer()
        let line = AVSpeechUtterance(string: first + second)
        line.voice = voice
        line.rate = AVSpeechUtteranceDefaultSpeechRate
        let (stream, sink) = AsyncThrowingStream<(Double, [Float]), Error>.makeStream()
        let timeout = Task {
            do { try await Task.sleep(for:.seconds(8)) } catch { return }
            sink.finish(throwing: URLError(.timedOut))
        }
        defer {
            timeout.cancel()
            if speech.isSpeaking { speech.stopSpeaking(at:.immediate) }
        }
        speech.write(line) { @Sendable buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else {
                sink.finish(throwing: CocoaError(.fileReadCorruptFile)); return
            }
            guard pcm.frameLength > 0 else { sink.finish(); return }
            guard pcm.format.channelCount == 1, let frames = pcm.floatChannelData?[0] else {
                sink.finish(throwing: CocoaError(.fileReadCorruptFile)); return
            }
            // The synthesizer may reuse its buffer immediately after this callback.
            sink.yield((pcm.format.sampleRate, Array(UnsafeBufferPointer(start:frames, count:Int(pcm.frameLength)))))
        }
        var rate = 0.0
        var samples = [Float]()
        for try await (hz, frames) in stream {
            guard hz >= 8_000, hz <= 96_000, rate == 0 || rate == hz,
                  samples.count + frames.count <= Int(hz * 12) else { throw CocoaError(.fileReadCorruptFile) }
            rate = hz
            samples.append(contentsOf: frames)
        }
        try Task.checkCancellation()
        // Convert once, so sample boundaries never introduce extra pauses.
        guard !samples.isEmpty, let source = AVAudioFormat(standardFormatWithSampleRate:rate, channels:1),
              let target = AVAudioFormat(commonFormat:.pcmFormatInt16, sampleRate:48_000, channels:1, interleaved:true),
              let converter = AVAudioConverter(from:source, to:target),
              let output = AVAudioPCMBuffer(pcmFormat:target, frameCapacity:AVAudioFrameCount(ceil(Double(samples.count)*48_000/rate))) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var supplied = false
        let status = converter.convert(to:output, error:nil) { [samples] _, state in
            guard !supplied else { state.pointee = .endOfStream; return nil }
            // Only immutable samples cross the callback boundary.
            guard let input = AVAudioPCMBuffer(pcmFormat:source, frameCapacity:AVAudioFrameCount(samples.count)),
                  let channel = input.floatChannelData?[0] else { state.pointee = .noDataNow; return nil }
            channel.update(from:samples, count:samples.count)
            input.frameLength = input.frameCapacity
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0, let pcm = output.int16ChannelData?[0] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Data(bytes:pcm, count:Int(output.frameLength)*2)
    }
}

@MainActor private struct LocalSpeechPreview {
    let player: AVAudioPlayer
    let lips = LipAnalyzer()
    init(pcm: Data) throws {
        player = try AVAudioPlayer(data:VoiceAudition.wave(pcm))
        lips.append(pcm)
        lips.finish()
    }
}

// Keep the panel and the animation clock out of Desk's published state.
// Neither a unit-test Desk nor a hidden pet needs to create an NSWindow.
@MainActor final class PetWindow: NSObject, ObservableObject, NSWindowDelegate {
    static let sizes = [96, 128, 172, 208, 280, 360, 480, 640]
    @Published var captions: Bool {
        didSet {
            defaults.set(captions, forKey: "pet.captions")
            if !captions { balloon?.remove() }
        }
    }
    private var balloon: PetBalloon?
    private var shortcuts: PetShortcuts?
    private var hover = PetHover()
    private var menuOpen = false
    @Published private(set) var pinned: Bool
    private var dockAmount: Double
    private var dockStarted = 0.0
    private var dockFrom = 0.0
    private var positionKey: String { pinned ? "pet.dockCentre" : "pet.centre" }
    private var savedPosition: NSPoint? { defaults.string(forKey:positionKey).map(NSPointFromString) }
    private weak var handle: PetHandle?
    private weak var heart: PetHeart?
    private var pointer = PetTouchTracker()
    private var scaling = false
    private var zoomingUntil = 0.0
    private var display: NSScreen? {
        if let active = panel?.screen, panel?.isVisible == true { return active }
        if let saved = savedPosition,
           let screen = NSScreen.screens.first(where: { $0.frame.contains(saved) }) { return screen }
        return NSScreen.main ?? NSScreen.screens.first
    }
    var maximum: Int { display.map { PetPlacement.maximum($0.visibleFrame) } ?? 800 }
    @Published var visible: Bool {
        didSet {
            guard visible != oldValue else { return }
            defaults.set(visible, forKey: "pet.visible")
            if visible { show() } else { hide() }
        }
    }
    @Published var size: Int {
        didSet {
            guard size != oldValue else { return }
            defaults.set(size, forKey: "pet.size")
            if !scaling { zoomingUntil = now + 0.2; place() }
        }
    }

    private let defaults: UserDefaults
    private weak var desk: Desk?
    private var openDesk: (() -> Void)?
    private var panel: PetPanel?
    private var canvas: PetCanvas?
    private var timer: Timer?
    private var current: PetMood?
    private var currentReport: PetMood?
    private var restClock = PetRestClock()
    private var began = 0.0
    private var lastDraw = 0.0
    private var sample: (mood: PetMood, duration: Double, start: Double?, yawn: Bool)?
    @Published private var audition: LocalSpeechPreview?
    @Published private var preparingAudition: Task<Void,Never>?
    fileprivate var isAuditioning: Bool { audition != nil || preparingAudition != nil }
    private var reaction: (mood: PetMood, job: Int, until: Double)?
    private var thinkingUntil = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let dock = defaults.bool(forKey: "pet.right")
        pinned = dock
        dockAmount = dock ? 1 : 0
        dockFrom = dockAmount
        visible = defaults.object(forKey: "pet.visible") as? Bool ?? true
        let savedSize = defaults.integer(forKey: "pet.size")
        size = savedSize >= PetPlacement.minimum ? min(savedSize, 16384) : PetPlacement.standard
        captions = defaults.object(forKey: "pet.captions") as? Bool ?? true
        super.init()
    }

    func attach(to desk: Desk, open: @escaping () -> Void) {
        openDesk = open
        guard self.desk == nil else { return } // Reopening the main window is not a launch.
        self.desk = desk
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowClosing(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appHiding(_:)),
                                               name: NSApplication.willHideNotification, object: nil)
        if visible {
            sample = (.greeting, 3, nil, false)
            show()
        }
    }

    func detach() {
        NotificationCenter.default.removeObserver(self)
        hide()
        panel?.delegate = nil
        panel = nil
        canvas = nil
        balloon = nil
        shortcuts = nil
        openDesk = nil
        desk = nil
    }

    private func show() {
        guard desk != nil else { return }
        if panel == nil {
            let frame = NSRect(x: 0, y: 0, width: size, height: size)
            let window = PetPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.isFloatingPanel = true
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.animationBehavior = .none
            window.isExcludedFromWindowsMenu = true
            window.delegate = self

            let handle = PetHandle(frame: frame)
            handle.pet = self
            handle.wantsLayer = true
            handle.layer?.isOpaque = false
            handle.layer?.backgroundColor = NSColor.clear.cgColor
            self.handle = handle
            handle.setAccessibilityElement(true)
            handle.setAccessibilityRole(.button)
            handle.setAccessibilityLabel("语音监工桌宠")
            handle.setAccessibilityHelp("悬停显示操作，拖到右边探头，往左拖还原，滚轮或捏合缩放，双击打开主窗口，右键打开菜单")
            let drawing = PetCanvas(frame: frame)
            drawing.autoresizingMask = [.width, .height]
            handle.addSubview(drawing)
            let heart = PetHeart(frame:frame)
            heart.autoresizingMask = [.width,.height]
            heart.wantsLayer = true
            heart.layer?.isOpaque = false
            heart.layer?.backgroundColor = NSColor.clear.cgColor
            heart.isHidden = true
            handle.addSubview(heart)
            self.heart = heart
            window.contentView = handle
            window.isMovableByWindowBackground = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.acceptsMouseMovedEvents = true
            window.ignoresMouseEvents = true
            balloon = PetBalloon()
            panel = window
            canvas = drawing
        }
        place()
        panel?.orderFrontRegardless()
        tick()
    }

    private func hide() {
        stopAudition()
        stopClock()
        sample = nil
        reaction = nil
        current = nil
        currentReport = nil
        restClock = PetRestClock()
        thinkingUntil = 0
        pointer = PetTouchTracker()
        handle?.releaseDrag()
        dismissShortcuts()
        balloon?.remove()
        panel?.orderOut(nil)
    }

    // Remember the last normal position independently. Pinning and unpinning
    // with the buttons should be reversible, even after a relaunch.
    private func place(centre: NSPoint? = nil, on target: NSScreen? = nil, remember: Bool = false) {
        guard panel != nil else { return }
        let point = centre ?? savedPosition
        let display = target ?? point.flatMap { p in NSScreen.screens.first { $0.frame.contains(p) } }
        guard let screen = display ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let bounds = screen.visibleFrame
        let position = display == nil ? nil : point
        let rect = PetPlacement.fitted(size:size, centre:position, in:bounds)
        setPetFrame(pinned ? PetPlacement.docked(size:size, y:rect.midY, in:bounds) : rect, remember:remember)
    }

    private func pin(_ value: Bool) {
        guard value != pinned else { return }
        dismissShortcuts()
        pinned = value
        defaults.set(value, forKey:"pet.right")
        dockFrom = dockAmount
        dockStarted = now
    }

    @objc func togglePin() {
        let screen = display
        let here = panel.map { NSPoint(x:$0.frame.midX,y:$0.frame.midY) }
        pin(!pinned)
        if pinned {
            place(centre:here, on:screen, remember:true)
        } else {
            place()
        }
    }

    private func animateDock(at time: Double) -> Bool {
        let goal: Double = pinned ? 1 : 0
        guard dockAmount != goal else { return false }
        let t = min(1, max(0,(time-dockStarted)/0.26))
        if t == 1 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dockAmount = goal
        } else {
            dockAmount = dockFrom + (goal-dockFrom) * t*t*(3-2*t)
        }
        return true
    }

    func resize(larger: Bool) {
        size = PetPlacement.steppedSize(size, larger:larger, maximum:maximum)
    }

    private func setPetFrame(_ rect: NSRect, remember: Bool) {
        guard let panel else { return }
        if Int(rect.width) != size {
            scaling = true
            size = Int(rect.width)
            scaling = false
        }
        if remember {
            defaults.set(NSStringFromPoint(NSPoint(x:rect.midX,y:rect.midY)), forKey:positionKey)
        }
        if panel.frame != rect {
            panel.setFrame(rect, display:false)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        if visible, panel.isVisible { tick() }
    }

    fileprivate func zoom(_ factor: Double, at point: NSPoint) {
        guard let panel, let display else { return }
        let rect = PetPlacement.scaled(panel.frame, by:factor, around:point, in:display.visibleFrame)
        zoomingUntil = now + 0.20
        let fixed = PetPlacement.docked(size:Int(rect.width), y:rect.midY, in:display.visibleFrame)
        setPetFrame(pinned ? fixed : rect, remember:true)
    }

    fileprivate func move(to origin:NSPoint) {
        dismissShortcuts()
        panel?.setFrameOrigin(origin)
        if let desk, let panel, captions { _ = updateCaption(using:desk, panel:panel) }
    }

    fileprivate func overPet(at point:NSPoint) -> Bool {
        guard let panel, let canvas, panel.frame.contains(point) else { return false }
        return canvas.containsPet(at:NSPoint(x:(point.x-panel.frame.minX)/panel.frame.width,
                                            y:(point.y-panel.frame.minY)/panel.frame.height))
    }

    fileprivate func dropped(at pointer: NSPoint) {
        guard let panel else { return }
        let rect = panel.frame
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? panel.screen ?? NSScreen.main
        guard let screen else { return }
        let edge = PetPlacement.snapsRight(rect, in:screen.visibleFrame, pinned:pinned)
        pin(edge)
        place(centre:NSPoint(x:rect.midX, y:rect.midY), on:screen, remember:true)
    }

    @objc private func screensChanged(_ note: Notification) { if visible { dismissShortcuts(); place() } }
    @objc private func appHiding(_ note: Notification) { stopAudition(); dismissShortcuts(); balloon?.remove() }
    @objc private func windowClosing(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        if window === panel || window.identifier?.rawValue == "desk" { stopAudition() }
    }

    @objc func resetPosition() {
        pin(false)
        defaults.removeObject(forKey: "pet.dockCentre")
        defaults.removeObject(forKey: "pet.centre")
        place()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        if panel?.occlusionState.contains(.visible) != true { stopAudition() }
        tick()
    }

    private func stopClock() {
        canvas?.cancelPending()
        timer?.invalidate()
        timer = nil
    }

    private func setRate(_ fps: Double) {
        let interval = 1 / fps
        guard timer?.timeInterval != interval else { return }
        stopClock()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.tick()
            }
        }
        t.tolerance = interval * (fps < 30 ? 0.15 : 0.04)
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func report(_ mood: PetMood, job: Int) {
        guard visible, desk != nil else { return }
        sample = nil
        if current == mood { current = nil }
        reaction = (mood, job, now + (mood == .working ? 1.3 : 3.5))
    }

    func heardUser() {
        if visible { thinkingUntil = now + 2 }
    }

    func preview(_ mood: PetMood, yawn: Bool = false) {
        stopAudition()
        current = nil
        sample = (mood, yawn ? PetRestClock.duration : 4, nil, yawn)
        if visible { tick() } else { visible = true }
    }

    @objc fileprivate func previewYawn() { preview(.idle, yawn: true) }

    @objc fileprivate func startAudition() {
        guard let desk, !desk.sessionOn, desk.voiceStyle.previewID == nil, !isAuditioning else { return }
        preparingAudition = Task { [weak self, weak desk] in
            defer { if !Task.isCancelled { self?.preparingAudition = nil } }
            do {
                let pcm = try await LocalPetSpeech.render()
                guard let self, let desk, !Task.isCancelled, !desk.sessionOn, desk.voiceStyle.previewID == nil else { return }
                let clip = try LocalSpeechPreview(pcm:pcm)
                if !visible { visible = true }
                guard !Task.isCancelled, clip.player.play() else { throw CocoaError(.fileReadUnknown) }
                sample = nil
                current = nil
                audition = clip
                tick()
            } catch {
                guard !Task.isCancelled else { return }
                desk?.notice = "无法试听，请检查 Mac 是否有内置普通话语音「婷婷」，以及声音输出设备是否可用。"
            }
        }
    }

    @objc func stopAudition() {
        preparingAudition?.cancel()
        preparingAudition = nil
        guard let audition else { return }
        audition.player.stop()
        self.audition = nil
        balloon?.remove()
    }

    private func pose(for desk: Desk, at time: Double, previewLip: LipPose?) -> (PetMood, LipPose) {
        if let audition {
            if previewLip == nil && !desk.sessionOn && audition.player.isPlaying {
                let position = Int(audition.player.currentTime * 48_000)
                return (.speaking, audition.lips.pose(at: position))
            }
            stopAudition()
        }
        // Actual playback and interruptions always take precedence over demos.
        if desk.live {
            if desk.state == "播报已暂停" {
                sample = nil
                return (.listening, .rest)
            }
            if desk.voice.petSpeaking {
                sample = nil
                thinkingUntil = 0
                return (.speaking, desk.voice.petLipPose)
            }
            if desk.voice.petListening {
                sample = nil
                return (.listening, .rest)
            }
        }
        if let previewLip {
            sample = nil
            return (.speaking, previewLip)
        }
        // Start on the first visible frame, after any first-launch GPU setup.
        if let sample {
            let elapsed = time - (sample.start ?? time)
            if sample.start == nil { self.sample?.start = time }
            if elapsed < sample.duration {
                let lip = sample.mood == .speaking ? Self.previewLip(at: elapsed) : .rest
                return (sample.mood, lip)
            }
        }
        sample = nil
        if desk.tickets.contains(where: { ticket in
            !ticket.submitted && desk.jobs.contains { $0.id == ticket.job && $0.phase == .running }
        }) { return (.question, .rest) }
        if let reaction, time < reaction.until,
           let job = desk.jobs.first(where: { $0.id == reaction.job }) {
            switch (reaction.mood, job.phase) {
            case (.success, .done), (.failure, .failed), (.working, .running):
                return (reaction.mood, .rest)
            default: break
            }
        }
        reaction = nil
        if desk.connecting || (desk.live && time < thinkingUntil) { return (.thinking, .rest) }
        if desk.jobs.contains(where: { $0.phase == .running }) { return (.working, .rest) }
        if desk.jobs.contains(where: { $0.phase == .connecting || $0.phase == .stopping }) { return (.thinking, .rest) }
        return (desk.live ? .ready : .idle, .rest)
    }

    private func updateCaption(using desk: Desk, panel: NSPanel) -> String? {
        let line: String?
        if let audition, audition.player.isPlaying {
            line = Self.poem(at:audition.player.currentTime, duration:audition.player.duration)
        } else if desk.live && desk.state != "播报已暂停" {
            line = desk.voice.petCaption
        } else { line = nil }
        if captions {
            let waiting = desk.live && desk.state != "播报已暂停" && desk.voice.petSpeaking
            balloon?.update(line ?? (waiting ? "…" : nil), above:panel,
                            body:PetPlacement.visibleBody(panel.frame, dock:dockAmount))
        }
        return line
    }

    // Equal-length lines. Scale the page turn to the local voice's actual duration.
    static func poem(at seconds:TimeInterval, duration:TimeInterval = 4.2) -> String? {
        guard seconds > 0, seconds < duration else { return nil }
        return seconds < duration / 2 ? LocalPetSpeech.first : LocalPetSpeech.second
    }

    private func dismissShortcuts() {
        hover = PetHover()
        if shortcuts?.isVisible == true { shortcuts?.orderOut(nil) }
    }

    private func updateShortcuts(for panel: NSPanel, point: NSPoint, overPet: Bool, time: Double) {
        guard let desk, !menuOpen else { dismissShortcuts(); return }
        let shown = shortcuts?.isVisible == true
        let overBar = shown && shortcuts?.frame.contains(point) == true
        // Never move a button under an active click, or turn a pending
        // "stop" into an accidental "start" if the connection just dropped.
        if shown && (shortcuts?.isTrackingClick == true || (overBar && NSEvent.pressedMouseButtons != 0)) { return }
        let blocked = handle?.holding == true || NSEvent.pressedMouseButtons != 0
        let displayBar = hover.update(overBody:overPet, overBar:overBar, blocked:blocked, time:time)
        guard displayBar, let screen = panel.screen?.visibleFrame else {
            if shown { shortcuts?.orderOut(nil) }
            return
        }
        let bar: PetShortcuts
        if let shortcuts { bar = shortcuts }
        else {
            bar = PetShortcuts(pet: panel)
            bar.perform = { [weak self] in self?.perform($0, as:$1) }
            shortcuts = bar
        }
        let body = PetPlacement.visibleBody(panel.frame, dock:dockAmount)
        let rect = PetPlacement.controls(for:body, bar:PetShortcuts.extent, in:screen, avoiding:balloon?.frame)
        // Do not cover the pointer when the pet occupies most of the screen.
        if !overBar && rect.contains(point) { return }
        let state = PetShortcut.State(listening:desk.sessionOn, hasKey:desk.keyAvailable,
                                      canSilence:desk.live || isAuditioning || desk.voiceStyle.previewID != nil,
                                      pending:desk.tickets.contains { !$0.submitted }, pinned:pinned,
                                      smaller:size > PetPlacement.minimum, larger:size < maximum,
                                      light:defaults.bool(forKey:"lookout.light"))
        bar.present(state, at:overBar ? bar.frame : rect)
    }

    private func perform(_ command: PetShortcut, as displayed: PetShortcut.State) {
        guard let desk, visible else { return }
        switch command {
        case .listen:
            guard desk.sessionOn == displayed.listening else { return }
            if displayed.listening { desk.stopVoice() }
            else if !displayed.hasKey { desk.settings = true; open() }
            else {
                desk.toggleVoice()
                if desk.settings { open() }
            }
        case .quiet:
            if desk.voiceStyle.previewID != nil { desk.voiceStyle.stopPreview() }
            else if isAuditioning { stopAudition() }
            else { desk.voice.silence() }
        case .write: desk.newTask(); open()
        case .tasks: desk.showTasks(); open()
        case .smaller: resize(larger:false)
        case .larger: resize(larger:true)
        case .pin: togglePin()
        }
    }

    private func pointerPose(_ panel: NSPanel, at time: Double) -> PetTouch {
        let point = NSEvent.mouseLocation
        let rect = panel.frame
        let capture = handle?.holding == true || time < zoomingUntil
        let onBody = overPet(at:point)
        updateShortcuts(for:panel, point:point, overPet:onBody && !capture, time:time)
        // Keep polling the system position when the transparent part passes
        // clicks through. An ignored window gets no mouseEntered event.
        let pass = handle?.holding != true && !onBody
        if panel.ignoresMouseEvents != pass { panel.ignoresMouseEvents = pass }
        let touch = pointer.sample(x:(point.x-rect.minX)/rect.width - dockAmount*0.20,
                                   y:(point.y-rect.minY)/rect.height + dockAmount*0.18,
                                   inside:onBody && !capture, time:time)
        if let heart {
            let hidden = touch.affection < 0.01
            if heart.isHidden != hidden { heart.isHidden = hidden }
            if !hidden {
                heart.dock = dockAmount
                heart.time = time
                heart.intensity = touch.affection
                heart.needsDisplay = true
            }
        }
        return touch
    }

    private func tick() {
        guard visible, let desk, let panel, panel.isVisible, panel.occlusionState.contains(.visible),
              let canvas else { dismissShortcuts(); balloon?.remove(); stopClock(); return }
        if canvas.preparing { setRate(12); return }
        let time = now
        let moving = animateDock(at:time)
        let (mood, lip) = pose(for: desk, at: time, previewLip: desk.voiceStyle.previewPose)
        let touch = pointerPose(panel, at:time)
        let phrase = updateCaption(using:desk, panel:panel)
        let report = mood == .speaking && desk.live ? desk.voice.petReportMood : nil
        if current != mood || currentReport != report {
            current = mood
            currentReport = report
            began = time
        }
        let busy = moving || touch.active || time < zoomingUntil || handle?.holding == true
        var yawn = restClock.yawn(at:time, mood:mood, busy:busy || sample != nil)
        if let sample, sample.yawn { yawn = time - (sample.start ?? time) }
        // Let the body ease back to rest before reducing the redraw rate.
        // During a live session still poll for speech every frame.
        let resting = (mood == .ready || mood == .idle) && time - began > 0.4
        // Polling the pointer is cheap. Only draw the idle mesh at ~8 FPS.
        setRate(30)
        if resting && !busy && yawn == nil && time - lastDraw < 0.115 { return }
        lastDraw = time
        let profile = desk.voiceStyle.profile
        var expression = PetExpression(personality:profile.personality, emotion:profile.emotion,
                                       intensity:profile.intensity, report:report,
                                       phrase:mood == .speaking ? phrase : nil)
        expression.yawnTime = yawn
        canvas.show(PetPose(time:time, mood:mood, elapsed:time-began, lip:lip, touch:touch,
                            dock:dockAmount, expression:expression))
    }

    // Silent preview only. Actual speech uses the audio player's clock above.
    private static let vowels: [LipPose] = [
        .rest, LipPose(open: 0.92, round: 0.03, wide: 0.15), LipPose(open: 0.35, round: 0, wide: 0.92),
        .rest, LipPose(open: 0.40, round: 0.92, wide: 0), LipPose(open: 0.68, round: 0.76, wide: 0),
        LipPose(open: 0.44, round: 0, wide: 0.76), .rest
    ]
    private static func previewLip(at time: Double) -> LipPose {
        let step = max(0, time * 4)
        let i = Int(step) % vowels.count
        let t = step - floor(step)
        return vowels[i].blend(to: vowels[(i + 1) % vowels.count], fraction: t * t * (3 - 2 * t))
    }

    @objc fileprivate func open() { dismissShortcuts(); openDesk?() }
    @objc private func conceal() { visible = false }
    @objc private func toggleCaptions() { captions.toggle() }
    @objc private func changeSize(_ sender: NSMenuItem) { size = sender.tag }
    @objc private func slide(_ sender: NSSlider) { size = Int(sender.doubleValue.rounded()) }
    @objc private func play(_ sender: NSMenuItem) { preview(PetMood.samples[sender.tag]) }
    @objc private func stopVoiceSample() { desk?.voiceStyle.stopPreview() }

    fileprivate func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(withTitle: "打开语音监工", action: #selector(open), keyEquivalent: "").target = self
        menu.addItem(.separator())
        if desk?.voiceStyle.previewID != nil {
            menu.addItem(withTitle: "停止音色试听", action: #selector(stopVoiceSample), keyEquivalent: "").target = self
        } else if isAuditioning {
            menu.addItem(withTitle: "停止试听", action: #selector(stopAudition), keyEquivalent: "").target = self
        } else {
            let item = menu.addItem(withTitle: "试听本地样本", action: #selector(startAudition), keyEquivalent: "")
            item.target = self
            item.isEnabled = desk?.sessionOn == false
            item.toolTip = item.isEnabled ? "播放本地录音，不开启麦克风" : "请先结束监听"
        }
        let sizes = NSMenu(title: "桌宠大小")
        for value in Set(Self.sizes + [size]).sorted() where value <= maximum {
            let item = sizes.addItem(withTitle: "\(value) 点", action: #selector(changeSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = value
            item.state = value == size ? .on : .off
        }
        let resize = NSMenuItem()
        let slider = NSSlider(value:Double(size), minValue:Double(PetPlacement.minimum), maxValue:Double(maximum),
                              target:self, action:#selector(slide(_:)))
        slider.isContinuous = true
        slider.setAccessibilityLabel("连续调整桌宠大小")
        slider.frame = .init(x:15, y:3, width:168, height:22)
        let track = NSView(frame:.init(x:0, y:0, width:198, height:28))
        track.addSubview(slider)
        resize.view = track
        sizes.insertItem(resize, at:0)
        menu.addItem(withTitle: "桌宠大小（\(size) 点）", action: nil, keyEquivalent: "").submenu = sizes
        let caption = menu.addItem(withTitle:"显示说话气泡", action:#selector(toggleCaptions), keyEquivalent:"")
        caption.target = self
        caption.state = captions ? .on : .off
        let actions = NSMenu(title: "静音预览")
        for (i, mood) in PetMood.samples.enumerated() {
            let item = actions.addItem(withTitle: mood.sampleName, action: #selector(play(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
        }
        actions.addItem(withTitle:"打哈欠", action:#selector(previewYawn), keyEquivalent:"").target = self
        menu.addItem(withTitle: "静音预览", action: nil, keyEquivalent: "").submenu = actions
        menu.addItem(withTitle:pinned ? "还原桌宠" : "靠右探头", action:#selector(togglePin), keyEquivalent:"").target = self
        menu.addItem(withTitle: "移回右下角", action: #selector(resetPosition), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "隐藏桌宠", action: #selector(conceal), keyEquivalent: "").target = self
        return menu
    }
}

extension PetWindow: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) { menuOpen = true; dismissShortcuts() }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }
}

private final class PetPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class PetHandle: NSView {
    weak var pet: PetWindow?
    private var offset: NSPoint?
    private var dragged = false
    private var resizing = false
    private var initialPoint = NSPoint.zero
    private var residual = 0.0
    var holding: Bool { offset != nil }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
    }

    private func screenPoint(_ event: NSEvent) -> NSPoint {
        window?.convertPoint(toScreen:event.locationInWindow) ?? NSEvent.mouseLocation
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty, !holding, event.scrollingDeltaY != 0, let pet else { return }
        guard pet.overPet(at:screenPoint(event)) else { return }
        let dy = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1)
        let distance = event.hasPreciseScrollingDeltas ? dy * 0.0035 : dy * 0.075
        let proposed = Double(pet.size) * exp(min(0.26,max(-0.26,distance))) + residual
        residual = proposed - proposed.rounded()
        pet.zoom(proposed / Double(pet.size), at:screenPoint(event))
    }

    override func magnify(with event: NSEvent) {
        guard !holding else { return }
        pet?.zoom(max(0.5, 1 + event.magnification), at:screenPoint(event))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        if holding { return self }
        guard frame.contains(point), let window else { return nil }
        let local = convert(point,from:superview)
        return pet?.overPet(at:window.convertPoint(toScreen:convert(local,to:nil))) == true ? self : nil
    }
    override func menu(for event: NSEvent) -> NSMenu? { pet?.contextMenu() }
    override func accessibilityPerformPress() -> Bool { pet?.open(); return true }
    override func accessibilityPerformShowMenu() -> Bool {
        pet?.contextMenu().popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self) ?? false
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        offset = nil
        dragged = false
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        if event.clickCount == 2 { pet?.open(); return }
        initialPoint = screenPoint(event)
        resizing = event.modifierFlags.contains(.option)
        offset = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let offset else { return }
        let mouse = screenPoint(event)
        if resizing {
            pet?.zoom(exp(-event.deltaY * 0.006), at:initialPoint)
        } else {
            dragged = true
            pet?.move(to:NSPoint(x:mouse.x-offset.x, y:mouse.y-offset.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        let moved = dragged
        releaseDrag()
        if moved { pet?.dropped(at:screenPoint(event)) }
    }

    func releaseDrag() {
        dragged = false
        resizing = false
        offset = nil
    }
}

private extension PetMood {
    static let samples: [PetMood] = [.greeting, .speaking, .listening, .thinking, .working,
                                     .question, .success, .failure, .ready, .idle]
    var sampleName: String {
        switch self {
        case .greeting: "打招呼"
        case .speaking: "说话口型"
        case .listening: "聆听"
        case .thinking: "思考"
        case .working: "工作中"
        case .question: "等你回复"
        case .success: "任务完成"
        case .failure: "遇到问题"
        case .ready: "语音待命"
        case .idle: "休息"
        }
    }
}

struct PetControls: View {
    @ObservedObject var pet: PetWindow
    @EnvironmentObject private var desk: Desk
    var body: some View {
        VStack(spacing:10) {
            HStack(spacing:8) {
                Toggle("桌宠", isOn:$pet.visible).toggleStyle(.switch).fixedSize()
                Spacer(minLength:2)
                Toggle("说话气泡", isOn:$pet.captions).toggleStyle(.checkbox).fixedSize()
                previews
            }
            HStack(spacing:8) {
                Button { pet.resize(larger:false) } label: { Image(systemName:"minus.magnifyingglass") }
                    .disabled(pet.size <= PetPlacement.minimum).accessibilityLabel("缩小桌宠").help("缩小桌宠")
                Slider(value: Binding(get:{ Double(pet.size) }, set:{ pet.size = Int($0.rounded()) }),
                       in:Double(PetPlacement.minimum)...Double(pet.maximum), step:1)
                    .accessibilityLabel("桌宠大小").accessibilityValue("\(pet.size) 点")
                Button { pet.resize(larger:true) } label: { Image(systemName:"plus.magnifyingglass") }
                    .disabled(pet.size >= pet.maximum).accessibilityLabel("放大桌宠").help("放大桌宠")
                Text("\(pet.size) 点").monospacedDigit().frame(minWidth:48, alignment:.trailing)
                Menu {
                    Button(pet.pinned ? "还原桌宠" : "靠右探头") { pet.togglePin() }
                    Button("默认大小") { pet.size = PetPlacement.standard }
                    Button("移回右下角") { pet.resetPosition() }
                } label: { Image(systemName:"arrow.counterclockwise") }
                    .menuStyle(.borderlessButton).fixedSize().help("重置大小或位置")
                    .accessibilityLabel("重置大小或位置")
            }
        }.controlSize(.small)
    }

    private var previews: some View {
        HStack(spacing: 7) {
            Menu("静音预览") {
                ForEach(PetMood.samples, id: \.rawValue) { mood in
                    Button(mood.sampleName) { pet.preview(mood) }
                }
                Button("打哈欠") { pet.previewYawn() }
            }.menuStyle(.borderlessButton).fixedSize().help("显示桌宠并演示动作，不会开启监听")
            if pet.isAuditioning {
                Button("停止试听") { pet.stopAudition() }
            } else {
                Button("试听本地样本") { pet.startAudition() }
                    .disabled(desk.sessionOn)
                    .help(desk.sessionOn ? "请先结束监听" : "使用 Mac 内置普通话语音演示桌宠口型，不会开启麦克风")
            }
        }.fixedSize()
    }
}
