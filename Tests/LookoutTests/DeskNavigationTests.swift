import XCTest
@testable import Lookout

final class DeskNavigationTests: XCTestCase {
    @MainActor func testVoiceComposeTaskListAndDetail() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let desk = env.desk
        XCTAssertEqual(desk.page, .voice)
        desk.newTask()
        XCTAssertEqual(desk.page, .compose)
        XCTAssertNil(desk.selected)
        desk.showVoice()
        XCTAssertEqual(desk.page, .voice)
        _ = try env.run(.codex, "A")
        desk.showTasks()
        XCTAssertEqual(desk.page, .tasks)
        XCTAssertNil(desk.selected)
        XCTAssertNil(desk.current)
        desk.showVoice()
        desk.focus(1)
        XCTAssertEqual(desk.page, .tasks)
        XCTAssertEqual(desk.current?.id, 1)
        desk.newTask(.antigravity)
        XCTAssertEqual(desk.page, .compose)
        XCTAssertEqual(desk.agent, .antigravity)
        XCTAssertNil(desk.selected)
    }

    @MainActor func testDraftsFollowJobIDsAndStaySeparateFromNewTasks() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        // Two sessions on the same engine, with IDs unrelated to their row positions.
        env.defaults.set(40, forKey: "lastJob")
        _ = try env.run(.codex, "A")
        _ = try env.run(.codex, "B")
        let desk = env.desk
        desk.newTask()
        desk.draft = "新任务的草稿"
        desk.focus(41)
        XCTAssertEqual(desk.selected, 41)
        XCTAssertEqual(desk.draft, "")
        desk.draft = "第一项的补充"
        for invalidID in [0, 99] {
            desk.focus(invalidID)
            XCTAssertEqual(desk.selected, 41)
            XCTAssertEqual(desk.draft, "第一项的补充")
        }
        desk.focus(42)
        XCTAssertEqual(desk.selected, 42)
        XCTAssertEqual(desk.draft, "")
        desk.draft = "第二项的补充"
        desk.showVoice()
        desk.showTasks()
        desk.focus(41)
        XCTAssertEqual(desk.draft, "第一项的补充")
        desk.newTask()
        XCTAssertEqual(desk.draft, "新任务的草稿")
        desk.focus(42)
        XCTAssertEqual(desk.draft, "第二项的补充")
        XCTAssertTrue(env.agents.allSatisfy { $0.messages.isEmpty })
    }

    @MainActor func testVoiceOrdersLeaveVoicePageAndUnsentTextInPlace() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let desk = env.desk
        env.connect()
        try env.folder("spoken-first")
        env.say("让 Codex 帮我画一条龙")
        env.tool("start_job", ["agent": "codex", "task": "画一条龙"])
        XCTAssertEqual(env.agents.map(\.engine), [.codex])
        XCTAssertEqual(desk.page, .voice)

        desk.newTask(.codex)
        desk.draft = "还没写完的文字要求"
        try env.folder("spoken-second")
        env.say("让 Antigravity 写一份测试清单")
        env.tool("start_job", ["agent": "antigravity", "task": "写一份测试清单"])
        XCTAssertEqual(env.agents.map(\.engine), [.codex, .antigravity])
        XCTAssertEqual(desk.page, .compose)
        XCTAssertNil(desk.selected)
        XCTAssertEqual(desk.agent, .codex)
        XCTAssertEqual(desk.draft, "还没写完的文字要求")

        desk.focus(1)
        desk.draft = "只补充给一号"
        try env.folder("spoken-third")
        desk.start(.codex, text: "另画一朵云", fromVoice: true)
        XCTAssertEqual(env.agents.count, 3)
        XCTAssertEqual(desk.page, .tasks)
        XCTAssertEqual(desk.selected, 1)
        XCTAssertEqual(desk.draft, "只补充给一号")
    }

    @MainActor func testSubmittedTaskAndFollowUpNeverResurfaceAsDrafts() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let desk = env.desk
        desk.newTask(.codex)
        desk.draft = "画一条龙"
        desk.showVoice()
        desk.newTask()
        desk.submit()
        let agent = try XCTUnwrap(env.agents.first)
        XCTAssertEqual(agent.prompts, ["画一条龙"])
        XCTAssertEqual(desk.current?.id, 1)
        XCTAssertEqual(desk.draft, "")
        agent.emit(.started)
        desk.newTask()
        XCTAssertEqual(desk.draft, "")
        desk.focus(1)
        desk.draft = "保存成 SVG"
        desk.showTasks()
        desk.focus(1)
        desk.submit()
        XCTAssertEqual(agent.messages, ["保存成 SVG"])
        desk.showVoice()
        desk.focus(1)
        XCTAssertEqual(desk.draft, "")
    }

    @MainActor func testRejectedFollowUpRemainsWithItsJob() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let agent = try env.run(.codex, "A")
        agent.ask("palette")
        let desk = env.desk
        desk.focus(1)
        desk.draft = "再加一朵云"
        desk.submit()
        XCTAssertTrue(agent.messages.isEmpty)
        desk.showTasks()
        desk.focus(1)
        XCTAssertEqual(desk.draft, "再加一朵云")
    }

    @MainActor func testPendingQuestionsAndApprovalsOutrankNewerActivity() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let first = try env.run(.codex, "A")
        first.ask("palette")
        let second = try env.run(.antigravity, "B")
        let finished = try env.run(.codex, "C")
        finished.emit(.done("已经完成"))
        let desk = env.desk
        XCTAssertEqual(desk.orderedJobs.first?.id, 1)
        second.ask("approval", permission: true)
        desk.answer(try XCTUnwrap(desk.pending(1).first), "蓝色")
        first.emit(.progress("继续绘图"))
        XCTAssertTrue(desk.pending(1).isEmpty)
        XCTAssertEqual(desk.orderedJobs.first?.id, 2)
        XCTAssertEqual(desk.orderedJobs.map(\.id).sorted(), [1, 2, 3])
    }
}
