import XCTest
@testable import Lookout

final class SpokenReportTests: XCTestCase {
    private let sentence = "画好了一条云中青龙，已保存为 SVG 文件"

    @MainActor func testEachEngineSpeaksAndCaptionsTheSameSummaryAndKeepsTheLink() async throws {
        for engine in Engine.allCases {
            let probe = MossProbe(), voice = await probe.openVoice()
            let env = try DeskFixture(voice: voice)
            defer { env.cleanUp() }
            env.connect()
            let agent = try env.run(engine, "dragon")
            let report = sentence + "：  [下载龙的 SVG](./dragon.svg)"
            agent.emit(.delta(report))
            agent.emit(.done(engine == .codex ? "" : report))
            XCTAssertEqual(env.desk.current?.result, report)
            let response = try XCTUnwrap(probe.sent.last?["response"] as? Object)
            XCTAssertNil(response["speech"])
            let instructions = try XCTUnwrap(response["instructions"] as? String)
            XCTAssertTrue(instructions.contains("1号 \(engine.name) 本轮结束。它报告，" + sentence + "。"))
            XCTAssertFalse(instructions.contains("dragon.svg"))
            let speech = "\(engine.name) 画好了云中青龙，SVG 文件已经保存。"
            probe.reply("response.created", ["client_event_id":probe.currentID])
            probe.reply("output.transcript.updated",["text":speech])
            probe.chunk("1")
            probe.reply("output.transcript.done",["text":speech])
            probe.reply("response.audio.done")
            probe.position = (191_999, 192_000)
            XCTAssertEqual(voice.petCaption, SpokenCaption.split(speech).last?.text)
            XCTAssertTrue(env.tool("get_result", ["job":"1"]).hasSuffix(sentence + "。"))
        }
    }

    func testAttachmentsAndPathsWithSpacesAndBalancedParentheses() {
        for tail in ["[下载龙的 SVG](./dragon.svg)", "[图](/Users/example/设计 草稿/龙 (v2 (终)).svg)",
                     "[图](<~/Documents/青龙 图 (2).svg>)", #"[图](../图 \(2\).svg)"#,
                     "![图](file:///tmp/青龙%20(3).svg)", "[图](sandbox:/mnt/data/dragon.svg)",
                     "/Users/example/设计 资料/青龙 (3).svg", "`~/Pictures/青龙 (1).svg`",
                     "\n- [原图](./dragon.svg)\n- [预览](./preview.png)"] {
            XCTAssertEqual(SpokenReport.text(sentence + "：  " + tail), sentence + "。", tail)
        }
    }

    func testOnlyFilesAndMeaningfulWebLinks() {
        XCTAssertEqual(SpokenReport.text("[下载](./图.svg)"), "文件链接请在任务详情中查看。")
        XCTAssertEqual(SpokenReport.text("![预览](./图.png)\n[下载](./图.svg)"), "文件链接请在任务详情中查看。")
        XCTAssertEqual(SpokenReport.text("参阅[安装步骤](https://example.org/document(a))，还需重启。"),
                       "参阅安装步骤，还需重启。")
        XCTAssertEqual(SpokenReport.text("已完成。\n\n[下载](./图.svg)。仍需验收。"), "已完成。仍需验收。")
        XCTAssertEqual(SpokenReport.text("已完成：\n[下载](./图.svg)\n请核对。"), "已完成。\n请核对。")
        XCTAssertEqual(SpokenReport.text("见 https://example.org/说明。仍需验收。"), "见 链接。仍需验收。")
        XCTAssertEqual(SpokenReport.text("  \n "), "")
    }

    @MainActor func testFormatBeforeTruncationWithoutTouchingApprovalsOrCode() throws {
        let env = try DeskFixture()
        defer { env.cleanUp() }
        let path = String(repeating: "subfolder/", count: 30)
        let report = "已完成：[下载](/tmp/" + path + "图.svg)。仍需手动验收。"
        XCTAssertEqual(env.desk.snippet(report, 130, result: true), "已完成。仍需手动验收。")
        let code = "运行 `arr[i](x)`。```\n[不要读](./a.txt)\n```"
        XCTAssertEqual(env.desk.snippet(code, 130, result: true), "运行 `arr[i](x)`。（代码略）")
        let operation = "[检查](./a.txt)"
        let agent = try env.run(.claude, "approval")
        agent.emit(.pending(Pending(id: "read", kind: .permission, title: "确认操作？",
                                    detail: operation, options: [], voiceSafe: true)))
        XCTAssertTrue(try XCTUnwrap(env.desk.tickets.first).spoken.contains(operation))
    }
}
