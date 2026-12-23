import AppKit
import XCTest
@testable import Lookout

final class PetPlacementTests: XCTestCase {
    func testScaleIsContinuousAnchoredAndBoundedAcrossDisplays() {
        let screen = NSRect(x:-1536, y:38, width:1536, height:964)
        let start = NSRect(x:-1100, y:401, width:208, height:208)
        let point = NSPoint(x:start.midX+24, y:start.midY+35)
        let scaled = PetPlacement.scaled(start, by:1.1, around:point, in:screen)
        XCTAssertEqual(scaled.width, 229)
        XCTAssertEqual((point.x-start.minX)/start.width, (point.x-scaled.minX)/scaled.width, accuracy:0.003)
        XCTAssertEqual((point.y-start.minY)/start.height, (point.y-scaled.minY)/scaled.height, accuracy:0.003)
        for amount in [0.001, 0.5, 1.2, 6, Double.greatestFiniteMagnitude] {
            let frame = PetPlacement.scaled(start, by:amount, around:point, in:screen)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertEqual(frame.width, frame.height)
            XCTAssertTrue((64...964).contains(frame.width))
        }
        XCTAssertEqual(PetPlacement.scaled(start, by:.nan, around:point, in:screen), start)
    }

    @MainActor func testSettingsPersistArbitrarySizesAndCaptionSwitch() {
        let name = "LookoutPetTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        let pet = PetWindow(defaults:defaults)
        XCTAssertTrue(pet.captions)
        XCTAssertEqual(pet.size,208)
        pet.size = 237
        pet.captions = false
        let next = PetWindow(defaults:defaults)
        XCTAssertEqual(next.size,237)
        XCTAssertFalse(next.captions)
    }

    @MainActor func testCaptionIsOnScreenAndPointsToTheHead() {
        for screen in [NSRect(x:0,y:64,width:1280,height:720), NSRect(x:-1920,y:0,width:1920,height:1050)] {
            for n in [64, 208, 413, 700, 1040] {
                for x in [screen.minX, screen.midX, screen.maxX] {
                    for y in [screen.minY, screen.midY, screen.maxY] {
                        let pet = PetPlacement.fitted(size:n,centre:NSPoint(x:x,y:y),in:screen)
                        for phrase in ["…","一轮清月落人间。","这是一段故意写得比较长的中文回复。","Checking Swift code","Hello！新任务要点 👩🏾‍💻"] {
                            let item = BalloonDrawing(phrase:phrase, pet:pet, screen:screen)
                            XCTAssertTrue(screen.contains(item.frame))
                            XCTAssertTrue(item.body.contains(item.textArea))
                            XCTAssertFalse(item.body.contains(item.tip))
                            if y == screen.maxY { XCTAssertTrue(item.side) }
                            if !item.side {
                                XCTAssertGreaterThan(item.frame.minY + item.tip.y, pet.minY + pet.height*0.93)
                            }
                        }
                    }
                }
            }
        }
    }
    @MainActor func testPreviewPages() {
        XCTAssertNil(PetWindow.poem(at:0))
        XCTAssertEqual(PetWindow.poem(at:0.5),"晚风拂散云间雾，")
        XCTAssertEqual(PetWindow.poem(at:2.16),"一轮清月落人间。")
        XCTAssertNil(PetWindow.poem(at:4.24))
    }
}
