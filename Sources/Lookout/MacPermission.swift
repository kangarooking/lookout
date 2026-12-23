import AppKit
import ApplicationServices
import AVFoundation
import ScreenCaptureKit
import UserNotifications

enum AccessState: Equatable {
    case checking, undecided, allowed, needsSetup, denied, restricted, partial, unavailable

    var label: String {
        switch self {
        case .checking: "检查中"
        case .undecided: "未申请"
        case .allowed: "已允许"
        case .needsSetup: "未生效"
        case .denied: "已拒绝"
        case .restricted: "系统限制"
        case .partial: "按键受限"
        case .unavailable: "无法检查"
        }
    }

    init(media: AVAuthorizationStatus) {
        switch media {
        case .authorized: self = .allowed
        case .notDetermined: self = .undecided
        case .restricted: self = .restricted
        case .denied: self = .denied
        @unknown default: self = .unavailable
        }
    }

    init(notifications: UNAuthorizationStatus) {
        switch notifications {
        case .authorized, .provisional: self = .allowed
        case .notDetermined: self = .undecided
        case .denied: self = .denied
        default: self = .unavailable
        }
    }
}

enum MacPermission: String, CaseIterable {
    case microphone = "麦克风"
    case screen = "屏幕与系统音频录制"
    case camera = "摄像头"
    case accessibility = "辅助功能"
    case notifications = "系统通知"

    var symbol: String {
        switch self {
        case .microphone: "mic"
        case .screen: "display"
        case .camera: "video"
        case .accessibility: "accessibility"
        case .notifications: "bell"
        }
    }
    var purpose: String {
        switch self {
        case .microphone: "开启监听后，把语音发给 MOSS。"
        case .screen: "截屏、实时屏幕和系统音频共享都从主屏幕取源。"
        case .camera: "仅在你要求共享摄像头时传送画面。"
        case .accessibility: "操作 Muse 和 Grok Bot 的对话窗口及发送按键。"
        case .notifications: "允许后，在「语音」里选择是否接收任务提醒。"
        }
    }

    var settingsURL: URL {
        let panel: String
        switch self {
        case .screen: panel = "Privacy_ScreenCapture"
        case .microphone: panel = "Privacy_Microphone"
        case .camera: panel = "Privacy_Camera"
        case .accessibility: panel = "Privacy_Accessibility"
        case .notifications:
            let id = Bundle.main.bundleIdentifier ?? "cn.lookout.agent"
            return URL(string:"x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=" + id)!
        }
        return URL(string:"x-apple.systempreferences:com.apple.preference.security?" + panel)!
    }

    var guidance: String {
        switch self {
        case .screen: "屏幕录制权限未生效。请在「设置 → 权限」检查屏幕与系统音频录制，授权后退出并重新打开语音监工。"
        case .notifications: "请在「系统设置 → 通知 → 语音监工」中允许通知。"
        default: "请在「系统设置 → 隐私与安全性 → \(rawValue)」中允许「语音监工」。"
        }
    }

    var mediaType: AVMediaType? {
        switch self {
        case .microphone: .audio
        case .camera: .video
        default: nil
        }
    }

    // All status reads are passive. In particular, CGPreflight... returning
    // false alone cannot distinguish a denial from a first install.
    @MainActor func status() async -> AccessState {
        if let mediaType { return AccessState(media: AVCaptureDevice.authorizationStatus(for: mediaType)) }
        switch self {
        case .screen: return CGPreflightScreenCaptureAccess() ? .allowed : .needsSetup
        case .accessibility:
            guard AXIsProcessTrusted() else { return .needsSetup }
            return CGPreflightPostEventAccess() ? .allowed : .partial
        case .notifications:
            guard Bundle.main.bundleURL.pathExtension == "app" else { return .unavailable }
            let current = await UNUserNotificationCenter.current().notificationSettings()
            return AccessState(notifications: current.authorizationStatus)
        default: return .unavailable
        }
    }

    @MainActor func ensureAccess() async -> AccessState {
        let current = await status()
        if current == .allowed || current == .restricted || current == .unavailable { return current }
        if let mediaType, current == .undecided {
            _ = await AVCaptureDevice.requestAccess(for: mediaType)
        } else if self == .notifications, current == .undecided {
            do { _ = try await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]) }
            catch { return .unavailable }
        } else if self == .screen {
            // The system prompt may block until a user responds.
            _ = await Task.detached { CGRequestScreenCaptureAccess() }.value
        } else if self == .accessibility {
            Self.requestAccessibility()
        }
        return await status()
    }

    @MainActor func openSettings() {
        if !NSWorkspace.shared.open(settingsURL) {
            NSWorkspace.shared.open(URL(fileURLWithPath:"/System/Applications/System Settings.app"))
        }
    }

    @MainActor static func requestAccessibility() {
        if !AXIsProcessTrusted() {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt":true] as CFDictionary)
        }
        Self.accessibility.openSettings()
    }

    // Exercise the same discovery path used by all three display sources.
    // Do not start a stream, take a screenshot or persist window metadata.
    @MainActor static func verifyDisplay() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw AccessFailure(.screen) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true)
        guard content.displays.contains(where: { $0.displayID == CGMainDisplayID() }) else {
            throw DisplayCheckError.missingDisplay
        }
    }
    enum DisplayCheckError: Error { case missingDisplay }

    static func isScreenDenial(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == SCStreamErrorDomain && e.code == SCStreamError.Code.userDeclined.rawValue
    }
}

struct AccessFailure: LocalizedError {
    let permission: MacPermission
    let restricted: Bool
    init(_ permission: MacPermission, restricted: Bool = false) {
        self.permission = permission
        self.restricted = restricted
    }
    var errorDescription: String? {
        restricted ? "\(permission.rawValue)受系统限制，请检查屏幕使用时间或设备管理策略。" : permission.guidance
    }
}
