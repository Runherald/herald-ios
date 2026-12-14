#if os(iOS)
import HeraldSDK
import SwiftUI
import UIKit

extension Herald {
    /// Registers `view` as the anchor `id` that tooltip messages point at (for example `"log-workout"`). Call it once
    /// the view is on screen (`viewDidAppear`); Herald keeps a weak reference. A tooltip whose anchor isn't on screen
    /// waits until it is, until the message expires.
    @MainActor
    public static func registerAnchor(_ id: String, _ view: UIView) {
        TooltipAnchors.views[id] = WeakView(view: view)
        // A tooltip may be waiting for this anchor.
        if TooltipAnchors.waiting.remove(id) != nil { Herald.shared.showNext() }
    }
}

struct WeakView {
    weak var view: UIView?
}

@MainActor
enum TooltipAnchors {
    static var views: [String: WeakView] = [:]
    /// Anchors a tooltip couldn't show for, so registering one retries it.
    static var waiting: Set<String> = []

    /// The anchor's frame in screen points while it is visible in a window, else nil.
    static func frame(_ id: String) -> CGRect? {
        guard let view = views[id]?.view, let window = view.window, !view.isHidden, view.alpha > 0.01 else { return nil }
        let rect = view.convert(view.bounds, to: nil)
        // The overlay window covers the same screen as the app's window, so window points line up.
        return window.bounds.intersects(rect) ? rect : nil
    }
}

/// A small bubble pointing at the app's registered anchor view: below it when it fits there (or there is more room
/// below), else above. Title, body and one button (Got it when the message has none). Tapping outside the
/// bubble dismisses.
public struct TooltipMessageView: View {
    let message: InAppMessage
    let actions: InAppMessageActions
    @Environment(\.heraldTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    public init(message: InAppMessage, actions: InAppMessageActions) {
        self.message = message
        self.actions = actions
    }

    @State private var bubbleHeight: CGFloat = 0

    private static let arrowHeight: CGFloat = 8

    public var body: some View {
        let colors = MessageColors(style: message.style, theme: theme, colorScheme: colorScheme)
        GeometryReader { geo in
            // Read on every layout: a view that left the screen after the tooltip showed closes it.
            if let frame = TooltipAnchors.frame(message.content.tooltipAnchor ?? "") {
                let origin = geo.frame(in: .global).origin
                placed(frame.offsetBy(dx: -origin.x, dy: -origin.y), in: geo.size, colors: colors)
            } else {
                // The anchor is gone: not the person's dismissal, so nothing is logged.
                Color.clear.onAppear { actions.close() }
            }
        }
        .ignoresSafeArea()
    }

    /// The bubble 8 pt from the anchor, the arrow filling that gap: below the anchor when there is room, else above.
    private func placed(_ anchor: CGRect, in size: CGSize, colors: MessageColors) -> some View {
        let gap = Self.arrowHeight
        let roomBelow = size.height - anchor.maxY - gap - 24
        let roomAbove = anchor.minY - gap - 24
        let below = bubbleHeight <= roomBelow || roomBelow >= roomAbove
        let room = max(120, below ? roomBelow : roomAbove)
        let height = min(bubbleHeight, room)
        let width = min(300, size.width - theme.spacing * 2)
        let left = min(max(anchor.midX - width / 2, theme.spacing), size.width - width - theme.spacing)
        let tip = min(max(anchor.midX - left, colors.cornerRadius + 10), width - colors.cornerRadius - 10)
        let light = !(theme.darkMode ?? (colorScheme == .dark))
        let shape = TooltipShape(tipX: tip, up: below, arrow: gap, radius: colors.cornerRadius)
        return ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { actions.dismiss() }
                .accessibilityHidden(true)
            // Measures the bubble at its natural height, so it can be placed and, at large text, scroll.
            content(colors)
                .frame(width: width)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bubbleHeight = $0 }
                .accessibilityHidden(true)
            ScrollView { content(colors) }
                .scrollDisabled(bubbleHeight <= room)
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: colors.cornerRadius, style: .continuous))
                .padding(below ? .top : .bottom, gap)
                .background(shape.fill(colors.background).shadow(color: .black.opacity(0.18), radius: 6, y: 2))
                .overlay(shape.stroke(Color.black.opacity(light ? 0.12 : 0), lineWidth: 1 / UIScreen.main.scale))
                .offset(x: left, y: below ? anchor.maxY : anchor.minY - gap - height)
                .opacity(bubbleHeight > 0 ? 1 : 0)
                .accessibilityElement(children: .contain)
                .accessibilityAction(.escape) { actions.dismiss() }
        }
    }

    private func content(_ colors: MessageColors) -> some View {
        let button = message.content.buttons.first
        return VStack(alignment: .leading, spacing: 8) {
            MessageText(message: message, colors: colors, alignment: .leading)
            Button {
                if let button { actions.buttonClicked(button) } else { actions.dismiss() }
            } label: {
                Text(button?.text ?? ScreensStrings.gotIt)
                    .font(theme.typography.button)
                    .foregroundStyle(colors.buttonText)
                    .padding(.horizontal, max(12, theme.spacing))
                    .padding(.vertical, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(colors.button)
                    .clipShape(RoundedRectangle(cornerRadius: colors.cornerRadius, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(theme.spacing)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The bubble and its arrow as one outline, so fill, hairline and shadow read as one piece.
struct TooltipShape: Shape {
    let tipX: CGFloat
    let up: Bool
    let arrow: CGFloat
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let body = CGRect(x: rect.minX, y: rect.minY + (up ? arrow : 0), width: rect.width, height: rect.height - arrow)
        let r = min(radius, body.height / 2, body.width / 2)
        var p = Path()
        p.move(to: CGPoint(x: body.minX + r, y: body.minY))
        if up {
            p.addLine(to: CGPoint(x: tipX - arrow, y: body.minY))
            p.addLine(to: CGPoint(x: tipX, y: rect.minY))
            p.addLine(to: CGPoint(x: tipX + arrow, y: body.minY))
        }
        p.addArc(tangent1End: CGPoint(x: body.maxX, y: body.minY), tangent2End: CGPoint(x: body.maxX, y: body.maxY), radius: r)
        p.addArc(tangent1End: CGPoint(x: body.maxX, y: body.maxY), tangent2End: CGPoint(x: body.minX, y: body.maxY), radius: r)
        if !up {
            p.addLine(to: CGPoint(x: tipX + arrow, y: body.maxY))
            p.addLine(to: CGPoint(x: tipX, y: rect.maxY))
            p.addLine(to: CGPoint(x: tipX - arrow, y: body.maxY))
        }
        p.addArc(tangent1End: CGPoint(x: body.minX, y: body.maxY), tangent2End: CGPoint(x: body.minX, y: body.minY), radius: r)
        p.addArc(tangent1End: CGPoint(x: body.minX, y: body.minY), tangent2End: CGPoint(x: body.maxX, y: body.minY), radius: r)
        p.closeSubpath()
        return p
    }
}
#endif
