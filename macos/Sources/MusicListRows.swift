import AppKit
import SwiftUI

struct MusicListRows<Rows: View>: View {
    let title: String
    @ViewBuilder var rows: () -> Rows

    var body: some View {
        List(content: rows)
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .alternatingRowBackgrounds(.disabled)
            .environment(\.defaultMinListRowHeight, MusicListStyle.minimumRowHeight)
            .scrollIndicators(.automatic, axes: .vertical)
            .modifier(MusicScrollEdges())
            .accessibilityLabel(title)
    }
}

struct MusicScrollEdges: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var edges = Edges()

    private struct Edges: Equatable {
        var top = false
        var bottom = false
    }

    func body(content: Content) -> some View {
        edgeEffect(content)
            .background { MusicScrollerInstaller().allowsHitTesting(false).accessibilityHidden(true) }
    }

    @ViewBuilder private func edgeEffect(_ content: Content) -> some View {
        if reduceTransparency {
            content
        } else if #available(macOS 26, *) {
            content.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        } else if #available(macOS 15, *) {
            content
                .onScrollGeometryChange(for: Edges.self) { scroll in
                    Edges(top: scroll.visibleRect.minY > 5,
                          bottom: scroll.contentSize.height - scroll.visibleRect.maxY > 5)
                } action: { _, next in
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { edges = next }
                }
                .overlay(alignment: .top) { fade(visible: edges.top, colorAtTop: true) }
                .overlay(alignment: .bottom) { fade(visible: edges.bottom, colorAtTop: false) }
        } else {
            content
        }
    }

    private func fade(visible: Bool, colorAtTop: Bool) -> some View {
        LinearGradient(colors: [MaxMusicPalette.backdrop, MaxMusicPalette.backdrop.opacity(0)],
                       startPoint: colorAtTop ? .top : .bottom,
                       endPoint: colorAtTop ? .bottom : .top)
            .frame(height: 7)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct MusicScrollerInstaller: NSViewRepresentable {
    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ marker: Marker, context: Context) { marker.scheduleInstallation() }

    final class Marker: NSView {
        private weak var configuredScrollView: NSScrollView?
        private var installationScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleInstallation()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            scheduleInstallation()
        }

        func scheduleInstallation() {
            guard !installationScheduled, window != nil else { return }
            if configuredScrollView?.verticalScroller is MusicScroller { return }
            installationScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.installationScheduled = false
                self.installScroller()
            }
        }

        private func installScroller() {
            guard window != nil, bounds.width > 0, bounds.height > 0,
                  let scrollView = matchingScrollView(), let original = scrollView.verticalScroller else { return }
            configuredScrollView = scrollView
            guard !(original is MusicScroller) else { return }
            let scroller = MusicScroller(frame: original.frame)
            scroller.controlSize = original.controlSize
            scroller.knobStyle = original.knobStyle
            scrollView.verticalScroller = scroller
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        private func matchingScrollView() -> NSScrollView? {
            let frame = convert(bounds, to: nil)
            var container = superview
            // The marker is the scroll view's SwiftUI background. Its nearest hosting
            // ancestor can contain several scroll views, so match the marked viewport.
            while let view = container, view !== window?.contentView?.superview {
                if let matching = findScrollView(in: view, matching: frame) { return matching }
                container = view.superview
            }
            return nil
        }

        private func findScrollView(in view: NSView, matching frame: NSRect) -> NSScrollView? {
            if let scrollView = view as? NSScrollView {
                let viewport = scrollView.convert(scrollView.bounds, to: nil)
                guard abs(viewport.minX - frame.minX) <= 1, abs(viewport.minY - frame.minY) <= 1,
                      abs(viewport.width - frame.width) <= 1, abs(viewport.height - frame.height) <= 1,
                      scrollView.hasVerticalScroller else { return nil }
                return scrollView
            }
            for subview in view.subviews where subview !== self && !subview.isHidden {
                if let matching = findScrollView(in: subview, matching: frame) { return matching }
            }
            return nil
        }
    }
}

private final class MusicScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight: Bool) {
        guard isEnabled, knobProportion < 1 else { return }
        drawPill(in: slotRect, color: Self.trackColor)
    }

    override func drawKnob() {
        guard isEnabled, knobProportion < 1 else { return }
        drawPill(in: rect(for: .knob), color: Self.knobColor)
    }

    private func drawPill(in rect: NSRect, color: NSColor) {
        let pill = rect.insetBy(dx: 2, dy: 1)
        guard pill.width > 0, pill.height > 0 else { return }
        let radius = min(pill.width, pill.height) / 2
        color.setFill()
        NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius).fill()
    }

    private static let trackColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(srgbRed: dark ? 0.21 : 0.93, green: dark ? 0.21 : 0.93, blue: dark ? 0.21 : 0.93, alpha: 1)
    }

    private static let knobColor = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(srgbRed: dark ? 0.57 : 0.49, green: dark ? 0.57 : 0.49, blue: dark ? 0.57 : 0.49, alpha: 1)
    }
}

enum MusicListStyle {
    static let minimumRowHeight: CGFloat = 40
    static let inset: CGFloat = 8
    static let iconWidth: CGFloat = 28
    static let contentSpacing: CGFloat = 10
    static let textInset = inset + iconWidth + contentSpacing
    static let titleFont = Font.body
    static let detailFont = Font.caption
}

struct MusicListRowLabel<Icon: View, Detail: View>: View {
    let title: String
    var showsDisclosure = false
    @ViewBuilder var icon: () -> Icon
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        HStack(spacing: MusicListStyle.contentSpacing) {
            icon()
                .frame(width: MusicListStyle.iconWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(MusicListStyle.titleFont)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(title)
                detail()
                    .font(MusicListStyle.detailFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            if showsDisclosure {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: MusicListStyle.minimumRowHeight, alignment: .leading)
        .contentShape(.rect)
    }
}

struct MusicListGlyph: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: MusicListStyle.iconWidth, height: MusicListStyle.iconWidth)
            .background(.secondary.opacity(0.08), in: .rect(cornerRadius: 6))
    }
}

extension View {
    func musicListRow(active: Bool = false) -> some View {
        padding(.horizontal, MusicListStyle.inset)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 6).fill(MaxMusicPalette.highlight)
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(.primary.opacity(0.075))
                    .frame(height: 1)
                    .padding(.leading, MusicListStyle.textInset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
            .listRowSeparator(.hidden)
    }
}
