import AppKit

enum PetShortcut: CaseIterable {
    case listen, quiet, write, tasks, smaller, larger, pin

    struct State: Equatable {
        let listening, hasKey, canSilence, pending, pinned, smaller, larger, light: Bool
    }

    func details(_ s: State) -> (icon: String, label: String, help: String, enabled: Bool) {
        switch self {
        case .listen:
            if s.listening { return ("stop.fill", "结束监听", "关闭麦克风，助手任务继续", true) }
            if !s.hasKey { return ("key.fill", "设置语音", "设置 MOSS 语音密钥", true) }
            return ("mic.fill", "开启监听", "开启麦克风并连接 MOSS", true)
        case .quiet: return ("speaker.slash.fill", "停止播报", "停止播报，保留监听和任务", s.canSilence)
        case .write: return ("keyboard", "打字", "新建文字任务", true)
        case .tasks: return ("checklist", "任务", s.pending ? "查看待答任务" : "查看所有任务", true)
        case .smaller: return ("minus", "缩小", "缩小桌宠，也可用滚轮或捏合", s.smaller)
        case .larger: return ("plus", "放大", "放大桌宠，也可用滚轮或捏合", s.larger)
        case .pin:
            return s.pinned ? ("arrow.left.to.line", "还原桌宠", "还原位置，也可以直接往左拖出来", true) :
                              ("arrow.right.to.line", "靠右探头", "贴在屏幕右侧，也可以直接拖到右边", true)
        }
    }
}

/// A separate nonactivating panel avoids any transparent hit area around the
/// animated pet. Make the mic state explicit, even when it has no keyboard focus.
@MainActor final class PetShortcuts: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private var state: PetShortcut.State?
    private var buttons: [PetShortcut: ShortcutButton] = [:]
    var isTrackingClick: Bool { buttons.values.contains { $0.trackingClick } }
    var perform: ((PetShortcut, PetShortcut.State) -> Void)?
    static let extent = NSSize(width: 301, height: 44)

    init(pet: NSPanel) {
        let box = NSRect(origin: .zero, size: Self.extent)
        super.init(contentRect: box, styleMask: [.borderless,.nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        isOpaque = false
        hasShadow = true
        backgroundColor = .clear
        level = pet.level
        animationBehavior = .none
        collectionBehavior = pet.collectionBehavior
        isExcludedFromWindowsMenu = true
        acceptsMouseMovedEvents = true
        let bar = ShortcutBar(frame: box)
        bar.setAccessibilityRole(.toolbar)
        bar.setAccessibilityLabel("袋鼠快捷操作")
        var x: CGFloat = 6
        for item in PetShortcut.allCases {
            let width: CGFloat = item == .listen ? 85 : 32
            if item == .smaller { x += 6 }
            let button = ShortcutButton(frame: NSRect(x:x, y:6, width:width, height:32))
            button.target = self
            button.action = #selector(selected(_:))
            buttons[item] = button
            bar.addSubview(button)
            x += width + 1
        }
        contentView = bar
    }

    func configure(_ next: PetShortcut.State) {
        if next != state {
            state = next
            appearance = NSAppearance(named: next.light ? .aqua : .darkAqua)
            for (item, button) in buttons { button.configure(item, next) }
        }
    }

    func present(_ next: PetShortcut.State, at frame: NSRect) {
        configure(next)
        if self.frame != frame { setFrame(frame, display: true) }
        if !isVisible { orderFrontRegardless() }
    }

    @objc private func selected(_ sender: ShortcutButton) {
        guard let state, let item = buttons.first(where: { $0.value === sender })?.key,
              item.details(state).enabled else { return }
        perform?(item, state)
    }
}

private final class ShortcutBar: NSView {
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua,.darkAqua]) == .darkAqua
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx:0.5, dy:0.5), xRadius:13, yRadius:13)
        NSColor(white:dark ? 0.10 : 0.99, alpha:1).setFill()
        path.fill()
        NSColor.labelColor.withAlphaComponent(0.18).setStroke()
        path.stroke()
        NSColor.labelColor.withAlphaComponent(0.18).setFill()
        NSRect(x:193,y:12,width:1,height:20).fill()
    }
}

private final class ShortcutButton: NSButton {
    private var hover = false
    private(set) var trackingClick = false
    private var pending = false
    private var emphasis = false

    override init(frame frameRect: NSRect) {
        super.init(frame:frameRect)
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .none
        addTrackingArea(NSTrackingArea(rect: bounds, options:[.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner:self, userInfo:nil))
    }
    required init?(coder:NSCoder) { fatalError("Programmatic view only") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        trackingClick = true
        defer { trackingClick = false }
        super.mouseDown(with:event)
    }
    override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
    override func viewDidHide() { super.viewDidHide(); hover = false }

    func configure(_ item: PetShortcut, _ state: PetShortcut.State) {
        let info = item.details(state)
        pending = item == .tasks && state.pending
        emphasis = item == .listen
        isEnabled = info.enabled
        title = emphasis ? info.label : ""
        setAccessibilityLabel(info.label)
        toolTip = info.help
        image = NSImage(systemSymbolName:info.icon, accessibilityDescription:nil)?
            .withSymbolConfiguration(.init(pointSize:14, weight:.semibold))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if emphasis || (hover && isEnabled) {
            let fill = emphasis ? NSColor(srgbRed:0.87,green:0.965,blue:0.25,alpha:1) :
                                  NSColor.labelColor.withAlphaComponent(0.11)
            (isHighlighted ? fill.blended(withFraction:0.18, of:.black) ?? fill : fill).setFill()
            NSBezierPath(roundedRect:bounds,xRadius:8, yRadius:8).fill()
        }
        let color = emphasis ? NSColor.black : (isEnabled ? NSColor.labelColor : NSColor.disabledControlTextColor)
        if let image {
            let s = image.size
            let origin = NSPoint(x: emphasis ? 9 : (bounds.width-s.width)/2, y: (bounds.height-s.height)/2)
            let r = NSRect(origin:origin,size:s)
            NSGraphicsContext.saveGraphicsState()
            // SF Symbol templates use the button's content tint when drawn
            // by its cell. For this custom layout, tint a local copy instead.
            let icon = NSImage(size:s, flipped:false) { b in
                image.draw(in:b)
                color.setFill()
                b.fill(using:.sourceAtop)
                return true
            }
            icon.draw(in:r)
            NSGraphicsContext.restoreGraphicsState()
        }
        if emphasis {
            let text = NSAttributedString(string:title, attributes:[.font:NSFont.systemFont(ofSize:12.5,weight:.bold),
                                                                    .foregroundColor:color])
            text.draw(at:NSPoint(x:26,y:(bounds.height-text.size().height)/2))
        }
        if pending {
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn:NSRect(x:22,y:21,width:6,height:6)).fill()
        }
    }
}
