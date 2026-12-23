import Foundation
#if compiler(>=6.2) && canImport(Speech)
import AVFAudio
import Speech
#endif

/// Optional second opinion for a single 16 kHz mono PCM16 utterance.
/// Uses only an already installed Mandarin model. Never starts capture or requests assets.
enum LocalNameRecognizer {
    static func transcribe(_ pcm: Data) async -> String? {
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *) {
            guard !Task.isCancelled, !pcm.isEmpty, pcm.count <= 5 * 16_000 * 2,
                  pcm.count.isMultiple(of: 2), pcm.contains(where: { $0 != 0 }),
                  SpeechTranscriber.isAvailable,
                  let locale = await SpeechTranscriber.installedLocales.first(where: {
                      $0.identifier.replacingOccurrences(of: "-", with: "_") == "zh_CN"
                  }) else { return nil }
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            let frames = AVAudioFrameCount(pcm.count / 2)
            guard !Task.isCancelled,
                  let format = await transcriber.availableCompatibleAudioFormats.first(where: {
                      $0.sampleRate == 16_000 && $0.channelCount == 1 && $0.commonFormat == .pcmFormatInt16
                  }),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                  let samples = buffer.int16ChannelData?[0] else { return nil }
            buffer.frameLength = frames
            pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
            let input = AsyncStream<AnalyzerInput> { continuation in
                continuation.yield(AnalyzerInput(buffer: buffer))
                continuation.finish()
            }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            return await withTaskCancellationHandler {
                async let result = collect(transcriber)
                do {
                    try Task.checkCancellation()
                    let context = AnalysisContext()
                    context.contextualStrings = [.general: Engine.allCases.map(\.name)]
                    try await analyzer.setContext(context)
                    guard let end = try await analyzer.analyzeSequence(input) else {
                        await analyzer.cancelAndFinishNow()
                        return nil
                    }
                    try Task.checkCancellation()
                    try await analyzer.finalizeAndFinish(through: end)
                    let text = try await result
                    return Task.isCancelled || text.isEmpty ? nil : text
                } catch {
                    await analyzer.cancelAndFinishNow()
                    return nil
                }
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        }
        #endif
        return nil
    }

    #if compiler(>=6.2) && canImport(Speech)
    @available(macOS 26.0, *)
    private static func collect(_ transcriber: SpeechTranscriber) async throws -> String {
        var text = ""
        for try await result in transcriber.results where result.isFinal {
            text.append(contentsOf: result.text.characters)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif
}
