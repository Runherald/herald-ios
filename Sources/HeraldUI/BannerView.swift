#if os(iOS)
import HeraldSDK
import SwiftUI

/// The banner Herald picked for this person in `placement` (a key from Settings › Placements, such as `"home_top"`),
/// or nothing at all (zero height) when there is none. `height` is the slot's height while a banner shows; leave it
/// nil to size to the content.
///
/// It logs an impression when it appears (once per banner per session) and a click when tapped. A click is then
/// passed to `onClick`, or by default the banner's url opens through `Herald.shared.deepLinkHandler` and then the
/// environment's `openURL`. Colors and fonts come from `heraldTheme`, so it follows dark mode and Dynamic Type;
/// VoiceOver reads the banner as one button.
///
/// ```swift
/// BannerView(placement: "home_top", height: 100).padding(.horizontal)
/// ```
public struct BannerView: View {
    private let placement: String
    private let height: CGFloat?
    private let onClick: ((Banner) -> Void)?
    @ObservedObject private var store = Herald.shared.banners
    @Environment(\.openURL) private var openURL

    public init(placement: String, height: CGFloat? = nil, onClick: ((Banner) -> Void)? = nil) {
        self.placement = placement
        self.height = height
        self.onClick = onClick
    }

    public var body: some View {
        // `store` is observed, so every banner change redraws this.
        if let banner = Herald.shared.banner(for: placement) {
            BannerContentView(banner: banner) { click(banner) }
                .frame(height: height)
                .id(banner.id)  // a new banner appears again, so it logs its own impression
                .onAppear { Herald.shared.logImpression(banner) }
        }
    }

    private func click(_ banner: Banner) {
        Herald.shared.logClick(banner)
        if let onClick {
            onClick(banner)
            return
        }
        guard let url = banner.url, !Herald.isRefused(url) else { return }
        if Herald.shared.deepLinkHandler?(url) == true { return }
        if Herald.opensOutside(url) { openURL(url) }
    }
}

/// Herald's default banner layout: the image alone when there is no text, else a leading square image, the title and
/// body, and a trailing button. A button when the banner has a url.
struct BannerContentView: View {
    let banner: Banner
    let onClick: () -> Void
    @Environment(\.heraldTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let colors = theme.colors(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: theme.cornerRadius, style: .continuous)
        let framed = content(colors)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(colors.surface)
            .clipShape(shape)
            .overlay(shape.strokeBorder(colors.outline, lineWidth: 1))
            .contentShape(shape)
        if banner.url != nil {
            Button(action: onClick) { framed }.buttonStyle(.plain)
        } else {
            framed.accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func content(_ colors: HeraldColors) -> some View {
        if banner.title == nil, banner.body == nil {
            HeraldImage(url: banner.imageUrl, aspectRatio: 3, accessibilityLabel: banner.cta ?? String(localized: "Banner"))
        } else {
            HStack(spacing: theme.spacing * 0.75) {
                if banner.imageUrl != nil {
                    HeraldImage(url: banner.imageUrl, aspectRatio: 1).frame(width: 56)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if let title = banner.title {
                        Text(title).font(theme.typography.title).foregroundStyle(colors.onSurface).lineLimit(2)
                    }
                    if let body = banner.body {
                        Text(body).font(theme.typography.body).foregroundStyle(colors.onSurfaceVariant).lineLimit(3)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let cta = banner.cta {
                    Text(cta)
                        .font(theme.typography.button)
                        .foregroundStyle(colors.onAccent)
                        .padding(.horizontal, theme.spacing * 0.75)
                        .padding(.vertical, theme.spacing / 3)
                        .background(Capsule().fill(colors.accent))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(theme.spacing * 0.75)
        }
    }
}
#endif
