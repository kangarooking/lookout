import XCTest
@testable import Lookout

final class HeadlineDigestTests: XCTestCase {
    private let headlines = [
        "晨星研究所发布海洋测量模型",
        "山林软件新增语音速记功能",
        "海岸实验室公布设备测试进展",
        "小岭科技推出新版本",
        "长风计划更新研究数据",
        "联合课题组开放样本库",
        "气象台加入跨校项目"
    ]

    private func report(_ titles: [String]) -> String {
        titles.enumerated().map { i, title in
            """
            \(i + 1). **\(title)**

               第 \(i + 1) 个项目的补充说明。[原文](https://example.org/section/\(i))

               **背景：**更多信息见原文。
            """
        }.joined(separator:"\n\n")
    }

    func testHeadlinesBeforeLengthLimitAndWithoutCommentary() throws {
        let source = "截至昨晚，介绍如下。\n\n" + report(headlines) + "\n\n建议自行阅读原文。"
        let digest = try XCTUnwrap(SpokenReport.headlineDigest(source))
        XCTAssertEqual(digest, "共列出7条。" + headlines.prefix(3).joined(separator:"。") + "。其余见任务详情。")
        XCTAssertFalse(digest.contains("http"))
        XCTAssertFalse(digest.contains("建议"))
        XCTAssertLessThanOrEqual(digest.count, 130)
    }

    func testExplicitExcerptDoesNotClaimATotal() throws {
        let two = Array(headlines.prefix(2))
        let digest = try XCTUnwrap(SpokenReport.headlineDigest("整理了五条，以下节选。\n" + report(two)))
        XCTAssertEqual(digest, two.joined(separator:"。") + "。")
        XCTAssertNil(SpokenReport.headlineDigest(report([headlines[0], headlines[1] + "…"])))
    }

    func testShortReportPreservesQualificationsAndDoesNotInventDetail() throws {
        let source = report(["据报道，晨星研究所拟发布新报告。", "小岭科技有望推出新版本吗？"])
            .replacingOccurrences(of:"\n", with:"\r\n")
        XCTAssertEqual(SpokenReport.headlineDigest(source),
                       "共列出2条。据报道，晨星研究所拟发布新报告。小岭科技有望推出新版本吗？")
        XCTAssertNil(SpokenReport.headlineDigest("以下消息尚未证实。\n" + source))
        XCTAssertNil(SpokenReport.headlineDigest(source + "\n以上消息有待核实。"))
    }

    func testFallsBackToTwoWholeHeadlinesOrNone() throws {
        let source = report(headlines)
        let two = "共列出7条。" + headlines.prefix(2).joined(separator:"。") + "。其余见任务详情。"
        XCTAssertEqual(SpokenReport.headlineDigest(source, limit:two.count), two)
        for limit in [-1, 0, two.count - 1] {
            XCTAssertNil(SpokenReport.headlineDigest(source, limit:limit))
        }
    }

    func testDoesNotCountOrSpeakIncompleteAndMixedLists() {
        let pair = report(Array(headlines.prefix(2)))
        for source in [
            "", "已整理好文件，位置见详情。", report([headlines[0]]),
            report([headlines[0], headlines[0]]),
            pair.replacingOccurrences(of:"2. **", with:"3. **"),
            pair.replacingOccurrences(of:"2. **", with:"1. **"),
            pair + "\n3. **另一个项目发布新版本**",
            pair + "\n3. 没有标题的普通列表项",
            "1. **项目发布模型**\n2. **项目公布结果**",
            "~~~markdown\n" + pair + "\n~~~",
            report(["文章的目录", "编辑摘要说明"]),
            report(["先更新安装包", "再打开新版本"])
        ] { XCTAssertNil(SpokenReport.headlineDigest(source)) }
    }

    func testSensitiveOrActionableWordsAndLinksAreNotReadOut() {
        for suffix in ["[文章](https://example.org)", "www.example.org", "资料见 info@example.org",
                       "已隐藏的密钥", "〈已隐藏〉", "验证码 112233", "请先下载客户端",
                       "建议升级系统", "点击安装", "立即授权", "打开终端执行命令"] {
            XCTAssertNil(SpokenReport.headlineDigest(report([headlines[0], headlines[1] + "，" + suffix])))
        }
    }
}
