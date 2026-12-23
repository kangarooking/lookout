import Foundation
import XCTest
@testable import Lookout

final class TemporaryCredentialTests: XCTestCase {
    private func read(_ text:String) throws -> String? {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf:Data(text.utf8))
        try pipe.fileHandleForWriting.close()
        return Vault.readPipe(pipe.fileHandleForReading.fileDescriptor)
    }
    func testPipeRequiresAValidSingleLine() throws {
        XCTAssertEqual(try read("dummy-value\r\n"),"dummy-value")
        XCTAssertEqual(try read("dummy-value"),"dummy-value")
        for malformed in ["", "\n","first\nsecond","test secret","dummy\0value",String(repeating:"a",count:514)] {
            XCTAssertNil(try read(malformed))
        }
    }
    func testNeverTakesAFileAsASecret() throws {
        let file=try FileHandle(forReadingFrom:URL(fileURLWithPath:#filePath))
        defer { try? file.close() }
        XCTAssertNil(Vault.readPipe(file.fileDescriptor))
    }
}
