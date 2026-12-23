import Foundation
import XCTest
@testable import Lookout

final class EnglishAddressTests: XCTestCase {
    private let pairs: [(Engine, String, String)] = [
        (.codex, "康德", "Cotex"), (.codex, "Cadence", "Condux"),
        (.codex, "Cody X", "Codex"), (.claude, "Clot Code", "CloCo"),
        (.antigravity, "Anti Gravitie", "Antigravity"),
        (.opencode, "Open Coat", "Opencoate"), (.cursor, "Crser", "Kersir"),
        (.muse, "慕斯", "Muse"), (.grokbot, "Grock", "Grok Bot")
    ]

    func testSecondReadingMustAgreeInTheNameSlot() throws {
        for (engine, cloud, local) in pairs {
            let text = "请你给 \(cloud) 派个任务。"
            let c = try XCTUnwrap(EnglishAddress.candidate(in:text), text)
            XCTAssertEqual(c.engine, engine)
            XCTAssertTrue(c.needsEvidence)
            XCTAssertEqual(c.corrected, "请你给 \(engine.name) 派个任务。")
            XCTAssertTrue(EnglishAddress.corroborates(c, local:"请给 \(local) 派个任务。"), text)
            for other in Engine.allCases where other != engine {
                XCTAssertFalse(EnglishAddress.corroborates(c, local:"给 \(other.name) 派个活"))
            }
            for bad in ["介绍\(local)", "给\(local)取消任务", "给\(local)派个任务，先别做", "给\(local)和 Cursor 派活", "让 Code 写报告", "请你给康德派个任务"] {
                XCTAssertFalse(EnglishAddress.corroborates(c, local:bad), bad)
            }
            XCTAssertEqual(DispatchIntent.parse(VoiceRules.clean(c.corrected)), .needsTask(engine))
            XCTAssertEqual(DispatchIntent.parse(VoiceRules.clean(text), after:.cursor), .notAnOrder)
            XCTAssertEqual(MossTranscript.revision(cloud, previous:engine.name), engine.name)
        }
    }

    func testBareNearMatchRequiresIndependentWholeName() throws {
        for (engine, cloud, _) in pairs {
            let candidate = try XCTUnwrap(EnglishAddress.candidate(in:cloud, includeBare:true))
            XCTAssertTrue(candidate.needsEvidence)
            XCTAssertEqual(candidate.corrected, engine.name)
            XCTAssertTrue(EnglishAddress.corroborates(candidate,local:engine.name))
            XCTAssertFalse(EnglishAddress.corroborates(candidate,local:cloud))
            XCTAssertFalse(EnglishAddress.corroborates(candidate,local:"让 " + engine.name + " 画龙"))
            XCTAssertFalse(EnglishAddress.corroborates(candidate,local:"取消 " + engine.name))
        }
    }

    func testUnsafeOrIncompleteNamesCannotInventAnOrder() {
        for text in ["康德是谁", "康德", "给 Claude 和 Codex 派活", "给 Code 派活", "让 Open 写报告",
                     "别给 Cody X 派活", "让 Cadence 取消任务", "告诉 Crser 改成蓝色",
                     "给 Cloud 派活", "让康德和 Cursor 写诗", "给 Cortext 派活", "给 Gemini CLI 派活",
                     "给康德派个活，先别做", "让 Cotex 写�文件", "让 Codex 分析 Cortex M4"] {
            XCTAssertNil(EnglishAddress.candidate(in:text), text)
        }
        for text in ["让克劳德口袋派个活", "让克劳德扣派个活"] {
            XCTAssertEqual(DispatchIntent.parse(VoiceRules.clean(text), after:.cursor), .notAnOrder)
        }
        for engine in Engine.allCases {
            XCTAssertFalse(EnglishAddress.possibleUnclearRecipient(VoiceRules.clean("给 \(engine.name) 补充，改成蓝色")))
        }
        XCTAssertTrue(EnglishAddress.possibleUnclearRecipient(VoiceRules.clean("告诉 Cortex 改成蓝色")))
        XCTAssertFalse(EnglishAddress.possibleUnclearRecipient(VoiceRules.clean("给克劳德扣德补充，改成绿色")))
    }

    func testOnlyReplaceTheAddress() throws {
        let original = "那你让 Cody X 写 My  Docs/Cody X/a+b.swift，保留标点。"
        let c = try XCTUnwrap(EnglishAddress.candidate(in:original))
        XCTAssertEqual(c.corrected, "那你让 Codex 写 My  Docs/Cody X/a+b.swift，保留标点。")
        let damaged = try XCTUnwrap(EnglishAddress.candidate(in:"请你给康德 � �派个任务。"))
        XCTAssertTrue(damaged.needsEvidence)
        XCTAssertEqual(damaged.corrected, "请你给Codex 派个任务。")
    }

    func testDesktopHomophonesCannotAuthorizeOrdinaryWordsOrNonOrders() throws {
        for text in ["慕斯蛋糕怎么做","介绍谬斯","Museum 有什么展览","Grok 是什么",
                     "Grok Bot 停止任务","给格洛克补充要求","Grokbotany 帮我写个例子"] {
            XCTAssertNil(EnglishAddress.candidate(in:text,includeBare:true),text)
        }
        let choice = try XCTUnwrap(EnglishAddress.candidate(in:"让慕斯帮我写一个慕斯蛋糕的配方"))
        XCTAssertEqual(choice.corrected,"让Muse帮我写一个慕斯蛋糕的配方")
        XCTAssertFalse(EnglishAddress.corroborates(choice,local:"让慕斯帮我写配方"))
        XCTAssertTrue(EnglishAddress.corroborates(choice,local:"让 Muse 帮我写配方"))
    }

    func testNameAudioCappedAndCleared() {
        var window = NameAudioWindow()
        window.receive(Data(count:639))
        for i in 0..<80 { window.receive(Data(repeating:UInt8(i), count:640)) }
        window.begin()
        for _ in 0..<300 { window.receive(Data(repeating:251, count:640)) }
        let data = window.finish()
        XCTAssertEqual(data.count, 160000)
        XCTAssertEqual(data.first, 30)
        XCTAssertEqual(data.last, 251)
        window.begin()
        XCTAssertTrue(window.finish().isEmpty)
    }
}

extension EnglishAddressTests {
    func testEmptySlotOnlyRestoredForSetupWithFullName() throws {
        for engine in Engine.allCases {
            let c = try XCTUnwrap(EnglishAddress.restoreSetup("请你给派个任务。", local:"请你给 \(engine.name) 派个任务。"))
            XCTAssertEqual(c.corrected, "请你给 \(engine.name) 派个任务。")
            XCTAssertEqual(c.engine, engine)
        }
        XCTAssertEqual(EnglishAddress.restoreSetup("请你给派个任务。", local:"请你给 Antigravity快个任务。")?.engine, .antigravity)
        XCTAssertNil(EnglishAddress.restoreSetup("请你给快个任务。", local:"请你给 Antigravity快个任务。"))
        let local = "请你给 Codex 派个任务"
        for raw in ["请你给派个任务，画一条龙", "请你给 Gemini 派个任务", "让他写诗", "请你给派个活", "别给派个任务"] {
            XCTAssertNil(EnglishAddress.restoreSetup(raw, local:local))
        }
        for reading in ["给 Cotex 派个任务", "给 Code 派个任务", "给 Codex 派个任务，画一条龙",
                        "给 Cursor 和 Codex 派个任务", "先别给 Codex 派个任务"] {
            XCTAssertNil(EnglishAddress.restoreSetup("请你给派个任务", local:reading))
        }
    }
}
