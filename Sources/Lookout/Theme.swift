import SwiftUI
import AppKit

extension Color {
    private static func inkPair(_ dark: Int, _ white: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { traits in
            let rgb = traits.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : white
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255)/255,
                           green: CGFloat((rgb >> 8) & 255)/255,
                           blue: CGFloat(rgb & 255)/255, alpha: 1)
        })
    }
    static let canvas = inkPair(0x111210, 0xFAFAF8)
    static let panel = inkPair(0x1D1E1B, 0xFFFFFF)
    static let hairline = inkPair(0x464743, 0xC9CAC7)
    static let sea = inkPair(0xDEF63F, 0x10110F)
    static let paperInk = inkPair(0xFCFAF2, 0x0F100E)
    static let detailInk = inkPair(0xB9B9B6, 0x545552)
    static let lime = Color(.sRGB, red: 222/255, green: 246/255, blue: 63/255)
}

struct Primary: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false
    var large = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, large ? 0 : 16)
            .padding(.vertical, large ? 0 : 10)
            .foregroundStyle(enabled ? Color.black : Color.detailInk)
            .background(enabled ? Color.lime.opacity(hover ? 0.88 : 1) : Color.primary.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: large ? 13 : 9, style: .continuous))
            .opacity(configuration.isPressed ? 0.72 : 1)
            .contentShape(Rectangle()).onHover { hover = $0 }
    }
}

struct FlatAction: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
            .background(Color.primary.opacity(hover ? 0.075 : 0), in: RoundedRectangle(cornerRadius: 6))
            .opacity(configuration.isPressed ? 0.55 : 1)
            .onHover { hover = $0 }
    }
}

struct Mark: View {
    let engine: Engine
    var body: some View {
        let symbol: String = switch engine {
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .antigravity: "triangle.inset.filled"
        case .claude: "sun.max.fill"
        case .opencode: "terminal"
        case .cursor: "cursorarrow"
        case .muse: "sparkles"
        case .grokbot: "bubble.left.and.text.bubble.right"
        }
        Image(systemName: symbol).font(.system(size:15, weight:.semibold))
            .frame(width:34,height:34)
            .background(Color.primary.opacity(0.07), in:RoundedRectangle(cornerRadius:8))
            .accessibilityHidden(true)
    }
}

@MainActor enum Artwork {
    private static var cache = [String: NSImage]()
    static func bitmap(_ name: String) -> NSImage {
        if let image = cache[name] { return image }
        let file = name + (name.first?.isUppercase == true ? ".png" : ".svg")
        var folder = Bundle.main.resourceURL?.appendingPathComponent("LookoutUI")
        #if DEBUG
        if folder.map({ FileManager.default.fileExists(atPath: $0.path) }) != true {
            folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Resources/LookoutUI")
        }
        #endif
        let image = folder.flatMap { NSImage(contentsOf: $0.appendingPathComponent(file)) } ?? NSImage(size:NSSize(width:1,height:1))
        cache[name] = image
        return image
    }
}

struct Pixel: View {
    let name: String
    init(_ name: String) { self.name = name }
    var body: some View {
        Image(nsImage:Artwork.bitmap(name)).renderingMode(.template).resizable().interpolation(.none)
            .scaledToFit().accessibilityHidden(true)
    }
}
