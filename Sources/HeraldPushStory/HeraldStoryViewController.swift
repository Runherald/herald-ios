#if canImport(UIKit) && canImport(UserNotificationsUI)
import HeraldNotificationService
import ImageIO
import UIKit
import UserNotifications
import UserNotificationsUI

/// The view controller of a Notification Content Extension that shows Herald push stories: one page at a
/// time (image, title, subtitle) with Previous, Next and Open buttons under the notification. Open hands the
/// tap to the app as the action `herald_story_page_<index>`; `Herald.shared.handleNotificationResponse(_:)` logs
/// it as a click on that page and opens the page's deep link (just the app when the page has none). Tapping the notification itself opens the first
/// page, as on a device without the extension.
///
/// Make it the extension's principal class:
/// ```swift
/// import HeraldPushStory
/// final class NotificationViewController: HeraldStoryViewController {}
/// ```
/// and set `UNNotificationExtensionCategory` to `HERALD_STORY` in the extension's Info.plist.
open class HeraldStoryViewController: UIViewController, @preconcurrency UNNotificationContentExtension {
    open var previousTitle: String { "Previous" }
    open var nextTitle: String { "Next" }
    open var openTitle: String { "Open" }

    static let previousAction = "herald_story_previous"
    static let nextAction = "herald_story_next"

    private var pages: [HeraldStoryPage] = []
    private var images: [Int: UIImage] = [:]
    private var index = 0

    private let imageView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let pageControl = UIPageControl()

    override open func viewDidLoad() {
        super.viewDidLoad()
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.backgroundColor = .secondarySystemBackground
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.numberOfLines = 2
        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 3
        pageControl.isUserInteractionEnabled = false
        pageControl.currentPageIndicatorTintColor = .label
        pageControl.pageIndicatorTintColor = .tertiaryLabel
        let text = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel, pageControl])
        text.axis = .vertical
        text.spacing = 4
        text.alignment = .leading
        let stack = UIStackView(arrangedSubviews: [imageView, text])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -12),
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: 2.0 / 3.0),
            text.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 16),
        ])
        preferredContentSize = CGSize(width: view.bounds.width, height: view.bounds.width * 2 / 3 + 120)
    }

    open func didReceive(_ notification: UNNotification) {
        let content = notification.request.content
        pages = HeraldStory.pages(in: content.userInfo)
        for (i, _) in pages.enumerated() {
            if let attachment = content.attachments.first(where: { $0.identifier == HeraldStory.attachmentId(i) }),
                attachment.url.startAccessingSecurityScopedResource()
            {
                images[i] = Self.decode(attachment.url, maxPixelSize: maxPixelSize)
                attachment.url.stopAccessingSecurityScopedResource()
            }
        }
        pageControl.numberOfPages = pages.count
        show(0)
    }

    open func didReceive(
        _ response: UNNotificationResponse,
        completionHandler completion: @escaping (UNNotificationContentExtensionResponseOption) -> Void
    ) {
        switch response.actionIdentifier {
        case Self.previousAction:
            show(index - 1)
            completion(.doNotDismiss)
        case Self.nextAction:
            show(index + 1)
            completion(.doNotDismiss)
        default:
            completion(.dismissAndForwardAction)
        }
    }

    /// Shows page `i` (clamped) and sets the buttons for it.
    private func show(_ i: Int) {
        guard !pages.isEmpty else { return }
        index = min(max(i, 0), pages.count - 1)
        let page = pages[index]
        titleLabel.text = page.title
        subtitleLabel.text = page.subtitle
        pageControl.currentPage = index
        imageView.image = images[index]
        if images[index] == nil { load(index, from: page.imageURL) }
        var actions: [UNNotificationAction] = []
        if index > 0 { actions.append(UNNotificationAction(identifier: Self.previousAction, title: previousTitle)) }
        if index < pages.count - 1 { actions.append(UNNotificationAction(identifier: Self.nextAction, title: nextTitle)) }
        actions.append(
            UNNotificationAction(identifier: "\(HeraldStory.pageActionPrefix)\(index)", title: openTitle, options: [.foreground])
        )
        extensionContext?.notificationActions = actions
    }

    /// Content extensions have little memory: a page is decoded near the drawn size, never at full resolution. The cap is
    /// on the long edge and the 3:2 box is aspect-filled, so twice the width keeps a portrait photo sharp.
    private var maxPixelSize: Int { Int(2 * max(view.bounds.width, 320) * traitCollection.displayScale) }

    static func decode(_ file: URL, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image)
    }

    /// A page whose image the service extension couldn't attach: downloaded here, at most `HeraldRichPush.maxBytes`.
    private func load(_ i: Int, from url: URL) {
        let maxPixelSize = maxPixelSize
        Task { [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = HeraldRichPush.defaultTimeout
            guard let (file, _) = try? await HeraldRichPush.download(request, limit: HeraldRichPush.maxBytes, session: .shared)
            else { return }
            let image = HeraldStoryViewController.decode(file, maxPixelSize: maxPixelSize)
            try? FileManager.default.removeItem(at: file)
            guard let image else { return }
            await MainActor.run {
                guard let self else { return }
                self.images[i] = image
                if self.index == i { self.imageView.image = image }
            }
        }
    }
}
#endif
