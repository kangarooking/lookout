import Foundation
import simd

/// CPU-side picking for the orthographic desktop view. Uses the same immutable,
/// memory-mapped ROO3 data as the renderer. No full-frame alpha copy or GPU wait.
struct PetSilhouette: Sendable {
    private typealias V = SIMD4<Float>
    private typealias Point = SIMD2<Float>
    private let data: Data
    private let parts: [Part]

    init(mesh: RooMesh, data: Data) {
        self.data = data
        parts = data.withUnsafeBytes { bytes in
            zip(mesh.parts, mesh.ranges).compactMap { part, ranges in
                guard ranges.triangles.upperBound <= bytes.count else { return nil }
                return Part(name: part.name, vertices: ranges.vertices, indices: ranges.triangles, bytes: bytes)
            }
        }
    }

    // AppKit is y-up, the model's art board is y-down. The shadow and other
    // decorations are deliberately absent from the interactive silhouette.
    func contains(x: Double, y: Double, frame: RooFrame? = nil) -> Bool {
        guard (0...1).contains(x), (0...1).contains(y) else { return false }
        let p = Point(1480 + 3600 * Float(x - 0.5), 1620 + 3600 * Float(0.5 - y))
        return data.withUnsafeBytes { bytes in
            for part in parts {
                let m = frame?.matrices[part.name] ?? matrix_identity_float4x4
                if part.hit(p, model: m, weights: frame?.weights ?? .zero,
                            smile: frame?.smile ?? 0, bytes: bytes) { return true }
            }
            return false
        }
    }

    private struct Box: Sendable {
        var low = V(repeating: .infinity)
        var high = V(repeating: -.infinity)
        mutating func include(_ box: Box) {
            low = simd_min(low, box.low)
            high = simd_max(high, box.high)
        }
    }

    private struct Part: Sendable {
        private static let stride = 7 * MemoryLayout<V>.stride
        private static let leafBytes = 16 * 3 * MemoryLayout<UInt32>.stride
        let name: String
        let base: Int
        let indices: Range<Int>
        let tree: [Box]

        // Neighboring triangles in the rig follow the same ring. Build a
        // compact hierarchy once, so a query only projects nearby triangles.
        init?(name: String, vertices: Range<Int>, indices: Range<Int>, bytes: UnsafeRawBufferPointer) {
            self.name = name
            self.base = vertices.lowerBound
            self.indices = indices
            var leaves = 1
            while leaves * Self.leafBytes < indices.count { leaves *= 2 }
            var boxes = [Box](repeating: Box(), count: leaves * 2)
            var bounds = [Box]()
            bounds.reserveCapacity(vertices.count / Self.stride)
            for start in Swift.stride(from: vertices.lowerBound, to: vertices.upperBound, by: Self.stride) {
                let v = bytes.loadUnaligned(fromByteOffset: start, as: V.self)
                // Keep conservative bounds even with jaw, lids and smile in motion.
                var extent = V.zero
                for k in 2...6 {
                    extent += simd_abs(bytes.loadUnaligned(fromByteOffset: start + k * 16, as: V.self))
                }
                bounds.append(Box(low: v - extent, high: v + extent))
            }
            for i in Swift.stride(from: 0, to: indices.count, by: 4) {
                let index = Int(bytes.loadUnaligned(fromByteOffset: indices.lowerBound + i, as: UInt32.self))
                guard index < bounds.count else { return nil }
                boxes[leaves + i / Self.leafBytes].include(bounds[index])
            }
            for i in (1..<leaves).reversed() {
                boxes[i] = boxes[2 * i]
                boxes[i].include(boxes[2 * i + 1])
            }
            tree = boxes
        }

        func hit(_ p: Point, model m: simd_float4x4, weights w: V,
                 smile: Float, bytes: UnsafeRawBufferPointer) -> Bool {
            let extents = simd_float4x4(simd_abs(m.columns.0), simd_abs(m.columns.1),
                                       simd_abs(m.columns.2), .zero)
            let leaves = tree.count / 2
            func vertex(_ index: Int) -> Point {
                let i = Int(bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self))
                let start = base + i * Self.stride
                func field(_ slot: Int) -> V { bytes.loadUnaligned(fromByteOffset: start + slot * 16, as: V.self) }
                var v = field(0)
                v += field(2) * w.x
                v += field(3) * w.y
                v += field(4) * w.z
                v += field(5) * w.w
                v += field(6) * smile
                let projected = m * v
                return Point(projected.x, projected.y) - p
            }
            func cross(_ a: Point, _ b: Point) -> Float { a.x * b.y - a.y * b.x }
            func visit(_ node: Int) -> Bool {
                let box = tree[node]
                guard box.low.x <= box.high.x else { return false }
                let centre = m * ((box.high + box.low) * 0.5)
                let half = extents * ((box.high - box.low) * 0.5)
                guard abs(centre.x - p.x) <= half.x, abs(centre.y - p.y) <= half.y else { return false }
                if node < leaves { return visit(node * 2) || visit(node * 2 + 1) }
                let start = indices.lowerBound + (node - leaves) * Self.leafBytes
                let end = min(indices.upperBound, start + Self.leafBytes)
                for i in Swift.stride(from: start, to: end, by: 12) {
                    let a = vertex(i), b = vertex(i + 4), c = vertex(i + 8)
                    let u = cross(a, b), v = cross(b, c), w = cross(c, a)
                    let lo = min(u, v, w), hi = max(u, v, w)
                    if (lo >= 0 && hi > 0) || (hi <= 0 && lo < 0) { return true }
                }
                return false
            }
            return visit(1)
        }
    }
}
