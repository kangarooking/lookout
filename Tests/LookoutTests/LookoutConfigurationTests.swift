import Foundation
import XCTest
@testable import Lookout

final class LookoutConfigurationTests: XCTestCase {
    private func parse(_ json: String) -> LookoutConfiguration {
        LookoutConfiguration.parse(Data(json.utf8))
    }

    func testOptionalConfigAndStrictSchema() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for config in [LookoutConfiguration.load(from: missing), parse("{}")] {
            XCTAssertNil(config.issue)
            XCTAssertTrue(config.cliPaths.isEmpty)
            XCTAssertEqual(config.maxParallelJobs, 6)
        }
        for value in ["0", "-1", "7", "true", "2.5", #""2""#, "null"] {
            XCTAssertNotNil(parse(#"{"maxParallelJobs":\#(value)}"#).issue, value)
        }
        for json in ["{", "[]", #"{"apiKey":"secret"}"#, #"{"baseURL":"invalid"}"#,
                     #"{"cliPaths":{"muse":"/tmp/muse"}}"#, #"{"cliPaths":{"grokbot":"/tmp/grokbot"}}"#,
                     #"{"cliPaths":{"agy":"~/agy"}}"#, #"{"cliPaths":{"codex":false}}"#] {
            let config = parse(json)
            XCTAssertNotNil(config.issue, json)
            XCTAssertFalse(config.issue?.contains("secret") == true)
            XCTAssertNil(config.binary(.codex, preference: nil))
        }
        XCTAssertNil(parse(#"{"maxParallelJobs":6}"#).issue)
    }

    func testRejectsLinksSharedFilesAndOversizedInput() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("config.json")
        let link = root.appendingPathComponent("link.json")
        try Data(#"{"maxParallelJobs":3}"#.utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(LookoutConfiguration.load(from:file).maxParallelJobs, 3)
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNotNil(LookoutConfiguration.load(from:link).issue)
        try fm.setAttributes([.posixPermissions: 0o620], ofItemAtPath: file.path)
        XCTAssertNotNil(LookoutConfiguration.load(from:file).issue)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try Data(("{}" + String(repeating: " ", count: 65536)).utf8).write(to: file)
        XCTAssertNotNil(LookoutConfiguration.load(from:file).issue)
    }

    @MainActor func testFiveCLIPathsAndSavedPreferencesIncludingExplicitAutomatic() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let bin = env.root.appendingPathComponent("Test Tools")
        let fm = FileManager.default
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        var paths = [String: String]()
        for engine in Engine.allCases where !engine.desktop {
            let file = bin.appendingPathComponent(engine.executable)
            try Data().write(to: file)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            paths[engine.rawValue] = file.path
        }
        let config = LookoutConfiguration.parse(try JSONSerialization.data(withJSONObject: ["cliPaths":paths]))
        XCTAssertNil(config.issue)
        XCTAssertEqual(config.cliPaths.count, 5)
        for engine in Engine.allCases where !engine.desktop {
            XCTAssertEqual(config.binary(engine, preference:nil), paths[engine.rawValue])
        }
        // DeskFixture has deliberately invalid previously saved "agy" and "codex" choices.
        let desk = Desk(defaults: env.defaults, history:nil, configuration:config)
        defer { desk.shutdown() }
        XCTAssertNil(desk.binary(.antigravity))
        desk.setPath(nil, for:.antigravity)
        XCTAssertNil(env.defaults.object(forKey:"agy"))
        XCTAssertEqual(desk.binary(.antigravity), paths["antigravity"])
        desk.setPath("", for:.cursor)
        XCTAssertTrue(desk.hasPathPreference(.cursor))
        XCTAssertEqual(env.defaults.string(forKey:"cursor-agent"), "")
        let reopened = Desk(defaults: env.defaults, history:nil, configuration:config)
        defer { reopened.shutdown() }
        XCTAssertTrue(reopened.hasPathPreference(.cursor))
        XCTAssertEqual(reopened.overridePath(.cursor), "")
        XCTAssertEqual(reopened.binary(.antigravity), paths["antigravity"])
        reopened.setPath(nil, for:.cursor)
        XCTAssertEqual(reopened.binary(.cursor), paths["cursor"])
        try fm.setAttributes([.posixPermissions: 0o720], ofItemAtPath: try XCTUnwrap(paths["cursor"]))
        XCTAssertNil(reopened.binary(.cursor))
    }

    func testInvalidPathNeverFallsThroughAndDoesNotDisableOtherFields() throws {
        for path in ["", "codex", "./codex", "$HOME/bin/codex", "/bin/sh", "/tmp/codex --help", "/tmp/\u{0}/codex"] {
            let input: Object = ["maxParallelJobs": 2, "cliPaths": ["codex":path]]
            let data = try JSONSerialization.data(withJSONObject: input)
            let config = LookoutConfiguration.parse(data)
            XCTAssertNil(config.issue)
            XCTAssertEqual(config.maxParallelJobs, 2)
            XCTAssertNil(config.binary(.codex, preference:nil))
        }
    }

    @MainActor func testLimitAppliesToNewAndResumedSessionsButNotAnActiveFollowUp() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let config = parse(#"{"maxParallelJobs":1}"#)
        let desk = Desk(defaults:env.defaults, history:nil, configuration:config)
        defer { desk.shutdown() }
        var sessions = [DeskAgent]()
        desk.sessionFactory = { engine, path, emit in
            let agent = DeskAgent(engine, path, emit)
            sessions.append(agent)
            return agent
        }
        desk.start(.codex, text:"第一项")
        let first = try XCTUnwrap(sessions.first)
        first.emit(.ready("session-A"))
        first.emit(.started)
        XCTAssertEqual(desk.start(.antigravity, text:"第二项"), config.limitMessage)
        desk.send(1, "继续")
        XCTAssertEqual(first.messages, ["继续"])
        first.emit(.done("已完成"))
        try env.folder("second")
        desk.workspace = env.desk.workspace
        desk.start(.antigravity, text:"第二项")
        let second = try XCTUnwrap(sessions.dropFirst().first)
        second.emit(.ready("session-B"))
        second.emit(.started)
        XCTAssertEqual(desk.send(1, "重新开始"), config.limitMessage)
        XCTAssertEqual(first.messages, ["继续"])
        second.emit(.done("已完成"))
        desk.send(1, "重新开始")
        XCTAssertEqual(first.messages, ["继续", "重新开始"])
    }
}
