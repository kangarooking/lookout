import Foundation

extension PetExpression {
    // Describe how to play a line without using the transcript to infer
    // whether a real task completed or needs approval.
    init(personality: VoicePersonality, emotion: VoiceEmotion, intensity: Double,
         report: PetMood? = nil, phrase: String? = nil) {
        self.init()
        self.intensity = intensity.isFinite ? min(1, max(0, intensity)) : 0
        self.report = report
        switch personality {
        case .professional: smile = 0.04; energy = 0.12
        case .gentle: smile = 0.43; energy = -0.10; tilt = -0.075
        case .playful: smile = 0.66; energy = 0.72; tilt = 0.075
        case .witty: smile = 0.43; energy = 0.36; tilt = -0.145
        case .cool: smile = -0.23; energy = -0.14; tilt = 0.035
        case .custom: break
        }
        switch emotion {
        case .adaptive:
            // Only punctuation on the clause being heard now can affect
            // inflection. Do not search user or agent text for commands.
            if let end = phrase?.last {
                if "?!！？".contains(end) {
                    energy = min(1, energy + 0.24)
                    tilt += "?？".contains(end) ? -0.09 : 0.035
                } else if end == "…" { energy -= 0.17 }
            }
        case .calm: smile = 0.09; energy = -0.27; tilt *= 0.3
        case .cheerful: smile = 0.72; energy = 0.48; tilt += 0.065
        case .excited: smile = 0.84; energy = 1; tilt += 0.05
        case .serious: smile = -0.31; energy = 0.19; tilt *= 0.2
        case .sad: smile = -0.74; energy = -0.95; tilt -= 0.06
        }
    }
}

/// Time belongs to the current quiet period. A new dialog, mouse contact,
/// or a foreground task resets it, even if the mouth had started to open.
struct PetRestClock {
    static let duration = 5.6
    private var began: Double?

    mutating func yawn(at time: Double, mood: PetMood, busy: Bool) -> Double? {
        guard !busy, mood == .idle || mood == .ready else {
            began = nil
            return nil
        }
        guard let began, time >= began else {
            self.began = time
            return nil
        }
        let quiet = time - began
        guard quiet >= 60 else { return nil }
        let phase = (quiet - 60).truncatingRemainder(dividingBy: 120)
        return phase < Self.duration ? phase : nil
    }
}
