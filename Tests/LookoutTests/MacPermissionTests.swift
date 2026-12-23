import XCTest
import ScreenCaptureKit
import UserNotifications
import AVFoundation
@testable import Lookout

// All inputs are synthetic. Do not prompt for any real authorizations.
final class MacPermissionTests: XCTestCase {
    func testCameraAndMicDistinguishRestrictionsFromDenials() {
        XCTAssertEqual(AccessState(media:.notDetermined), .undecided)
        XCTAssertEqual(AccessState(media:.restricted), .restricted)
        XCTAssertEqual(AccessState(media:.denied), .denied)
        XCTAssertEqual(AccessState(media:.authorized), .allowed)
        XCTAssertEqual(MacPermission.microphone.mediaType, .audio)
        XCTAssertEqual(MacPermission.camera.mediaType, .video)
        XCTAssertNil(MacPermission.screen.mediaType)
        XCTAssertTrue(AccessFailure(.camera,restricted:true).localizedDescription.contains("系统限制"))
    }

    func testNotificationPermissionIndependentOfPreference() {
        XCTAssertEqual(AccessState(notifications:.notDetermined), .undecided)
        XCTAssertEqual(AccessState(notifications:.denied), .denied)
        XCTAssertEqual(AccessState(notifications:.authorized), .allowed)
        XCTAssertEqual(AccessState(notifications:.provisional), .allowed)
    }

    func testCorrectSettingsPanels() {
        XCTAssertEqual(Set(MacPermission.allCases.map(\.settingsURL)).count, 5)
        XCTAssertEqual(MacPermission.screen.settingsURL.query, "Privacy_ScreenCapture")
        XCTAssertEqual(MacPermission.accessibility.settingsURL.query, "Privacy_Accessibility")
        XCTAssertEqual(MacPermission.camera.settingsURL.query, "Privacy_Camera")
        XCTAssertEqual(MacPermission.microphone.settingsURL.query, "Privacy_Microphone")
        XCTAssertTrue(MacPermission.notifications.settingsURL.absoluteString.contains("Notifications"))
    }

    func testCaptureFailureUsesBothDomainAndErrorCode() {
        let code = SCStreamError.Code.userDeclined.rawValue
        XCTAssertTrue(MacPermission.isScreenDenial(NSError(domain:SCStreamErrorDomain,code:code)))
        XCTAssertFalse(MacPermission.isScreenDenial(NSError(domain:"unrelated",code:code)))
        XCTAssertFalse(MacPermission.isScreenDenial(NSError(domain:SCStreamErrorDomain,code:SCStreamError.Code.failedToStart.rawValue)))
    }

    @MainActor func testVoiceCataloguePreservesKeychainError() async {
        let style = VoiceStyle(defaults:UserDefaults(suiteName:UUID().uuidString)!) { throw Vault.ReadFailure.unavailable(errSecUserCanceled) }
        style.refresh()
        XCTAssertFalse(style.loading)
        XCTAssertTrue(style.notice?.contains("取消读取钥匙串") == true)
    }
}
