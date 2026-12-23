import XCTest
@testable import Lookout
/// Opt in explicitly. Uses configured CLI accounts and their normal usage allowance.
/// No personal files are supplied. Every approval request is refused.
/// LOOKOUT_LIVE_TEST=files adds two tiny writes inside unique disposable folders.
final class LiveAgentTests: XCTestCase {
    @MainActor func testRealCLIReply() async throws {
        let mode = ProcessInfo.processInfo.environment["LOOKOUT_LIVE_TEST"]
        guard mode == "1" || mode == "files" else {
            throw XCTSkip("需要 LOOKOUT_LIVE_TEST=1，测试会使用已登录 Agent 的额度")
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("lookout-qa-" + UUID().uuidString)
        try Paths.makeFolder(base)
        defer { try? FileManager.default.removeItem(at:base) }
        let config = "lookout.live.test." + UUID().uuidString
        let prefs = UserDefaults(suiteName:config)!
        defer { prefs.removePersistentDomain(forName:config) }
        let desk = Desk(defaults:prefs,history:nil)
        defer { desk.shutdown() }
        if mode == "files" { desk.voice.onState?("正在聆听", true) }
        let names = ProcessInfo.processInfo.environment["LOOKOUT_LIVE_AGENTS"] ?? "codex,antigravity"
        let engines = try names.split(separator:",").map { try XCTUnwrap(Engine(rawValue:String($0))) }
        XCTAssertFalse(engines.isEmpty)
        guard !engines.isEmpty, Set(engines).count == engines.count else { return XCTFail("需要不重复的目标列表") }
        for engine in engines {
            let d = base.appendingPathComponent(engine.rawValue)
            try Paths.makeFolder(d)
            desk.workspace = Paths.normalize(d.path)
            let token = "READY-" + engine.rawValue.uppercased()
            let receipt: String
            if mode == "files" {
                let text = "创建一个名为 receipt.txt 的文件，只写入 \(token)，在当前空目录里使用内置文件编辑功能。不要执行命令、连接网络或访问其他目录。完成后只回复 \(token)。"
                desk.voice.onUserBegan?()
                desk.voice.onTranscript?("让 \(engine.name) " + text, true)
                receipt = desk.tool("start_job", ["agent": engine.rawValue, "task":text])
            } else {
                receipt = desk.start(engine,text:"Protocol connectivity test. Reply with exactly \(token) and nothing else. Do not use tools, read files or change anything.")
            }
            print("Testing",engine.name,receipt)
        }
        XCTAssertEqual(desk.jobs.count,engines.count)
        var reported: Set<Int> = []
        for _ in 0..<500 {
            for ticket in desk.tickets where !ticket.submitted { desk.answer(ticket,"deny") }
            for j in desk.jobs where !j.phase.live && !reported.contains(j.id) {
                reported.insert(j.id)
                let ok = j.result.contains("READY-" + j.engine.rawValue.uppercased())
                print("Reply",j.engine.name, j.phase.rawValue, ok ? "matched" : "missing",j.events.count)
                if j.phase == .failed { print("Agent error",scrub(String(j.latest.prefix(170)))) }
                XCTAssertEqual(j.phase,.done)
                XCTAssertTrue(ok)
                if mode == "files" {
                    let file = URL(fileURLWithPath:j.directory).appendingPathComponent("receipt.txt")
                    let contents = try? String(contentsOf:file, encoding:.utf8)
                    let expected = "READY-" + j.engine.rawValue.uppercased()
                    XCTAssertEqual(contents?.trimmingCharacters(in:.whitespacesAndNewlines),expected)
                    print("File check", j.engine.name, contents?.contains(expected) == true, "reported paths",j.files.count)
                }
            }
            if reported.count == desk.jobs.count { break }
            try await Task.sleep(for:.milliseconds(200))
        }
        XCTAssertEqual(reported.count,engines.count)
    }
}
