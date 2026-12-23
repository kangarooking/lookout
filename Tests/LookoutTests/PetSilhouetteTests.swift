import Metal
import simd
import XCTest
@testable import Lookout

final class PetSilhouetteTests: XCTestCase {
    private func original() throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("Resources/Kangaroo.rig"), options: .mappedIfSafe)
    }

    func testTransparentGapsAndAnimatedGlove() throws {
        let data = try original()
        let mesh = try RooMesh(data: data)
        let shape = PetSilhouette(mesh: mesh, data: data)
        for (x, y) in [(0.0, 0.0), (0, 1), (1, 0), (1, 1), (0.6, 0.87), (0.8, 0.37), (0.62, 0.14)] {
            XCTAssertFalse(shape.contains(x: x, y: y), "\(x), \(y)")
        }
        XCTAssertFalse(shape.contains(x: .nan, y: 0.5))
        XCTAssertTrue(shape.contains(x: 0.62, y: 0.74)) // face
        XCTAssertTrue(shape.contains(x: 0.50, y: 0.38)) // torso
        XCTAssertTrue(shape.contains(x: 0.20, y: 0.20)) // tail
        XCTAssertTrue(shape.contains(x: 0.80, y: 0.60)) // upper glove
        var frame = RooFrame()
        var translated = matrix_identity_float4x4
        translated.columns.3.y = -720
        frame.matrices["GloveHigh"] = translated
        XCTAssertFalse(shape.contains(x: 0.8, y: 0.6, frame: frame))
        XCTAssertTrue(shape.contains(x: 0.8, y: 0.8, frame: frame))
    }

    func testPointerMatchesMetalSurfaceInMotion() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let data = try original()
        let renderer = try RooRenderer(data: data)
        let shape = PetSilhouette(mesh: renderer.mesh, data: data)
        var actor = RooAnimator()
        let side = 256
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: side,
                                                            height: side, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = [.renderTarget]
        let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor: desc))
        var pixels = [UInt32](repeating: 0, count: side * side)
        let lip = LipPose(open: 0.91, round: 0.54, wide: 0.03)
        for mood in [PetMood.speaking, .listening, .success, .greeting] {
            let pose = PetPose(time: 1, mood: mood, elapsed: 0.56, lip: lip)
            let frame = actor.sample(pose, parts: renderer.mesh.parts)
            XCTAssertTrue(renderer.render(frame, into: texture))
            texture.getBytes(&pixels, bytesPerRow: side * 4, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
            for y in stride(from: 2, to: side, by: 11) {
                for x in stride(from: 2, to: side, by: 11) {
                    let alpha = pixels[y * side + x] >> 24
                    guard alpha == 255 || alpha < 100 else { continue } // skip partially covered edges
                    let hit = shape.contains(x: (Double(x) + 0.5) / Double(side),
                                             y: 1 - (Double(y) + 0.5) / Double(side), frame: frame)
                    XCTAssertEqual(hit, alpha == 255, "\(mood) at \(x),\(y)")
                }
            }
        }
    }
}
