import Foundation

enum ShareSource: String, CaseIterable, Sendable {
    case screen, snapshot, camera, systemAudio
    var title: String {
        switch self {
        case .screen: return "实时屏幕"
        case .snapshot: return "截屏一次"
        case .camera: return "摄像头"
        case .systemAudio: return "系统音频"
        }
    }
}

struct ShareSpec: Sendable, Equatable {
    let fps, bitrateKbps, longSide, keyframeMS: Int
}

enum SharePayload: Sendable {
    case jpeg(Data)
    case video(Data, Bool)
    case audio(Data)
}

@MainActor protocol ShareCapture: AnyObject {
    func start(_ source: ShareSource, spec: ShareSpec,
               emit: @escaping @MainActor (SharePayload) -> Void,
               fail: @escaping @MainActor (String) -> Void) async throws
    func stop(_ source: ShareSource)
}
