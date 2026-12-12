import AppKit
import SwiftUI

enum MaxMusicPalette {
    static let accent = adaptive(light: 0x202020, dark: 0xF0F0F0)
    static let onAccent = adaptive(light: 0xFFFFFF, dark: 0x1B1B1B)
    static let backdrop = adaptive(light: 0xFFFFFF, dark: 0x1A1A1A)
    static let rail = adaptive(light: 0xF5F5F5, dark: 0x222222)
    static let panel = adaptive(light: 0xFFFFFF, dark: 0x242424)
    static let highlight = adaptive(light: 0xE9E9E9, dark: 0x3A3A3A)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let mode = appearance.bestMatch(from: [.darkAqua, .aqua])
            let rgb = mode == .darkAqua ? dark : light
            return NSColor(srgbRed: Double(rgb >> 16) / 255,
                           green: Double((rgb >> 8) & 255) / 255,
                           blue: Double(rgb & 255) / 255, alpha: 1)
        })
    }
}

extension View {
    func musicActionStyle(prominent: Bool = false) -> some View {
        modifier(MusicActionStyle(prominent: prominent))
    }

    func musicPanel(cornerRadius: CGFloat = 14) -> some View {
        background(MaxMusicPalette.panel, in: .rect(cornerRadius: cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(.primary.opacity(0.08))
                    .allowsHitTesting(false)
            }
    }

    func musicPlayerSurface() -> some View {
        modifier(MusicPlayerSurface())
    }
}

private struct MusicPlayerSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content.background(MaxMusicPalette.rail, in: .capsule)
                .overlay { Capsule().strokeBorder(.primary.opacity(0.10)).allowsHitTesting(false) }
        }
    }
}

private struct MusicActionStyle: ViewModifier {
    let prominent: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !reduceTransparency {
            if prominent { content.buttonStyle(.glassProminent) }
            else { content.buttonStyle(.bordered) }
        } else if prominent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

