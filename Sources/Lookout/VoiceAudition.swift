import Foundation
import AVFAudio

/// A short lived, output-only session. No microphone, tasks, chat history or tools.
@MainActor final class VoiceAudition {
    private let link: MossTransport
    private var pending: CheckedContinuation<Data,Error>?
    private enum Stage { case attach, voice, persona, audio }
    private var stage = Stage.attach
    private var samples = Data()
    private var timeout: Task<Void,Never>?
    private var chunk: Object?
    private var run: String?
    private(set) var requested = false
    init(link: MossTransport) { self.link = link }

    func generate(key:String, id:String) async throws -> Data {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for:.seconds(20)) } catch { return }
                    self?.finish(.failure(URLError(.timedOut)))
                }
                link.open(key:key, receive:{ [weak self] in self?.handle($0,id:id) }, audio:{ [weak self] in self?.audio($0) }, end:{ [weak self] _ in
                    self?.finish(.failure(URLError(.networkConnectionLost)))
                })
            }
        } onCancel: { [weak self] in Task { @MainActor in self?.cancel() } }
    }

    func cancel() { finish(.failure(CancellationError())) }
    private func finish(_ result: Result<Data,Error>) {
        guard let pending else { return }
        self.pending = nil
        timeout?.cancel(); timeout = nil
        link.close()
        pending.resume(with:result)
    }
    private func reject() { finish(.failure(URLError(.cannotDecodeContentData))) }
    private func handle(_ event:Object, id:String) {
        guard pending != nil else { return }
        let data = event["data"] as? Object ?? [:]
        switch event["action"] as? String {
        case "session_attached":
            guard stage == .attach else { reject(); return }
            stage = .voice
            link.send(["action":"change_voice","voice_name":id])
        case "voice_changed":
            guard stage == .voice else { reject(); return }
            stage = .persona
            guard data["name"] as? String == id else { reject(); return }
            link.send(["action":"session.update","session":["reply_language":"zh","instructions":"仅试听音色。"]])
        case "session.updated":
            guard stage == .persona else { reject(); return }
            stage = .audio
            guard data["error"] as? String == "", !requested else { reject(); return }
            requested = true
            // Receive the whole sample before starting playback. Do not
            // acknowledge unplayed chunks to get past the default lead.
            link.send(["action":"media.output.configure","delivery_lead_ms":10000])
            link.send(["action":"response.create","response":["speech":"你好，我是你的袋鼠助手。今天想一起做点什么？"]])
        case "response.audio.context":
            guard requested, chunk == nil, let r = data["run_id"] as? String, run == nil || r == run else { reject(); return }
            run = r; chunk = data
        case "response.audio.done":
            guard !samples.isEmpty, chunk == nil, run == data["run_id"] as? String else { reject(); return }
            finish(.success(Self.wave(samples)))
        case "error","session.closed","response.cancelled": reject()
        case "response.ended": if data["status"] as? String != "completed" { reject() }
        default: break
        }
    }
    private func audio(_ pcm:Data) {
        guard pending != nil, chunk != nil, pcm.count.isMultiple(of:2), samples.count+pcm.count <= 16*96_000 else { reject(); return }
        samples.append(pcm)
        chunk = nil
    }
    static func wave(_ samples:Data) -> Data {
        var file = Data("RIFF".utf8)
        func put<T:FixedWidthInteger>(_ n:T) {
            var word = n.littleEndian
            withUnsafeBytes(of:&word) { file.append(contentsOf:$0) }
        }
        put(UInt32(36 + samples.count))
        file.append(Data("WAVEfmt ".utf8))
        put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(48_000))
        put(UInt32(96_000)); put(UInt16(2)); put(UInt16(16))
        file.append(Data("data".utf8)); put(UInt32(samples.count)); file.append(samples)
        return file
    }
}

@MainActor final class VoiceSamplePlayer {
    private let player: AVAudioPlayer
    init(data:Data) throws {
        player = try AVAudioPlayer(data:data)
        player.isMeteringEnabled = true
        guard player.duration > 0, player.duration <= 180, player.prepareToPlay() else { throw URLError(.cannotDecodeContentData) }
    }
    var isPlaying: Bool { player.isPlaying }
    func start() -> Bool { player.play() }
    func stop() { player.stop() }
    var pose: LipPose? {
        guard player.isPlaying else { return nil }
        player.updateMeters()
        let power = Double(player.averagePower(forChannel:0))
        let amplitude = min(1,max(0,(power+46)/34))
        return LipPose(open:amplitude, round:amplitude*0.18, wide:amplitude*0.12)
    }
}
