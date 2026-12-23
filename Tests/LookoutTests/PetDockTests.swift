import simd
import AppKit
import Metal
import XCTest
@testable import Lookout

final class PetDockTests: XCTestCase {
    private let screens = [
        NSRect(x:0,y:0,width:1440,height:870),
        NSRect(x:-1024,y:30,width:1024,height:720),
        NSRect(x:1440,y:-480,width:850,height:1280)
    ]

    func testDragSnapHysteresisAndResizeOnMultipleDisplays() {
        for screen in screens {
            var r = PetPlacement.fitted(size:208, centre:nil, in:screen)
            XCTAssertFalse(PetPlacement.snapsRight(r, in:screen, pinned:false))
            r.origin.x += 15
            XCTAssertTrue(PetPlacement.snapsRight(r, in:screen, pinned:false))
            r.origin.x -= 14
            XCTAssertTrue(PetPlacement.snapsRight(r, in:screen, pinned:true))
            r.origin.x -= 12
            XCTAssertFalse(PetPlacement.snapsRight(r, in:screen, pinned:true))
            for proposed in [30, 208, 520, 2400] {
                for y in [screen.minY-10, screen.midY, screen.maxY+50] {
                    let frame = PetPlacement.docked(size:proposed,y:y,in:screen)
                    XCTAssertEqual(frame.maxX, screen.maxX)
                    XCTAssertTrue(screen.contains(frame))
                    XCTAssertEqual(frame.width, frame.height)
                    for dock in [0.0, 0.1, 0.5, 0.9, 1.0] {
                        let body = PetPlacement.visibleBody(frame,dock:dock)
                        XCTAssertEqual(body.maxX, screen.maxX, accuracy:0.001)
                        XCTAssertTrue(screen.insetBy(dx:-1,dy:-1).contains(body))
                    }
                }
            }
        }
    }

    @MainActor func testSizeAndPinPersistWithoutChangingFreePositionOrOpeningAWindow() {
        let suite = "PetDockTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let centre = NSStringFromPoint(NSPoint(x:302,y:452))
        defaults.set(centre,forKey:"pet.centre")
        let first = PetWindow(defaults:defaults)
        XCTAssertFalse(first.pinned)
        first.togglePin()
        first.resize(larger:true)
        XCTAssertGreaterThan(first.size,208)
        let second = PetWindow(defaults:defaults)
        XCTAssertTrue(second.pinned)
        XCTAssertEqual(second.size,first.size)
        second.togglePin()
        XCTAssertFalse(second.pinned)
        XCTAssertEqual(defaults.string(forKey:"pet.centre"),centre)
        second.resetPosition()
        XCTAssertNil(defaults.string(forKey:"pet.centre"))
        XCTAssertNil(defaults.string(forKey:"pet.dockCentre"))
        for _ in 0..<50 { second.resize(larger:false) }
        XCTAssertEqual(second.size,PetPlacement.minimum)
        for _ in 0..<50 { second.resize(larger:true) }
        XCTAssertEqual(second.size,second.maximum)
    }

    @MainActor func testHoverBarAvoidsBalloonsAtCorners() {
        for screen in screens {
            for proposed in [64, 208, 300] {
                for y in [screen.minY,screen.midY,screen.maxY] {
                    let frame = PetPlacement.docked(size:proposed,y:y,in:screen)
                    for dock in [0.0,1.0] {
                        let body = PetPlacement.visibleBody(frame,dock:dock)
                        let balloon = BalloonDrawing(phrase:"刚收到你的任务。",pet:body,screen:screen)
                        let controls = PetPlacement.controls(for:body,bar:PetShortcuts.extent,in:screen,avoiding:balloon.frame)
                        XCTAssertTrue(screen.contains(controls))
                        XCTAssertFalse(balloon.frame.intersects(controls))
                        XCTAssertFalse(body.intersects(controls))
                    }
                }
            }
        }
    }

    func testDwellAndCrossingTransparentSpaceDoNotTriggerActions() {
        var hover = PetHover()
        func sample(_ t: Double, body: Bool = false, bar: Bool = false, blocked: Bool = false) -> Bool {
            hover.update(overBody:body,overBar:bar,blocked:blocked,time:t)
        }
        XCTAssertFalse(sample(0, body:true))
        XCTAssertFalse(sample(0.1, body:true))
        XCTAssertFalse(sample(0.2))
        XCTAssertFalse(sample(1, body:true))
        XCTAssertTrue(sample(1.3, body:true))
        XCTAssertTrue(sample(1.65))
        XCTAssertTrue(sample(1.9, bar:true))
        XCTAssertTrue(sample(2.4))
        XCTAssertFalse(sample(2.7))
        XCTAssertFalse(sample(3,body:true))
        XCTAssertTrue(sample(3.3,body:true))
        XCTAssertFalse(sample(3.4,body:true,blocked:true))
        XCTAssertFalse(sample(3.5,bar:true))
    }

    @MainActor func testOffscreenShortcutButtonsHaveDistinctActionsAndNeverStartOnHover() async throws {
        _ = NSApplication.shared
        let parent = NSPanel(contentRect:.init(x:0,y:0,width:208,height:208),
                             styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let controls = PetShortcuts(pet:parent)
        var actions = [PetShortcut]()
        controls.perform = { item, _ in actions.append(item) }
        let state = PetShortcut.State(listening:false,hasKey:true,canSilence:false,pending:false,pinned:false,
                                      smaller:true,larger:true,light:false)
        controls.configure(state)
        XCTAssertTrue(actions.isEmpty)
        XCTAssertFalse(controls.canBecomeKey)
        XCTAssertFalse(controls.isVisible)
        let container = try XCTUnwrap(controls.contentView)
        let items = container.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(items.count,PetShortcut.allCases.count)
        for (item,button) in zip(PetShortcut.allCases,items) {
            XCTAssertNotNil(button.image)
            XCTAssertEqual(button.accessibilityLabel(),item.details(state).label)
            XCTAssertTrue(container.bounds.contains(button.frame))
            XCTAssertTrue(button.acceptsFirstMouse(for:nil))
            button.performClick(nil)
        }
        XCTAssertEqual(actions,[.listen,.write,.tasks,.smaller,.larger,.pin])
        controls.configure(.init(listening:true,hasKey:true,canSilence:true,pending:true,pinned:true,
                                 smaller:false,larger:true,light:true))
        XCTAssertEqual(items.first?.accessibilityLabel(),"结束监听")
        XCTAssertEqual(items.last?.accessibilityLabel(),"还原桌宠")
        XCTAssertEqual(items[1].isEnabled,true)
        XCTAssertFalse(items[4].isEnabled)
        XCTAssertFalse(controls.isVisible)
    }

    func testDockedPoseKeepsLipsAndVisibleHitAreaOnMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf:root.appendingPathComponent("Resources/Kangaroo.rig"))
        let renderer = try RooRenderer(data:data)
        let side = 256
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:side,height:side,mipmapped:false)
        desc.storageMode = .shared
        desc.usage = [.renderTarget]
        let target = try XCTUnwrap(renderer.device.makeTexture(descriptor:desc))
        var pixels = [UInt32](repeating:0,count:side*side)
        var animator = RooAnimator()
        for mood in [PetMood.idle,.speaking,.listening,.success,.question] {
            var frame = RooFrame()
            for i in 0..<15 {
                frame = animator.sample(.init(time:Double(i)/30,mood:mood,elapsed:Double(i)/30,
                                              lip:.init(open:0.8, round:0.3, wide:0.1),dock:1),parts:renderer.mesh.parts)
            }
            XCTAssertEqual(frame.weights.x, mood == .speaking ? 0.8 : 0)
            for joint in ["Chin","Mouth","LidLeft","LidRight"] {
                XCTAssertTrue(simd_equal(try XCTUnwrap(frame.matrices["Head"]),try XCTUnwrap(frame.matrices[joint])))
            }
            XCTAssertTrue(renderer.render(frame,into:target))
            target.getBytes(&pixels,bytesPerRow:side*4,from:MTLRegionMake2D(0,0,side,side),mipmapLevel:0)
            XCTAssertGreaterThan(pixels.filter { $0 >> 24 == 255 }.count,3500)
            for y in stride(from:2,to:side,by:9) {
                for x in stride(from:2,to:side,by:9) {
                    let a = pixels[y*side+x] >> 24
                    if x < side/2 { XCTAssertEqual(a,0,"No feet or shadows in hidden region") }
                    guard a == 255 || a == 0 else { continue }
                    XCTAssertEqual(renderer.silhouette.contains(x:(Double(x)+0.5)/Double(side),
                                                               y:1-(Double(y)+0.5)/Double(side),frame:frame),
                                   a == 255, "\(mood) at \(x),\(y)")
                }
            }
        }
    }
}
