import XCTest
import Metal
import simd
@testable import Lookout

final class PetTests: XCTestCase {
    private var folder: URL { URL(fileURLWithPath:#filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }
    func testClientVersionMatchesAppBundle() throws {
        let data = try Data(contentsOf: folder.appendingPathComponent("Resources/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        XCTAssertEqual(info?["CFBundleShortVersionString"] as? String, Engine.version)
    }
    private func original() throws -> Data {
        return try Data(contentsOf:folder.appendingPathComponent("Resources/Kangaroo.rig"),options:.mappedIfSafe)
    }
    func testAssetLayoutAndIncompletePackages() throws {
        let data = try original()
        let mesh = try RooMesh(data:data)
        XCTAssertEqual(mesh.parts.count,17)
        XCTAssertEqual(mesh.parts.map(\.count).reduce(0,+),170229)
        XCTAssertThrowsError(try RooMesh(data:Data(data.prefix(1024))))
        XCTAssertThrowsError(try RooMesh(data:Data(data.dropLast())))
        XCTAssertThrowsError(try RooMesh(data:Data("junk".utf8)))
    }
    func testStopClosesAtOnceUnderMotionAndKeepsJawAttached() throws {
        let mesh = try RooMesh(data:original())
        var actor = RooAnimator()
        let vowel = LipPose(open:0.87,round:0.62,wide:0.09)
        for mood in [PetMood.speaking,.listening,.speaking]+PetMood.allCases {
            for index in 0..<42 {
                let t=Double(index)/30
                let result=actor.sample(PetPose(time:t,mood:mood,elapsed:t,lip:vowel),parts:mesh.parts)
                XCTAssertEqual(result.weights.x,mood == .speaking ? 0.87 : 0,accuracy:0.00001)
                XCTAssertEqual(result.weights.y,mood == .speaking ? 0.62 : 0,accuracy:0.00001)
                let head=try XCTUnwrap(result.matrices["Head"])
                for name in ["Chin","Mouth","LidLeft","LidRight"] {
                    let other=try XCTUnwrap(result.matrices[name])
                    XCTAssertTrue(simd_equal(head,other))
                }
                for mat in result.matrices.values {
                    XCTAssertEqual(simd_determinant(mat),1,accuracy:0.00001)
                }
            }
        }
    }

    func testMetalAlphaAndMouthMovement() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try RooRenderer(data:original())
        let n=320
        let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,width:n,height:n,mipmapped:false)
        desc.storageMode = .shared
        desc.usage = [.renderTarget]
        let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor:desc))
        var actor = RooAnimator()
        func draw(_ lip:LipPose) -> [UInt32] {
            let frame = actor.sample(PetPose(time:0,mood:.speaking,elapsed:0,lip:lip),parts:renderer.mesh.parts,still:true)
            XCTAssertTrue(renderer.render(frame,into:texture))
            var result=[UInt32](repeating:0,count:n*n)
            texture.getBytes(&result,bytesPerRow:n*4,from:MTLRegionMake2D(0,0,n,n),mipmapLevel:0)
            return result
        }
        let rest=draw(.rest)
        let speech=draw(.init(open:0.95,round:0,wide:0))
        XCTAssertEqual(rest.first,0)
        XCTAssertGreaterThan(rest.filter { $0 >> 24 == 255 }.count,14500)
        let changed=rest.indices.filter { rest[$0] != speech[$0] }
        XCTAssertGreaterThan(changed.count,200)
        XCTAssertTrue(changed.allSatisfy { (80...146).contains($0/n) && (150...240).contains($0%n) })
        XCTAssertEqual(rest,draw(.rest))
    }
}
