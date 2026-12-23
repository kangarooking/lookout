import XCTest
@testable import Lookout

final class PlaybackEchoTextTests: XCTestCase {
    func testEchoOfSpokenNumbersAndPunctuation() {
        let output = "3 号 Codex 完成了报告。北京时间 8 月 17 日上午 10:35 发布，2026 年第 20 期。"
        for phrase in ["报告。", "三号 code X 完成了", "北京时间八月十七日上午十点三十五",
                       "八月十七日下午十点", "二〇二六年第二十期", "ＣＯＤＥＸ，完成了。"] {
            XCTAssertTrue(PlaybackEchoText.matches(phrase, output: output), phrase)
        }
    }

    func testSmallInteriorErrorsOnly() {
        let output = "今天发布的模型支持中英文混合输入法。"
        for phrase in ["发布的新模型支持中文英文混合输入法", "模型支持中英混合输入", "模型支持中音文混合输入"] {
            XCTAssertTrue(PlaybackEchoText.matches(phrase, output: output), phrase)
        }
        for phrase in ["我想知道模型支持中英文吗", "先看中文混合输入", "中英文混合输入法呢",
                       "今天发布的模型支持中英文混合输入法再看看", "谁能告诉我今天发布的模型支持什么输入法"] {
            XCTAssertFalse(PlaybackEchoText.matches(phrase, output: output), phrase)
        }
    }

    func testCommandsAndQuestionsAreNotEchoEvenWhenQuoted() {
        for phrase in ["停", "等一下", "今天的新闻先别说", "嗯你继续", "让 Codex 帮我整理",
                       "Codex", "Open Code", "确认派给 Cursor", "今天的新闻？", "Stop!"] {
            XCTAssertFalse(PlaybackEchoText.matches(phrase, output:"上面有一句「\(phrase)」。"), phrase)
        }
    }

    func testRejectsShortCoincidencesAndLongRequests() {
        let summary = "近期展览值得关注的作品主要是油画和雕塑。"
        for phrase in ["", "……", "只要值得关注的雕塑", "主要新增", "电影节值得关注的议题", "画"] {
            XCTAssertFalse(PlaybackEchoText.matches(phrase, output: summary), phrase)
        }
        let long = String(repeating:"测试内容", count:200)
        XCTAssertFalse(PlaybackEchoText.matches(long + "改一下结尾", output:long))
        XCTAssertFalse(PlaybackEchoText.matches("正常说话", output:""))
    }
}
