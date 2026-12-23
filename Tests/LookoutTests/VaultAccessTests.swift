import Darwin
import Foundation
import Security
import XCTest
@testable import Lookout

final class VaultAccessTests: XCTestCase {
    // Only feed synthetic results to the decoder. No access to the login keychain.
    func testOnlyItemNotFoundMeansMissing() {
        XCTAssertEqual(Vault.decode(status: errSecItemNotFound, data: nil), .failure(.missing))
        for status in [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed,
                       errSecInteractionRequired, errSecNotAvailable, errSecNoSuchKeychain, errSecParam] {
            let failure = Vault.ReadFailure.unavailable(status)
            XCTAssertEqual(Vault.decode(status: status, data: Data("dummy-value".utf8)), .failure(failure))
            XCTAssertTrue(failure.localizedDescription.contains("钥匙串"))
            XCTAssertFalse(failure.localizedDescription.contains("dummy-value"))
        }
    }

    func testKeychainSuccessRequiresUsableData() {
        XCTAssertEqual(Vault.decode(status: errSecSuccess, data: Data("demo".utf8)), .success("demo"))
        let malformed: [Data?] = [nil, Data(), Data([0xff]), Data("x\0y".utf8), Data("two words".utf8)]
        for data in malformed {
            XCTAssertEqual(Vault.decode(status: errSecSuccess, data: data), .failure(.unavailable(errSecDecode)))
        }
    }

    func testWorkspaceMayBeReadOnlyButMustBeReadableAndSearchable() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Paths.makeFolder(folder)
        defer {
            _ = chmod(folder.path, 0o700)
            try? manager.removeItem(at: folder)
        }
        let file = folder.appendingPathComponent("file")
        XCTAssertFalse(Paths.canUseWorkspace(file.path))
        try Data().write(to: file)
        XCTAssertEqual(chmod(file.path, 0o500), 0)
        XCTAssertFalse(Paths.canUseWorkspace(file.path))
        XCTAssertFalse(Paths.canUseWorkspace(folder.path + "\0invalid"))
        XCTAssertEqual(chmod(folder.path, 0o500), 0)
        XCTAssertTrue(Paths.canUseWorkspace(folder.path))
        if geteuid() != 0 {
            for mode: mode_t in [0o100, 0o400] {
                XCTAssertEqual(chmod(folder.path, mode), 0)
                XCTAssertFalse(Paths.canUseWorkspace(folder.path))
            }
        }
    }
}
