import AppKit
import QuartzCore

/// A separate, click-through panel. The Metal view is always exactly one square,
/// whether a two-line caption, a single word or no caption is being displayed.
@MainActor struct BalloonDrawing {
    let text: NSAttributedString
    let frame: NSRect
    let body: NSRect
    let textArea: NSRect
    let tip: NSPoint
    let side: Bool
    private static let ink = NSColor(srgbRed: 0.195, green: 0.112, blue: 0.086, alpha: 1)
    private static let paper = NSColor(srgbRed: 1, green: 0.986, blue: 0.937, alpha: 1)

    init(phrase: String, pet: NSRect, screen: NSRect) {
        let safe = screen.insetBy(dx: 3, dy: 3)
        let size = min(22, max(14, (13 + pet.width / 70).rounded()))
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byWordWrapping
        style.lineSpacing = 1.5
        let font = NSFont.systemFont(ofSize: size, weight: .semibold)
        let line = NSAttributedString(string: phrase, attributes: [
            .font: font, .foregroundColor: Self.ink, .paragraphStyle: style
        ])
        text = line
        let limit = min(safe.width - 76, max(12 * size, min(16 * size, pet.width * 1.02)))
        let single = ceil(line.size().width)
        // Keep short phrases on one line. Avoid a last line of one or two characters.
        let width = max(phrase == "…" ? 32 : size * 5.5, min(limit, single <= limit ? single + 2 : max(single * 0.55 + size, 8 * size)))
        let textHeight = ceil(line.boundingRect(with: NSSize(width: width, height: 1000),
                    options: [.usesLineFragmentOrigin, .usesFontLeading]).height) + 1
        let w = ceil(width + size * 2.0)
        let h = ceil(textHeight + size * 1.24)
        let edge: CGFloat = 12
        let tail: CGFloat = 15
        let head = pet.minX + 0.605 * pet.width
        let anchorY = pet.maxY - min(34, pet.height * 0.047)
        let above = anchorY + tail + h + edge <= safe.maxY
        side = !above
        func clamp(_ p: CGFloat, _ start: CGFloat, _ end: CGFloat) -> CGFloat {
            max(start, min(p, end)).rounded()
        }
        if above {
            let total = w + edge*2
            let x = clamp(head - total/2 - min(32, pet.width * 0.09), safe.minX, safe.maxX - total)
            frame = NSRect(x: x, y: floor(anchorY - edge), width: total, height: h + tail + 2*edge)
            body = NSRect(x: edge, y: edge + tail, width: w, height: h)
            tip = NSPoint(x: clamp(head-x, body.minX+12, body.maxX-12), y: edge)
        } else {
            // When the ears reach the menu bar, use the free side of the face.
            let left = head - safe.minX >= safe.maxX - head
            let target = pet.minX + pet.width * (left ? 0.42 : 0.78)
            let total = w + 2*edge + tail
            let x = clamp(left ? target - total + edge : target - edge, safe.minX, safe.maxX - total)
            let y = clamp(pet.minY + pet.height * 0.81 - (h+2*edge)/2, safe.minY, safe.maxY-h-2*edge)
            frame = NSRect(x: x, y: y, width: total, height: h + 2*edge)
            body = NSRect(x: edge + (left ? 0 : tail), y: edge, width: w, height: h)
            tip = NSPoint(x: left ? total-edge : edge, y: body.midY-7)
        }
        textArea = NSRect(x: body.midX-width/2, y: body.midY-textHeight/2+0.5, width: width, height: textHeight)
    }

    func draw() {
        let r = body
        let radius = min(r.height * 0.46, 23)
        let x = r.minX, y = r.minY, right = r.maxX, top = r.maxY
        let path = NSBezierPath()
        path.move(to: .init(x:x+radius, y:y))
        if !side {
            let c = min(right-radius-9, max(x+radius+9, tip.x-8))
            path.line(to:.init(x:c-8,y:y))
            path.curve(to:tip, controlPoint1:.init(x:c-7,y:y-6), controlPoint2:.init(x:tip.x-5,y:tip.y+2))
            path.curve(to:.init(x:c+8,y:y), controlPoint1:.init(x:tip.x-2,y:tip.y+5), controlPoint2:.init(x:c+7,y:y-5))
        }
        path.line(to:.init(x:right-radius,y:y))
        func arc(_ a: NSPoint, _ b: NSPoint) {
            path.appendArc(from:a, to:b, radius:radius)
        }
        // A side tail needs a short straight section between the corners.
        if side {
            let q = min(15, r.height/2 - 8)
            path.appendArc(from:.init(x:right,y:y),to:.init(x:right,y:top),radius:q)
            if tip.x > right {
                path.line(to:.init(x:right,y:r.midY-6))
                path.line(to:tip)
                path.line(to:.init(x:right,y:r.midY+7))
            }
            path.appendArc(from:.init(x:right,y:top),to:.init(x:x,y:top),radius:q)
            path.appendArc(from:.init(x:x,y:top),to:.init(x:x,y:y),radius:q)
            if tip.x < x {
                path.line(to:.init(x:x,y:r.midY+7))
                path.line(to:tip)
                path.line(to:.init(x:x,y:r.midY-6))
            }
            path.appendArc(from:.init(x:x,y:y),to:.init(x:right,y:y),radius:q)
        } else {
            arc(.init(x:right,y:y),.init(x:right,y:top))
            arc(.init(x:right,y:top),.init(x:x,y:top))
            arc(.init(x:x,y:top),.init(x:x,y:y))
            arc(.init(x:x,y:y),.init(x:right,y:y))
        }
        path.close()
        path.lineJoinStyle = .round
        path.lineWidth = 1.8
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = Self.ink.withAlphaComponent(0.24)
        shadow.shadowOffset = .init(width: 0, height: -2.5)
        shadow.shadowBlurRadius = 4
        shadow.set()
        Self.paper.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        Self.ink.setStroke()
        path.stroke()
        text.draw(with:textArea, options:[.usesLineFragmentOrigin,.usesFontLeading])
    }
}

@MainActor private final class BalloonView: NSView {
    var drawing: BalloonDrawing?
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        drawing?.draw()
    }
}

@MainActor final class PetBalloon {
    private var panel: NSPanel?
    private var line: String?
    private var priorFrame = NSRect.zero
    private var priorScreen = NSRect.zero
    private let view = BalloonView()

    func remove() {
        guard let panel, line != nil else { return }
        panel.orderOut(nil)
        line = nil
        view.drawing = nil
        view.setAccessibilityLabel(nil)
    }

    var frame: NSRect? { line == nil ? nil : panel?.frame }

    func update(_ phrase: String?, above pet: NSPanel, body: NSRect? = nil) {
        guard let phrase, !phrase.isEmpty, let screen = pet.screen?.visibleFrame else { remove(); return }
        let rect = body ?? pet.frame
        guard line != phrase || rect != priorFrame || screen != priorScreen else { return }
        let changed = line.map { !phrase.hasPrefix($0) } ?? true
        let first = line == nil
        line = phrase
        priorFrame = rect
        priorScreen = screen
        let drawing = BalloonDrawing(phrase:phrase, pet:rect, screen:screen)
        let bubble: NSPanel
        if let panel {
            bubble = panel
        } else {
            bubble = NSPanel(contentRect:drawing.frame, styleMask:[.borderless,.nonactivatingPanel],
                             backing:.buffered, defer:false)
            bubble.contentView = view
            bubble.isReleasedWhenClosed = false
            bubble.hidesOnDeactivate = false
            bubble.isFloatingPanel = true
            bubble.isOpaque = false
            bubble.hasShadow = false
            bubble.backgroundColor = .clear
            bubble.level = pet.level
            bubble.animationBehavior = .none
            bubble.ignoresMouseEvents = true
            bubble.collectionBehavior = pet.collectionBehavior
            bubble.isExcludedFromWindowsMenu = true
            view.wantsLayer = true
            view.layer?.isOpaque = false
            view.layer?.backgroundColor = NSColor.clear.cgColor
            view.setAccessibilityElement(true)
            view.setAccessibilityRole(.staticText)
            panel = bubble
        }
        view.drawing = drawing
        bubble.setFrame(drawing.frame, display:false)
        view.setAccessibilityLabel(phrase)
        view.needsDisplay = true
        if first { bubble.order(.above, relativeTo: pet.windowNumber) }
        if changed && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let pop = CAKeyframeAnimation(keyPath:"transform.scale")
            pop.values = first ? [0.83,1.025,1] : [0.97,1.01,1]
            pop.duration = first ? 0.19 : 0.12
            pop.timingFunction = CAMediaTimingFunction(name:.easeOut)
            view.layer?.add(pop,forKey:"say")
        }
    }
}

/// A tiny hand-drawn heart springs up by the ears after a return stroke.
@MainActor final class PetHeart: NSView {
    var intensity: Double = 0
    var dock = 0.0
    var time: Double = 0
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill(using: .copy)
        Self.draw(in: bounds.offsetBy(dx:bounds.width*0.34*dock, dy:-bounds.height*0.09*dock), affection: intensity, time: time)
    }

    static func draw(in rect: NSRect, affection: Double, time: Double) {
        guard affection > 0.01, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let unit = max(0.62, min(rect.width / 214, 2.3))
        let x = rect.minX + rect.width * 0.27
        let y = rect.minY + rect.height * 0.77 + unit * (affection * 8 + 2.5 * sin(time * 6))
        ctx.saveGState()
        ctx.translateBy(x:x, y:y)
        ctx.setAlpha(affection)
        ctx.rotate(by:0.21 + 0.08*sin(time * 6))
        let z = unit * (0.52 + 0.48 * affection)
        ctx.scaleBy(x:z,y:z)
        let heart = NSBezierPath()
        heart.move(to:.init(x:0, y:-11))
        heart.curve(to:.init(x:0,y:7),controlPoint1:.init(x:-26,y:4),controlPoint2:.init(x:-8,y:20))
        heart.curve(to:.init(x:0,y:-11),controlPoint1:.init(x:8,y:20),controlPoint2:.init(x:26,y:4))
        heart.close()
        NSColor.white.setStroke()
        heart.lineJoinStyle = .round
        heart.lineWidth = 3.2
        heart.stroke()
        NSColor(srgbRed:0.96, green:0.16, blue:0.22, alpha:1).setFill()
        heart.fill()
        NSColor.white.withAlphaComponent(0.9).setFill()
        NSBezierPath(ovalIn:.init(x:-9,y:4,width:4.5,height:4.5)).fill()
        ctx.restoreGState()
    }
}
