import Foundation

/// Screen coordinates are in points. Keep the pointer over the same bit of the
/// model while zooming, except when that would move the pet off its display.
enum PetPlacement {
    static let minimum = 64
    static let standard = 208
    static func maximum(_ screen: NSRect) -> Int {
        max(minimum, Int(min(screen.width, screen.height).rounded(.down)))
    }

    static func fitted(size: Int, centre: NSPoint?, in screen: NSRect) -> NSRect {
        let side = CGFloat(max(minimum, min(maximum(screen), size)))
        let anchor = centre ?? NSPoint(x:screen.maxX-side/2-18, y:screen.minY+side/2+18)
        let x = min(screen.maxX-side, max(screen.minX, anchor.x-side/2)).rounded()
        let y = min(screen.maxY-side, max(screen.minY, anchor.y-side/2)).rounded()
        return NSRect(x:x, y:y, width:side, height:side)
    }

    static func scaled(_ rect: NSRect, by factor: Double, around point: NSPoint, in screen: NSRect) -> NSRect {
        guard factor.isFinite, factor > 0, rect.width > 0 else { return rect }
        let size = Int(min(Double(maximum(screen)), max(Double(minimum), rect.width * factor)).rounded())
        let scale = CGFloat(size) / rect.width
        let centre = NSPoint(x:point.x + scale * (rect.midX-point.x), y:point.y + scale * (rect.midY-point.y))
        return fitted(size:size, centre:centre, in:screen)
    }
}

extension PetPlacement {
    /// The view stays on the chosen display even when there is another display
    /// to the right. The Metal pose, rather than an offscreen window, hides the
    /// body. Only the rig's visible triangles capture a click.
    static func docked(size: Int, y: CGFloat, in screen: NSRect) -> NSRect {
        fitted(size: size, centre: NSPoint(x: screen.maxX, y: y), in: screen)
    }

    static func snapsRight(_ rect: NSRect, in screen: NSRect, pinned: Bool) -> Bool {
        // A little hysteresis lets the pet slide up or down the edge.
        rect.maxX >= screen.maxX - (pinned ? 22 : 8)
    }

    static func visibleBody(_ rect: NSRect, dock: Double) -> NSRect {
        let w = rect.width, h = rect.height
        return NSRect(x: rect.minX + w * 0.61 * dock, y: rect.minY + h * 0.237 * dock,
                      width: w * (1 - 0.61 * dock), height: h * (1 - 0.457 * dock))
    }

    static func steppedSize(_ size: Int, larger: Bool, maximum: Int) -> Int {
        let proposed = Int((Double(size) * (larger ? 1.16 : 1 / 1.16)).rounded())
        return min(maximum, max(minimum, proposed))
    }

    static func controls(for pet: NSRect, bar: NSSize, in screen: NSRect, avoiding balloon: NSRect?) -> NSRect {
        let safe = screen.insetBy(dx: 5, dy: 5)
        let gap: CGFloat = 5
        let x = min(safe.maxX-bar.width, max(safe.minX, pet.midX-bar.width/2))
        let y = min(safe.maxY-bar.height, max(safe.minY, pet.midY-bar.height/2))
        func rect(_ x: CGFloat, _ y: CGFloat) -> NSRect {
            NSRect(origin: NSPoint(x: x.rounded(), y: y.rounded()), size: bar)
        }
        // Choose an unobstructed side. At maximum scale the corners are
        // transparent, so keep the bar in the corner away from the head.
        var choices = [rect(x, pet.maxY+gap), rect(x, pet.minY-gap-bar.height),
                       rect(pet.minX-gap-bar.width, y), rect(pet.maxX+gap, y)]
        if let balloon {
            choices.append(rect(x, balloon.maxY+gap))
            choices.append(rect(x, balloon.minY-gap-bar.height))
        }
        if let good = choices.first(where: {
            safe.contains($0) && !$0.intersects(pet) && balloon?.intersects($0) != true
        }) { return good }
        return rect(safe.minX, safe.maxY-bar.height)
    }
}

/// Dwell over the actual mesh to reveal shortcuts. A grace period lets the
/// pointer travel over transparent pixels without those pixels taking clicks.
struct PetHover {
    private var entered: Double?
    private var keepUntil = -Double.infinity
    private(set) var visible = false

    mutating func update(overBody: Bool, overBar: Bool, blocked: Bool, time: Double) -> Bool {
        if blocked {
            self = PetHover()
        } else if visible {
            if overBar || overBody { keepUntil = time + 0.72 }
            if time >= keepUntil { self = PetHover() }
        } else if overBody {
            let start = entered ?? time
            entered = start
            if time-start >= 0.28 {
                visible = true
                keepUntil = time + 0.72
            }
        } else {
            entered = nil
        }
        return visible
    }
}
