import SwiftUI
import UIKit

struct ReaderIllustration: Hashable {
    let range: NSRange
    let address: String
}

private final class ReaderIllustrationAttachment: NSTextAttachment {
    let illustration: ReaderIllustration
    let renderedRange: NSRange
    let characterIndex: Int
    var didRequest = false
    var task: Task<Void, Never>?
    var picture: UIImage?
    private var drawing: UIImage?

    init(_ illustration: ReaderIllustration, renderedRange: NSRange, characterIndex: Int) {
        self.illustration = illustration
        self.renderedRange = renderedRange
        self.characterIndex = characterIndex
        super.init(data: nil, ofType: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshDrawing() { drawing = nil }

    override func image(forBounds imageBounds: CGRect, textContainer: NSTextContainer?, characterIndex: Int) -> UIImage? {
        let size = imageBounds.size
        guard size.width >= 1, size.height >= 1 else { return nil }
        if let drawing, drawing.size == size { return drawing }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            if let picture {
                let scale = min(size.width / picture.size.width, size.height / picture.size.height)
                let width = picture.size.width * scale, height = picture.size.height * scale
                picture.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                                        width: width, height: height))
            } else {
                let label = (didRequest && task == nil ? "插图加载失败" : "插图加载中…") as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 13), .foregroundColor: UIColor.secondaryLabel
                ]
                let labelSize = label.size(withAttributes: attributes)
                label.draw(at: CGPoint(x: (size.width - labelSize.width) / 2, y: (size.height - labelSize.height) / 2),
                           withAttributes: attributes)
            }
        }
        drawing = rendered
        return rendered
    }

    /// Keep both ranges so progress and bookmarks still address the source text
    /// after each image tag becomes a single attachment glyph.
    static func body(_ text: String, illustrations: [ReaderIllustration],
                     attributes: [NSAttributedString.Key: Any]) -> (NSAttributedString, [ReaderIllustrationAttachment]) {
        guard !illustrations.isEmpty else { return (NSAttributedString(string: text, attributes: attributes), []) }
        let original = text as NSString
        let body = NSMutableAttributedString(string: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let imageAttributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 1), .paragraphStyle: paragraph]
        var cursor = 0
        var attachments: [ReaderIllustrationAttachment] = []
        for illustration in illustrations {
            let start = illustration.range.location, end = NSMaxRange(illustration.range)
            guard start >= cursor, end > start, end <= original.length else { continue }
            let leadingBreak = start > cursor && original.character(at: start - 1) != 10
            let trailingBreak = end == original.length || original.character(at: end) != 10
            body.append(NSAttributedString(string: original.substring(with: NSRange(location: cursor, length: start - cursor)),
                                           attributes: attributes))
            let renderedStart = body.length
            if leadingBreak { body.append(NSAttributedString(string: "\n", attributes: attributes)) }
            let attachment = ReaderIllustrationAttachment(illustration,
                renderedRange: NSRange(location: renderedStart, length: 1 + (leadingBreak ? 1 : 0) + (trailingBreak ? 1 : 0)),
                characterIndex: body.length)
            var attachmentAttributes = imageAttributes
            attachmentAttributes[.attachment] = attachment
            body.append(NSAttributedString(string: "\u{FFFC}", attributes: attachmentAttributes))
            body.append(NSAttributedString(string: "\n", attributes: imageAttributes))
            cursor = end + (trailingBreak ? 0 : 1)
            attachments.append(attachment)
        }
        body.append(NSAttributedString(string: original.substring(from: cursor), attributes: attributes))
        return (body, attachments)
    }
}

struct ReaderTextPage {
    let offset: CGFloat
    let height: CGFloat
    let characterRange: NSRange

    /// TextKit line fragments include line/paragraph spacing and mixed fonts.
    /// A page break must fall between these fragments, never through a glyph.
    @MainActor static func layout(in view: UITextView, height: CGFloat,
                                  fitsTrailingLineSpacing: Bool = false) -> [ReaderTextPage] {
        let manager = view.layoutManager
        manager.ensureLayout(for: view.textContainer)
        let text = view.textStorage.string as NSString
        var pages: [ReaderTextPage] = []
        var startY: CGFloat = 0
        var endY: CGFloat = 0
        var startGlyph = 0
        var endGlyph = 0
        func appendPage() {
            guard endGlyph > startGlyph else { return }
            let glyphs = NSRange(location: startGlyph, length: endGlyph - startGlyph)
            let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            pages.append(.init(offset: startY, height: endY - startY, characterRange: characters))
        }
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) {
            rect, _, _, glyphs, _ in
            var bottom = rect.maxY
            let pageBottom = startY + height
            if fitsTrailingLineSpacing, endGlyph > startGlyph, bottom > pageBottom + 0.01 {
                let characters = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                let end = NSMaxRange(characters)
                // A wrapped line's fragment includes the gap to the next line.
                // Use that space at a page break while keeping the whole line visible.
                if characters.length > 0, end < text.length,
                   let last = Unicode.Scalar(text.character(at: end - 1)), !CharacterSet.newlines.contains(last),
                   let style = view.textStorage.attribute(.paragraphStyle, at: characters.location,
                                                          effectiveRange: nil) as? NSParagraphStyle,
                   bottom - style.lineSpacing <= pageBottom {
                    bottom = pageBottom
                }
            }
            if endGlyph > startGlyph, bottom > pageBottom + 0.01 {
                appendPage()
                startY = rect.minY
                startGlyph = glyphs.location
            }
            endY = bottom
            endGlyph = NSMaxRange(glyphs)
        }
        appendPage()
        return pages
    }
}

/// One page-turn animation. In-chapter turns and chapter changes both go
/// through this mapping so a chapter boundary cannot drift into a different
/// (or missing) transition than an ordinary turn.
enum ReaderPageTurnAnimation: Equatable {
    case none
    case cover(reversed: Bool)
    case push(reversed: Bool)
    case curl(reversed: Bool)
    case scroll

    static func style(pageAnimation: Int, isEInkMode: Bool, direction: Int) -> ReaderPageTurnAnimation {
        switch isEInkMode ? 4 : pageAnimation {
        case 4: return .none
        case 0: return .cover(reversed: direction < 0)
        case 1: return .push(reversed: direction < 0)
        case 2: return .curl(reversed: direction < 0)
        default: return .scroll
        }
    }

    /// Only the steady-scroll appearance animates the content offset itself;
    /// every other appearance animates the layer transition instead.
    var animatesOffset: Bool {
        if case .scroll = self { return true }
        return false
    }
}

/// The book page owns its running head, text and folio. System controls stay
/// outside this host, so a turn never animates the navigation bar or menu.
@MainActor final class ReaderPageTurnSurface {
    weak var view: UIView?
    /// Version of the chrome content (title, folio, margins, theme). The
    /// renderer treats a different identity as a different page.
    var appearanceIdentity = 0
    /// Full-surface transparent chrome for a 1-based page and total. The
    /// container installs this from its SwiftUI content.
    var renderChrome: ((Int, Int, CGSize) -> UIImage)?
    private var chromeRenderer: ReaderChromeImageRenderer?

    func configureChrome<Chrome: View>(
        identity: Int,
        environment: EnvironmentValues,
        @ViewBuilder content: @escaping (Int, Int) -> Chrome
    ) {
        appearanceIdentity = identity
        let renderer = chromeRenderer ?? ReaderChromeImageRenderer(limit: 4)
        chromeRenderer = renderer
        renderer.update(identity: identity, environment: environment) { page, total in
            AnyView(content(page, total))
        }
        renderChrome = { [weak self] page, total, size in
            let view = self?.view
            let scale = view?.window?.screen.scale
                ?? view?.traitCollection.displayScale
                ?? 2
            // A failed offscreen render is an empty image, never a stale one.
            return renderer.image(
                page: page,
                total: total,
                size: size,
                scale: scale,
                windowScene: view?.window?.windowScene
            ) ?? UIImage()
        }
    }
}


struct ReaderPageTurnContainer<Content: View>: UIViewControllerRepresentable {
    @Environment(\.self) private var environment
    let surface: ReaderPageTurnSurface
    let content: Content

    let appearanceIdentity: Int
    let chrome: ((Int, Int) -> AnyView)?

    init(
        surface: ReaderPageTurnSurface,
        appearanceIdentity: Int = 0,
        chrome: ((Int, Int) -> AnyView)? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.surface = surface
        self.appearanceIdentity = appearanceIdentity
        self.chrome = chrome
        self.content = content()
    }

    struct Page: View {
        let content: Content
        let environment: EnvironmentValues

        var body: some View {
            // Copy presentation values, not SwiftUI's private accessibility
            // tree or navigation ownership into a second hosting controller.
            content
                .environment(\.colorScheme, environment.colorScheme)
                .environment(\.dynamicTypeSize, environment.dynamicTypeSize)
                .environment(\.layoutDirection, environment.layoutDirection)
                .environment(\.locale, environment.locale)
        }
    }

    final class Controller: UIViewController {
        let host: UIHostingController<Page>

        init(page: Page) {
            host = UIHostingController(rootView: page)
            super.init(nibName: nil, bundle: nil)
            // The outer reader already accounts for camera, hinge and bars.
            if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Use init(page:)") }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            host.view.backgroundColor = .clear
            addChild(host)
            host.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: view.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
            host.didMove(toParent: self)
        }
    }


    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller(page: Page(content: content, environment: environment))
        surface.view = controller.view
        installChrome()
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        surface.view = controller.view
        controller.host.rootView = Page(content: content, environment: environment)
        installChrome()
    }

    private func installChrome() {
        surface.appearanceIdentity = appearanceIdentity
        guard let chrome else { return }
        surface.configureChrome(
            identity: appearanceIdentity,
            environment: environment,
            content: chrome
        )
    }
}


private final class ReaderLayoutTextView: UITextView {
    var onLayout: ((UITextView) -> Void)?
    var beforeLayout: ((UITextView) -> Void)?
    var spreadGap: CGFloat?
    private var reportedSize = CGSize.zero
    private var reportedContentSize = CGSize.zero

    override func layoutSubviews() {
        applySpreadContainer()
        beforeLayout?(self)
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0,
              bounds.size != reportedSize || contentSize != reportedContentSize else { return }
        reportedSize = bounds.size
        reportedContentSize = contentSize
        onLayout?(self)
    }

    /// A spread lays out the chapter in a single column whose width equals one
    /// page's text box. The leading page is drawn by the text view itself; the
    /// trailing page is drawn from the same layout manager by ReaderSpreadPageView.
    func applySpreadContainer() {
        let container = textContainer
        guard let gap = spreadGap, bounds.width > 0 else {
            // Keep the tracked width explicit before re-enabling tracking so
            // pagination keys never read a stale column width.
            if bounds.width > 0 {
                let tracked = max(bounds.width - textContainerInset.left - textContainerInset.right, 1)
                if abs(container.size.width - tracked) > 0.01 {
                    var size = container.size
                    size.width = tracked
                    container.size = size
                }
            }
            if !container.widthTracksTextView { container.widthTracksTextView = true }
            return
        }
        let pageWidth = max((bounds.width - gap) / 2, 1)
        let width = max(pageWidth - textContainerInset.left - textContainerInset.right, 1)
        if container.widthTracksTextView { container.widthTracksTextView = false }
        var size = container.size
        let needsHeight = size.height < 1
        if needsHeight { size.height = 10_000_000 }
        size.width = width
        guard abs(container.size.width - width) > 0.01 || needsHeight else { return }
        container.size = size
    }
}

/// Draws the trailing page of a spread from the leading UITextView's layout
/// manager. Drawing straight from TextKit avoids per-frame snapshots.
private final class ReaderSpreadPageView: UIView {
    weak var textView: UITextView?
    var glyphRange = NSRange(location: 0, length: 0)
    var pageOffset: CGFloat = 0
    var pageHeight: CGFloat = 0
    var viewportHeight: CGFloat = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = false
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let textView, glyphRange.length > 0, let context = UIGraphicsGetCurrentContext() else { return }
        let inset = textView.textContainerInset
        let clip = CGRect(x: bounds.minX, y: inset.top, width: bounds.width,
                          height: max(min(pageHeight, viewportHeight), 0))
        drawReaderPageGlyphs(in: textView, glyphRange: glyphRange, pageOffset: pageOffset,
                             x: bounds.minX, clip: clip, context: context)
    }
}

/// Draws one page's glyphs with the page top at the column's text inset.
/// `pageOffset` and `glyphRange` are in layout-manager coordinates.
private func drawReaderPageGlyphs(in textView: UITextView, glyphRange: NSRange, pageOffset: CGFloat,
                                  x: CGFloat, clip: CGRect, context: CGContext) {
    guard glyphRange.length > 0 else { return }
    let manager = textView.layoutManager
    manager.ensureLayout(for: textView.textContainer)
    let inset = textView.textContainerInset
    context.saveGState()
    context.clip(to: clip)
    manager.drawGlyphs(forGlyphRange: glyphRange,
                       at: CGPoint(x: x + inset.left, y: inset.top - pageOffset))
    context.restoreGState()
}

struct ReaderTextView: UIViewRepresentable {
    let text: String
    let title: String
    let previousTitle: String?
    let previousText: String
    let isPreviousReady: Bool
    let continuationTitle: String?
    let continuationText: String
    let isContinuationReady: Bool
    let isVolume: Bool
    let fontSize: Double
    let fontPath: String
    var fontRevision = 0
    let letterSpacing: Double
    let lineSpacing: Double
    let paragraphSpacing: Double
    let paragraphIndent: String
    let paddingLeft: Double
    let paddingRight: Double
    let paddingTop: Double
    let paddingBottom: Double
    let headerInset: Double
    let footerInset: Double
    let fontWeight: Int
    let titleMode: Int
    let titleSize: Double
    let titleTopSpacing: Double
    let titleBottomSpacing: Double
    let underlineMode: Int
    let isSelectable: Bool
    let fullJustify: Bool
    let pageAnimation: Int
    let isEInkMode: Bool
    let clickActions: [Int]
    let backgroundColor: UIColor
    let foregroundColor: UIColor
    let requestedPosition: Int
    let jumpPosition: Int?
    let renderRevision: Int
    @Binding var readerPosition: Int
    @Binding var pageRanges: [NSRange]
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    let isAutoReading: Bool
    let isAutoReadPaused: Bool
    let isLoadingNextChapter: Bool
    let secondsPerScreen: Double
    let onReachedEnd: (Int) -> Void
    let onReachedStart: (Int) -> Void
    let onEnteredPrevious: (Int) -> Void
    let onEnteredContinuation: (Int) -> Void
    let onDeferredRender: () -> Void
    let onCancelNextLoading: () -> Void
    let onPageChanged: () -> Void
    let onTapAction: (Int) -> Void
    var holdsDisplayedPage = false
    var chapterGeneration = 0
    /// Non-nil enables the two-column spread. The value is the measured gap
    /// between two equal page rectangles; each page keeps the normal text
    /// container insets inside its own column.
    var spreadGap: CGFloat? = nil
    /// Optional accessibility identifier for the trailing page, which is
    /// drawn outside the UITextView's own text container.
    var spreadSecondIdentifier: String? = nil
    /// Direction of the chapter change that produced `chapterGeneration`:
    /// `+1`/`-1` when a page turn ran off the chapter edge, `0` for jumps
    /// (directory, bookmark, menu) which swap content without animation.
    var chapterTurnDirection = 0
    /// Runs after the chapter turn animation has been installed. Clearing the
    /// direction synchronously inside `updateUIView` would mutate SwiftUI
    /// state during the view update.
    var onChapterTurnConsumed: () -> Void = {}
    var pageTurnSurface: ReaderPageTurnSurface?
    var pageBackgroundImage: UIImage?
    var pagePaperColor: UIColor?
    var illustrations: [ReaderIllustration] = []
    var loadIllustration: ((String) async throws -> UIImage)?

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UITextView {
        // Pagination uses NSLayoutManager. Start in TextKit 1 rather than
        // switching a TextKit 2 view after its content size has been computed.
        let view: ReaderLayoutTextView
        if #available(iOS 16.0, *) {
            view = ReaderLayoutTextView(usingTextLayoutManager: false)
        } else {
            view = ReaderLayoutTextView(frame: .zero)
        }
        view.beforeLayout = { [weak coordinator = context.coordinator] view in
            guard let coordinator, !coordinator.isApplyingContent else { return }
            coordinator.sizeIllustrations(in: view)
        }
        view.onLayout = { [weak coordinator = context.coordinator] view in
            guard let coordinator, !coordinator.parent.holdsDisplayedPage, !coordinator.isApplyingContent else { return }
            coordinator.restorePendingPage(in: view)
            coordinator.reflowViewportIfNeeded(in: view)
            coordinator.reportPage(in: view)
            coordinator.reportPageRanges(in: view)
            // A settled page is the moment to photograph the next turn, so the
            // first drag after opening the book does not pay for it.
            coordinator.scheduleCurlPrewarm(in: view)
        }
        view.accessibilityIdentifier = "reader.text"
        let effectivePageAnimation = isEInkMode ? 4 : pageAnimation
        view.backgroundColor = backgroundColor
        view.isOpaque = backgroundColor != .clear
        view.delegate = context.coordinator
        view.isEditable = false
        view.isSelectable = false
        view.alwaysBounceVertical = effectivePageAnimation == 3
        view.isScrollEnabled = true
        view.panGestureRecognizer.isEnabled = effectivePageAnimation == 3
        view.textContainer.lineFragmentPadding = 4
        view.spreadGap = spreadGap
        view.showsVerticalScrollIndicator = false
        view.contentInsetAdjustmentBehavior = .never
        view.isPagingEnabled = false
        view.decelerationRate = effectivePageAnimation == 3 ? .normal : .fast
        context.coordinator.installDisplayLink(for: view)
        context.coordinator.installGestures(on: view)
        context.coordinator.updateInteractionMode(on: view, isScrollMode: effectivePageAnimation == 3)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let wasHoldingPage = context.coordinator.parent.holdsDisplayedPage
        let chapterChanged = context.coordinator.parent.chapterGeneration != chapterGeneration
        context.coordinator.parent = self
        if holdsDisplayedPage {
            if !wasHoldingPage { context.coordinator.holdDisplayedPage() }
            return
        }
        let viewportSizeChanged = effectiveScrollViewportChanged(in: view, coordinator: context.coordinator)
        let effectivePageAnimation = isEInkMode ? 4 : pageAnimation
        view.isSelectable = false
        view.alwaysBounceVertical = effectivePageAnimation == 3
        view.isScrollEnabled = true
        view.panGestureRecognizer.isEnabled = effectivePageAnimation == 3
        view.showsVerticalScrollIndicator = false
        view.isPagingEnabled = false
        view.decelerationRate = effectivePageAnimation == 3 ? .normal : .fast
        context.coordinator.updateInteractionMode(on: view, isScrollMode: effectivePageAnimation == 3)
        view.backgroundColor = backgroundColor
        view.isOpaque = backgroundColor != .clear
        view.isSelectable = false
        view.selectedRange = NSRange(location: 0, length: 0)
        view.resignFirstResponder()
        let contentKey = text.hashValue
        var primaryHasher = Hasher()
        primaryHasher.combine(title)
        primaryHasher.combine(contentKey)
        let primaryContentKey = primaryHasher.finalize()
        let showsContinuation = effectivePageAnimation == 3 && isContinuationReady && continuationTitle != nil
        let showsPrevious = showsContinuation && isPreviousReady && previousTitle != nil
        let adjacentContentKey = "\(showsPrevious)|\(previousTitle ?? "")|\(previousText)|\(showsContinuation)|\(continuationTitle ?? "")|\(continuationText)".hashValue
        let displaysTitle = titleMode != 2 || isVolume
        let titlePrefix = displaysTitle && !title.isEmpty ? title + "\n" : ""
        let baseStyleKey = "\(contentKey)|\(adjacentContentKey)|\(title)|\(isVolume)|\(fontSize)|\(fontPath)|\(fontRevision)|\(letterSpacing)|\(lineSpacing)|\(paragraphSpacing)|\(paragraphIndent)|\(paddingLeft)|\(paddingRight)|\(paddingTop)|\(paddingBottom)|\(headerInset)|\(footerInset)|\(fontWeight)|\(titleMode)|\(titleSize)|\(titleTopSpacing)|\(titleBottomSpacing)|\(underlineMode)|\(isSelectable)|\(fullJustify)|\(effectivePageAnimation)|\(spreadGap ?? -1)|\(foregroundColor.hash)"
        let styleKey = illustrations.isEmpty ? baseStyleKey : "\(baseStyleKey)|\(illustrations.hashValue)"
        if chapterChanged || context.coordinator.styleKey != styleKey {
            if context.coordinator.shouldDeferRender(in: view) {
                context.coordinator.needsDeferredRender = true
                return
            }
            let primaryContentChanged = chapterChanged || context.coordinator.primaryContentKey != primaryContentKey
            let position = primaryContentChanged ? requestedPosition : context.coordinator.positionForReflow(in: view)
            context.coordinator.resetAutoReadForPageChange()
            context.coordinator.resetPageRangeRetry()
            context.coordinator.contentKey = contentKey
            context.coordinator.primaryContentKey = primaryContentKey
            context.coordinator.styleKey = styleKey
            let typography = ReaderTypography(configuration: self)
            let bodyAttributes = typography.bodyAttributes
            let rendered = NSMutableAttributedString(string: "")
            context.coordinator.previousBodyStart = nil
            context.coordinator.previousBodyEnd = nil
            context.coordinator.continuationSectionStart = nil
            context.coordinator.continuationBodyStart = nil
            if showsPrevious {
                let previousHeading = displaysTitle ? (previousTitle ?? "") + "\n" : ""
                rendered.append(NSAttributedString(string: previousHeading, attributes: typography.headingAttributes))
                context.coordinator.previousBodyStart = rendered.length
                rendered.append(NSAttributedString(
                    string: previousText.isEmpty ? String(repeating: "\n", count: 80) : previousText,
                    attributes: bodyAttributes
                ))
                context.coordinator.previousBodyEnd = rendered.length
                rendered.append(NSAttributedString(string: "\n\n", attributes: bodyAttributes))
            }
            context.coordinator.currentSectionStart = rendered.length
            if !titlePrefix.isEmpty {
                rendered.append(NSAttributedString(string: titlePrefix, attributes: typography.headingAttributes))
            }
            context.coordinator.renderedPrefixLength = rendered.length
            let (body, illustrations) = ReaderIllustrationAttachment.body(text, illustrations: illustrations, attributes: bodyAttributes)
            rendered.append(body)
            context.coordinator.currentBodyEnd = rendered.length
            if showsContinuation {
                rendered.append(NSAttributedString(string: "\n\n", attributes: bodyAttributes))
                context.coordinator.continuationSectionStart = rendered.length
                let continuationHeading = displaysTitle ? (continuationTitle ?? "") + "\n" : ""
                rendered.append(NSAttributedString(string: continuationHeading, attributes: typography.headingAttributes))
                context.coordinator.continuationBodyStart = rendered.length
                rendered.append(NSAttributedString(
                    string: continuationText.isEmpty ? String(repeating: "\n", count: 80) : continuationText,
                    attributes: bodyAttributes
                ))
            }
            let applyContent = {
                context.coordinator.isApplyingContent = true
                view.textContainerInset = .init(
                    top: CGFloat(paddingTop + headerInset),
                    left: CGFloat(paddingLeft),
                    bottom: CGFloat(paddingBottom + footerInset),
                    right: CGFloat(paddingRight)
                )
                if let layoutView = view as? ReaderLayoutTextView,
                   layoutView.spreadGap != spreadGap || !illustrations.isEmpty {
                    layoutView.spreadGap = spreadGap
                    layoutView.applySpreadContainer()
                }
                view.textStorage.setAttributedString(rendered)
                context.coordinator.replaceIllustrations(illustrations, in: view)
                context.coordinator.isApplyingContent = false
                // Publish the new text height before scrolling: right after
                // setAttributedString the scroll view still reports the previous
                // content size, so a last-page offset would clamp to the top.
                view.layoutIfNeeded()
                context.coordinator.scroll(to: position, in: view, preservingAnchor: !primaryContentChanged)
            }
            if chapterChanged, effectivePageAnimation != 3, chapterTurnDirection != 0 {
                // A page turn crossed the chapter edge: enter the new chapter
                // with the configured animation instead of an instant swap.
                context.coordinator.isTurningPage = true
                let style = ReaderPageTurnAnimation.style(
                    pageAnimation: pageAnimation,
                    isEInkMode: isEInkMode,
                    direction: chapterTurnDirection
                )
                context.coordinator.runTurn(style, in: view, chapterTurn: true, animation: applyContent) {
                    [weak coordinator = context.coordinator] in
                    coordinator?.isTurningPage = false
                    DispatchQueue.main.async { coordinator?.parent.onChapterTurnConsumed() }
                }
            } else {
                applyContent()
                // A turn that crossed the chapter edge without the transition
                // still owns the flag: release it so taps and drags work again.
                context.coordinator.isTurningPage = false
            }
            let generation = context.coordinator.layoutGeneration
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                guard coordinator?.layoutGeneration == generation else { return }
                coordinator?.reportPage(in: view)
                coordinator?.reportPageRanges(in: view)
            }
        } else if viewportSizeChanged {
            context.coordinator.scroll(to: context.coordinator.pendingPagePosition ?? readerPosition, in: view)
            let generation = context.coordinator.layoutGeneration
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                guard coordinator?.layoutGeneration == generation else { return }
                coordinator?.reportPage(in: view)
                coordinator?.reportPageRanges(in: view)
            }
        }
        if let jumpPosition, context.coordinator.lastJumpPosition != jumpPosition {
            context.coordinator.lastJumpPosition = jumpPosition
            context.coordinator.scroll(to: jumpPosition, in: view)
        } else if jumpPosition == nil {
            context.coordinator.lastJumpPosition = nil
        }
        context.coordinator.updateLoadingFooter(in: view, visible: isLoadingNextChapter)
        context.coordinator.updateAutoRead(
            isRunning: isAutoReading,
            isPaused: isAutoReadPaused,
            secondsPerScreen: secondsPerScreen
        )
        // SwiftUI can reset the bindings after the chapter's TextKit layout has
        // already completed. Reconcile them even when the text/style is unchanged.
        if view.bounds.width > 0, view.bounds.height > 0 {
            context.coordinator.reportPage(in: view)
            if pageRanges.isEmpty { context.coordinator.reportPageRanges(in: view) }
        }
    }

    private func effectiveScrollViewportChanged(in view: UITextView, coordinator: Coordinator) -> Bool {
        guard pageAnimation == 3, view.bounds.size != .zero,
              coordinator.lastViewportSize != view.bounds.size else { return false }
        coordinator.lastViewportSize = view.bounds.size
        return true
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: ReaderTextView
        var contentKey = 0
        var primaryContentKey = 0
        var styleKey = ""
        var renderedPrefixLength = 0
        var currentSectionStart = 0
        var currentBodyEnd = 0
        private var illustrations: [ReaderIllustrationAttachment] = []
        private var illustrationSize = CGSize.zero
        var previousBodyStart: Int?
        var previousBodyEnd: Int?
        var continuationSectionStart: Int?
        var continuationBodyStart: Int?
        var lastJumpPosition: Int?
        private(set) var pendingPagePosition: Int?
        private(set) var layoutGeneration = 0
        var lastViewportSize = CGSize.zero
        private var viewportAnchor: Int?
        private var reflowedPage: Int?
        private var isAutoReading = false
        private var isAutoReadPaused = false
        private var secondsPerScreen = 10.0
        private weak var textView: UITextView?
        private var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        private var isUserDragging = false
        private var lastDragOffsetY: CGFloat = 0
        private var dragDirection = 0
        private var didReachEnd = false
        private var didReachStart = false
        private var didEnterPrevious = false
        private var didEnterContinuation = false
        private var pendingPreviousPosition: Int?
        private var pendingContinuationPosition: Int?
        var needsDeferredRender = false
        var isApplyingContent = false
        fileprivate var isTurningPage = false
        private var isRenderingAutoPage = false
        private var chapterCurlSnapshot: UIImage?
        private var curlGrabY: CGFloat = 0.65
        private weak var curlStagingCover: UIImageView?
        private weak var curlPan: UIPanGestureRecognizer?
        private var curlTurn: ReaderCurlTurn?
        private var curlOriginOffset: CGFloat = 0
        private var curlDestinationOffset: CGFloat = 0
        private var curlFlip: CGFloat = 1
        private var curlReversed = false
        private var curlWidth: CGFloat = 1
        private var curlAmount: CGFloat = 0
        /// Only a finger-driven leaf accepts tracking; a tap's leaf settles on its own.
        private var curlTracksFinger = false
        /// The turn's destination is already in the live text view, under the leaf that covers it.
        private var curlCommitted = false
        private var lastReportedPage: Int?
        private var isScrollMode = false
        /// Idle-prepared whole pages and atlases for the current, previous and
        /// next turn. Bounded by the store, and keyed by everything a page
        /// depends on, so a stale generation can never be served.
        private let preparedTurns = ReaderPagePreparationStore(limit: 3)
        /// The idle warm-up runs once per page and is cleared when its delayed
        /// block fires, so a page resting still cannot queue duplicate work.
        private var curlPrewarmScheduled = false
        /// Captured at the start of a tap or drag, before any snapshot or atlas
        /// work, so the first-present measurement includes preparation but
        /// never claims to start at the physical touch.
        private var turnInputUptime: CFTimeInterval?
        private var autoPageProgress: CGFloat = 0
        private var eInkElapsed: CFTimeInterval = 0
        private var eInkPageInterval: CFTimeInterval = 10
        private var autoPageTarget: CGFloat?
        private weak var autoPageOverlay: UIImageView?
        private var pageRangeRetryCount = 0
        private weak var nextSwipe: UISwipeGestureRecognizer?
        private weak var previousSwipe: UISwipeGestureRecognizer?
        private weak var readerTap: UITapGestureRecognizer?
        private weak var loadingFooter: UIView?
        private var didRequestLoadingCancellation = false
        private var cachedPages: [ReaderTextPage] = []
        private var paginationKey = ""
        private let pageMask = CAShapeLayer()
        private weak var spreadPageView: ReaderSpreadPageView?
        private var isSpreadAnchorTrailing = false
        private var spreadAnchorOffset: CGFloat = 0

        init(parent: ReaderTextView) { self.parent = parent }

        func installDisplayLink(for view: UITextView) {
            textView = view
            let link = CADisplayLink(target: self, selector: #selector(step(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func installGestures(on view: UITextView) {
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.delaysTouchesBegan = false
            tap.cancelsTouchesInView = false
            tap.delegate = self
            view.addGestureRecognizer(tap)
            readerTap = tap
            let next = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            next.direction = .left
            view.addGestureRecognizer(next)
            let previous = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            previous.direction = .right
            previous.delegate = self
            view.addGestureRecognizer(previous)
            nextSwipe = next
            previousSwipe = previous
            // Curl mode is carried by the finger: the pan moves the leaf with
            // the touch and the swipes stay out of the way so one gesture can
            // never turn two pages.
            let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            view.addGestureRecognizer(pan)
            curlPan = pan
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === readerTap || otherGestureRecognizer === readerTap
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            gestureRecognizer === previousSwipe && (otherGestureRecognizer as? UIScreenEdgePanGestureRecognizer)?.edges.contains(.left) == true
        }

        func updateInteractionMode(on view: UITextView, isScrollMode: Bool) {
            self.isScrollMode = isScrollMode
            // The scroll reader owns the vertical pan gesture. Horizontal
            // swipe recognizers must be disabled there or UIKit can cancel the
            // pan before the user reaches the end of a long chapter.
            let isCurl = !isScrollMode && parent.pageAnimation == 2 && !parent.isEInkMode
            // Reduced Motion removes the leaf, not the horizontal page turn: the
            // swipes take over instead of both recognizers being disabled.
            curlPan?.isEnabled = isCurl && !UIAccessibility.isReduceMotionEnabled
            nextSwipe?.isEnabled = !isScrollMode && (isCurl ? UIAccessibility.isReduceMotionEnabled : true)
            previousSwipe?.isEnabled = !isScrollMode && (isCurl ? UIAccessibility.isReduceMotionEnabled : true)
            view.panGestureRecognizer.isEnabled = isScrollMode
            view.alwaysBounceVertical = isScrollMode
            view.isPagingEnabled = false
            view.showsVerticalScrollIndicator = false
        }

        func updateLoadingFooter(in view: UITextView, visible: Bool) {
            if parent.pageAnimation != 3 {
                loadingFooter?.removeFromSuperview()
                loadingFooter = nil
                return
            }
            if !visible {
                loadingFooter?.removeFromSuperview()
                loadingFooter = nil
                view.contentInset.bottom = 0
                didRequestLoadingCancellation = false
                return
            }
            let footer: UIView
            if let loadingFooter {
                footer = loadingFooter
            } else {
                let container = UIView()
                container.isUserInteractionEnabled = false
                let indicator = UIActivityIndicatorView(style: .medium)
                indicator.color = parent.foregroundColor.withAlphaComponent(0.65)
                indicator.startAnimating()
                let label = UILabel()
                label.text = "正在加载下一章…"
                label.textColor = parent.foregroundColor.withAlphaComponent(0.65)
                label.font = .systemFont(ofSize: 13)
                let stack = UIStackView(arrangedSubviews: [indicator, label])
                stack.axis = .horizontal
                stack.spacing = 8
                stack.alignment = .center
                stack.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(stack)
                NSLayoutConstraint.activate([
                    stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                    stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
                ])
                view.addSubview(container)
                loadingFooter = container
                footer = container
            }
            view.contentInset.bottom = 64
            footer.frame = CGRect(x: 0, y: view.contentSize.height, width: view.bounds.width, height: 52)
        }

        func shouldDeferRender(in view: UITextView) -> Bool {
            parent.pageAnimation == 3 && (isUserDragging || view.isDragging || view.isDecelerating)
        }

        func holdDisplayedPage() {
            layoutGeneration &+= 1
            isAutoReadPaused = true
        }
        func invalidate() {
            illustrations.forEach { $0.task?.cancel() }
            preparedTurns.removeAll()
            ReaderCurlTurn.clearCache(for: preparedTurns.renderer)
            layoutGeneration &+= 1
            chapterCurlSnapshot = nil
            curlStagingCover?.removeFromSuperview()
            resetAutoPage()
            curlTurn?.cancelImmediately()
            curlTurn = nil
            curlCommitted = false
            isTurningPage = false
            displayLink?.invalidate()
            displayLink = nil
        }

        func updateAutoRead(isRunning: Bool, isPaused: Bool, secondsPerScreen: Double) {
            let wasRunning = isAutoReading
            let wasPaused = isAutoReadPaused
            self.isAutoReading = isRunning
            isAutoReadPaused = isPaused
            self.secondsPerScreen = max(1, secondsPerScreen)
            if wasRunning && !isRunning {
                resetAutoPage()
            } else if !wasRunning && isRunning {
                didReachEnd = false
                lastTimestamp = 0
                eInkPageInterval = self.secondsPerScreen
            } else if isPaused || wasPaused != isPaused {
                lastTimestamp = 0
            }
        }

        func resetAutoReadForPageChange() {
            didReachEnd = false
            didReachStart = false
            lastReportedPage = nil
            didEnterPrevious = false
            didEnterContinuation = false
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            resetAutoPage()
        }

        func positionForReflow(in view: UITextView) -> Int {
            pendingPagePosition ?? viewportAnchor ?? contentCharacter(at: view.contentOffset, in: view)
        }

        fileprivate func replaceIllustrations(_ replacements: [ReaderIllustrationAttachment], in view: UITextView) {
            for attachment in illustrations { attachment.task?.cancel() }
            illustrations = replacements
            illustrationSize = .zero
            sizeIllustrations(in: view)
        }

        fileprivate func sizeIllustrations(in view: UITextView) {
            guard !illustrations.isEmpty, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let width = max(floor(view.textContainer.size.width - 2 * view.textContainer.lineFragmentPadding), 1)
            // A point of baseline leading remains even with the small attachment font.
            let height = max(min(width, floor(readingViewportHeight(for: view) - 2)), 1)
            let size = CGSize(width: width, height: height)
            guard size != illustrationSize else { return }
            illustrationSize = size
            paginationKey = ""
            for attachment in illustrations {
                attachment.bounds = CGRect(origin: .zero, size: size)
                attachment.refreshDrawing()
                view.layoutManager.invalidateLayout(forCharacterRange: attachmentRange(attachment), actualCharacterRange: nil)
            }
        }

        private func attachmentRange(_ attachment: ReaderIllustrationAttachment) -> NSRange {
            NSRange(location: renderedPrefixLength + attachment.characterIndex, length: 1)
        }

        private func loadNearbyIllustrations(in view: UITextView) {
            guard !illustrations.isEmpty, let load = parent.loadIllustration,
                  !parent.holdsDisplayedPage, !isApplyingContent else { return }
            let pages = pages(in: view)
            guard !pages.isEmpty else { return }
            let index = pageIndex(in: view, pages: pages)
            let reach = isSpreadPaged ? 2 : 1
            let span = NSUnionRange(pages[max(0, index - reach)].characterRange,
                                    pages[min(index + 2 * reach - 1, pages.count - 1)].characterRange)
            for attachment in illustrations where !attachment.didRequest && NSLocationInRange(attachmentRange(attachment).location, span) {
                let address = attachment.illustration.address
                attachment.didRequest = true
                attachment.task = Task { [weak self, weak view, weak attachment] in
                    let picture = try? await load(address)
                    guard !Task.isCancelled, let self, let view, let attachment else { return }
                    attachment.task = nil
                    attachment.picture = picture
                    attachment.refreshDrawing()
                    view.layoutManager.invalidateDisplay(forCharacterRange: self.attachmentRange(attachment))
                    view.setNeedsDisplay()
                    self.spreadPageView?.setNeedsDisplay()
                    self.preparedTurns.removeAll()
                    ReaderCurlTurn.clearCache(for: self.preparedTurns.renderer)
                    self.scheduleCurlPrewarm(in: view)
                }
            }
        }

        private func renderedBodyOffset(_ displayOffset: Int) -> Int {
            var shift = 0
            for attachment in illustrations {
                let range = attachment.illustration.range
                if displayOffset < range.location { break }
                if displayOffset < NSMaxRange(range) { return attachment.characterIndex }
                shift = NSMaxRange(attachment.renderedRange) - NSMaxRange(range)
            }
            return displayOffset + shift
        }

        private func displayBodyOffset(_ renderedOffset: Int) -> Int {
            var shift = 0
            for attachment in illustrations {
                let range = attachment.renderedRange
                if renderedOffset < range.location { break }
                if renderedOffset < NSMaxRange(range) { return attachment.illustration.range.location }
                shift = NSMaxRange(attachment.illustration.range) - NSMaxRange(range)
            }
            return renderedOffset + shift
        }

        func scroll(to characterPosition: Int, in view: UITextView, preservingAnchor: Bool = false) {
            guard !view.text.isEmpty else { return }
            layoutGeneration &+= 1
            if parent.pageAnimation != 3 {
                reflowedPage = nil
                viewportAnchor = preservingAnchor ? characterPosition : nil
                // Another layout pass may already be reading the visible page when
                // this update returns. Apply the chapter position before that pass.
                pendingPagePosition = characterPosition
                restorePendingPage(in: view)
                return
            }
            let generation = layoutGeneration
            let prefix = characterPosition == 0 ? currentSectionStart : renderedPrefixLength
            let location = ReaderPositionResolver.renderedLocation(
                position: characterPosition,
                prefixLength: prefix,
                renderedLength: view.text.utf16.count
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                view.layoutManager.ensureLayout(for: view.textContainer)
                let glyph = view.layoutManager.glyphIndexForCharacter(at: location)
                var point = view.layoutManager.boundingRect(
                    forGlyphRange: NSRange(location: glyph, length: 1),
                    in: view.textContainer
                ).origin
                point.y += view.textContainerInset.top
                let limits = self.scrollLimits(for: view)
                let target = min(
                    max(point.y - view.adjustedContentInset.top, limits.minimum),
                    limits.maximum
                )
                view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            }
        }


        func restorePendingPage(in view: UITextView) {
            guard let position = pendingPagePosition, !isApplyingContent,
                  view.bounds.width > 0, view.bounds.height > 0 else { return }
            isApplyingContent = true
            defer {
                isApplyingContent = false
                if pendingPagePosition == nil { scrollViewDidScroll(view) }
            }
            let pages = pages(in: view)
            guard !pages.isEmpty else { return }
            let location = ReaderPositionResolver.renderedLocation(
                position: renderedBodyOffset(min(position, parent.text.utf16.count)),
                prefixLength: renderedPrefixLength, renderedLength: view.textStorage.length
            )
            // Chapter start includes the heading, even when it fills a page of its own.
            var index = position == 0 ? 0 : pages.firstIndex { NSLocationInRange(location, $0.characterRange) }
                ?? pages.count - 1
            if isSpreadPaged {
                if index % 2 == 1, pages.indices.contains(index - 1),
                   abs(pages[index - 1].offset - view.contentOffset.y) <= 0.5 {
                    // The jump lands on the trailing page of the spread that is
                    // already on screen. Keep the visuals, but anchor the
                    // requested position so the next reflow preserves it.
                    viewportAnchor = position
                    isSpreadAnchorTrailing = true
                    spreadAnchorOffset = view.contentOffset.y
                    lastViewportSize = view.bounds.size
                    pendingPagePosition = nil
                    return
                }
                index -= index % 2
                isSpreadAnchorTrailing = false
            }
            lastViewportSize = view.bounds.size
            if viewportAnchor != nil {
                reflowedPage = index + 1
                lastReportedPage = index + 1
            }
            let target = pages[index].offset
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            pendingPagePosition = nil
        }

        func reflowViewportIfNeeded(in view: UITextView) {
            guard parent.pageAnimation != 3, pendingPagePosition == nil,
                  view.bounds.width > 0, view.bounds.height > 0,
                  lastViewportSize != view.bounds.size, !view.text.isEmpty else { return }
            lastViewportSize = view.bounds.size
            layoutGeneration &+= 1
            resetAutoReadForPageChange()
            let anchor = viewportAnchor ?? parent.readerPosition
            viewportAnchor = anchor
            isApplyingContent = true
            defer { isApplyingContent = false }
            let pages = pages(in: view)
            guard !pages.isEmpty else { return }
            let location = ReaderPositionResolver.renderedLocation(
                position: renderedBodyOffset(min(anchor, parent.text.utf16.count)),
                prefixLength: renderedPrefixLength, renderedLength: view.textStorage.length
            )
            var index = anchor == 0 ? 0 : pages.firstIndex { NSLocationInRange(location, $0.characterRange) }
                ?? pages.count - 1
            if isSpreadPaged { index -= index % 2 }
            reflowedPage = index + 1
            lastReportedPage = index + 1
            view.setContentOffset(CGPoint(x: 0, y: pages[index].offset), animated: false)
        }

        private func readingViewportHeight(for view: UITextView) -> CGFloat {
            if parent.pageAnimation != 3 {
                return max(view.bounds.height - view.textContainerInset.top - view.textContainerInset.bottom, 1)
            }
            return max(
                view.bounds.height
                    - view.adjustedContentInset.top
                    - view.adjustedContentInset.bottom
                    - view.textContainerInset.top
                    - view.textContainerInset.bottom,
                1
            )
        }

        private func scrollLimits(for view: UITextView) -> (minimum: CGFloat, maximum: CGFloat) {
            if parent.pageAnimation != 3 {
                let pages = pages(in: view)
                guard !pages.isEmpty else { return (0, 0) }
                if isSpreadPaged {
                    // Turn targets land on leading pages only, so the last
                    // reachable offset is the last spread's leading page.
                    let last = pages.count - 1 - (pages.count - 1) % 2
                    return (0, pages[last].offset)
                }
                return (0, pages[pages.count - 1].offset)
            }
            let minimum = -view.adjustedContentInset.top
            let maximum = max(
                view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom,
                minimum
            )
            return (minimum, maximum)
        }

        private func pageMetrics(for view: UITextView) -> (current: Int, total: Int) {
            if parent.pageAnimation != 3 {
                let pages = pages(in: view)
                guard !pages.isEmpty else { return (1, 1) }
                // Spreads report their leading physical page so the parent can
                // show both folios and keep bookmarks on the visible page.
                let current = isSpreadPaged
                    ? spreadLeadingIndex(in: view, pages: pages) + 1
                    : pageIndex(in: view, pages: pages) + 1
                return (current, pages.count)
            }
            let pageHeight = readingViewportHeight(for: view)
            if parent.pageAnimation == 3, currentBodyEnd > currentSectionStart {
                view.layoutManager.ensureLayout(for: view.textContainer)
                let glyphCount = view.layoutManager.numberOfGlyphs
                if glyphCount > 0 {
                    let first = min(view.layoutManager.glyphIndexForCharacter(at: currentSectionStart), glyphCount - 1)
                    let last = min(view.layoutManager.glyphIndexForCharacter(at: currentBodyEnd - 1), glyphCount - 1)
                    let start = view.layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: first, length: 1), in: view.textContainer
                    ).minY + view.textContainerInset.top - view.adjustedContentInset.top
                    let end = view.layoutManager.boundingRect(
                        forGlyphRange: NSRange(location: last, length: 1), in: view.textContainer
                    ).maxY + view.textContainerInset.top - view.adjustedContentInset.top
                    let total = max(Int(ceil((end - start) / pageHeight)), 1)
                    let position = max(view.contentOffset.y - start, 0)
                    return (min(Int(floor(position / pageHeight)) + 1, total), total)
                }
            }
            let limits = scrollLimits(for: view)
            let scrollRange = max(limits.maximum - limits.minimum, 0)
            let total = max(Int(ceil(scrollRange / pageHeight)) + 1, 1)
            guard total > 1 else { return (1, 1) }
            let position = min(max(view.contentOffset.y - limits.minimum, 0), scrollRange)
            let current = position >= scrollRange - 0.5
                ? total
                : min(Int(floor(position / pageHeight)) + 1, total)
            return (current, total)
        }

        private func pages(in view: UITextView) -> [ReaderTextPage] {
            let key = "\(styleKey)|\(view.bounds.size)|\(view.textContainerInset)|\(view.textContainer.size.width)"
            if paginationKey != key || cachedPages.isEmpty {
                cachedPages = ReaderTextPage.layout(in: view, height: readingViewportHeight(for: view),
                                                  fitsTrailingLineSpacing: isSpreadPaged)
                paginationKey = key
            }
            // The last page also starts at a complete line, even when it
            // contains less than a screen of text. Keep this after relayouts.
            let bottom = max(0, (cachedPages.last?.offset ?? 0) + view.bounds.height - view.contentSize.height)
            if abs(view.contentInset.bottom - bottom) > 0.01 { view.contentInset.bottom = bottom }
            return cachedPages
        }

        private func pageIndex(in view: UITextView, pages: [ReaderTextPage]) -> Int {
            pages.lastIndex { $0.offset <= view.contentOffset.y + 0.5 } ?? 0
        }

        private func nextPageOffset(in view: UITextView, direction: Int = 1) -> CGFloat {
            let pages = pages(in: view)
            guard !pages.isEmpty else { return 0 }
            return pages[min(max(pageIndex(in: view, pages: pages) + direction, 0), pages.count - 1)].offset
        }

        /// Spread mode shows two physical pages per screen. The leading page is
        /// drawn by the text view itself; the trailing one is drawn from the
        /// same layout manager by the ReaderSpreadPageView overlay.
        private var isSpreadPaged: Bool { parent.spreadGap != nil && parent.pageAnimation != 3 }

        /// Index of the physical page that leads the spread containing the
        /// current offset. Always even, so spreads stay aligned to odd pages.
        private func spreadLeadingIndex(in view: UITextView, pages: [ReaderTextPage]) -> Int {
            let index = pageIndex(in: view, pages: pages)
            return index - index % 2
        }

        private func nextSpreadOffset(in view: UITextView, direction: Int) -> CGFloat? {
            let pages = pages(in: view)
            guard !pages.isEmpty else { return nil }
            let target = spreadLeadingIndex(in: view, pages: pages) + direction * 2
            guard pages.indices.contains(target) else { return nil }
            return pages[target].offset
        }

        private func updateSpreadTrailingPage(in view: UITextView) {
            guard isSpreadPaged, !view.text.isEmpty else {
                spreadPageView?.isHidden = true
                return
            }
            let pages = pages(in: view)
            guard !pages.isEmpty else {
                spreadPageView?.isHidden = true
                return
            }
            let pageView: ReaderSpreadPageView
            if let spreadPageView {
                pageView = spreadPageView
            } else {
                let created = ReaderSpreadPageView(frame: .zero)
                view.addSubview(created)
                spreadPageView = created
                pageView = created
            }
            let leading = spreadLeadingIndex(in: view, pages: pages)
            guard pages.indices.contains(leading + 1) else {
                pageView.isHidden = true
                return
            }
            let page = pages[leading + 1]
            let gap = max(parent.spreadGap ?? 0, 0)
            let pageWidth = max((view.bounds.width - gap) / 2, 1)
            pageView.isHidden = false
            view.bringSubviewToFront(pageView)
            pageView.textView = view
            pageView.glyphRange = view.layoutManager.glyphRange(
                forCharacterRange: page.characterRange, actualCharacterRange: nil
            )
            pageView.pageOffset = page.offset
            pageView.pageHeight = page.height
            pageView.viewportHeight = readingViewportHeight(for: view)
            // Subview frames live in content coordinates, so the overlay is
            // pinned to the viewport by anchoring it to the leading page top.
            pageView.frame = CGRect(
                x: pageWidth + gap,
                y: pages[leading].offset,
                width: pageWidth,
                height: max(view.bounds.height, 1)
            )
            pageView.accessibilityIdentifier = parent.spreadSecondIdentifier ?? "reader.text.spread.second"
            pageView.isAccessibilityElement = true
            let start = min(page.characterRange.location, view.text.utf16.count)
            let length = max(min(page.characterRange.length, view.text.utf16.count - start), 0)
            pageView.accessibilityValue = Range(NSRange(location: start, length: length), in: view.text)
                .map { String(view.text[$0]) }
            pageView.setNeedsDisplay()
        }

        private func updatePageMask(in view: UITextView) {
            guard parent.pageAnimation != 3 else {
                view.layer.mask = nil
                spreadPageView?.isHidden = true
                return
            }
            let pages = pages(in: view)
            guard !pages.isEmpty else { return }
            let page = pages[pageIndex(in: view, pages: pages)]
            let viewportHeight = readingViewportHeight(for: view)
            // UITextView lays out one continuous document. Hide neighboring
            // lines in the per-page margins instead of showing partial lines.
            let bandHeight = min(page.height, viewportHeight)
            let path: UIBezierPath
            if isSpreadPaged {
                let pageWidth = max((view.bounds.width - max(parent.spreadGap ?? 0, 0)) / 2, 1)
                path = UIBezierPath(rect: CGRect(
                    x: view.bounds.minX, y: view.bounds.minY + view.textContainerInset.top,
                    width: pageWidth, height: bandHeight
                ))
                // The trailing page is a subview of this text view, so the mask
                // must keep its column visible; that view clips its own band.
                path.append(UIBezierPath(rect: CGRect(
                    x: view.bounds.minX + pageWidth, y: view.bounds.minY,
                    width: max(view.bounds.width - pageWidth, 0), height: view.bounds.height
                )))
            } else {
                path = UIBezierPath(rect: CGRect(
                    x: view.bounds.minX, y: view.bounds.minY + view.textContainerInset.top,
                    width: view.bounds.width, height: bandHeight
                ))
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pageMask.path = path.cgPath
            view.layer.mask = pageMask
            CATransaction.commit()
            updateSpreadTrailingPage(in: view)
        }

        private func renderedCharacter(at offset: CGPoint, in view: UITextView) -> Int {
            guard !view.text.isEmpty else { return 0 }
            if parent.pageAnimation != 3 {
                let pages = pages(in: view)
                return pages.isEmpty ? 0 : pages[pageIndex(in: view, pages: pages)].characterRange.location
            }
            let point = CGPoint(
                x: view.textContainerInset.left + 1,
                y: offset.y + view.textContainerInset.top + 1
            )
            let glyphCount = view.layoutManager.numberOfGlyphs
            guard glyphCount > 0 else { return 0 }
            let glyph = min(view.layoutManager.glyphIndex(for: point, in: view.textContainer), glyphCount - 1)
            let character = view.layoutManager.characterIndexForGlyph(at: glyph)
            return min(max(character, 0), view.text.utf16.count)
        }

        func contentCharacter(at offset: CGPoint, in view: UITextView) -> Int {
            let character = renderedCharacter(at: offset, in: view)
            return min(displayBodyOffset(max(character - renderedPrefixLength, 0)), parent.text.utf16.count)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let view = scrollView as? UITextView, !view.text.isEmpty else { return }
            if parent.pageAnimation != 3, lastViewportSize != view.bounds.size { return }
            if parent.isLoadingNextChapter, !didRequestLoadingCancellation {
                let textBottom = max(
                    view.contentSize.height - view.bounds.height
                        + view.adjustedContentInset.bottom - view.contentInset.bottom,
                    -view.adjustedContentInset.top
                )
                if view.contentOffset.y < textBottom - 44 {
                    didRequestLoadingCancellation = true
                    DispatchQueue.main.async { [weak self] in self?.parent.onCancelNextLoading() }
                }
            }
            if isUserDragging {
                let delta = scrollView.contentOffset.y - lastDragOffsetY
                if abs(delta) > 0.5 { dragDirection = delta > 0 ? 1 : -1 }
                lastDragOffsetY = scrollView.contentOffset.y
            }
            // A curl turn owns the page until it lands: the offset only moves under its leaf, and
            // reporting or reflowing here would announce a page the leaf has not uncovered yet.
            if curlTurn != nil { return }
            let metrics = pageMetrics(for: view)
            reportPage(in: view)
            if let lastReportedPage, lastReportedPage != metrics.current {
                self.lastReportedPage = metrics.current
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onPageChanged()
                }
            } else if lastReportedPage == nil {
                lastReportedPage = metrics.current
            }
            if reflowedPage == metrics.current { return }
            reflowedPage = nil
            let contentCharacter = contentCharacter(at: scrollView.contentOffset, in: view)
            let renderedCharacter = renderedCharacter(at: scrollView.contentOffset, in: view)
            if let previousBodyStart,
               let previousBodyEnd,
               renderedCharacter < currentSectionStart {
                pendingContinuationPosition = nil
                let position = min(max(renderedCharacter - previousBodyStart, 0), max(previousBodyEnd - previousBodyStart - 1, 0))
                if isUserDragging || view.isDecelerating {
                    pendingPreviousPosition = position
                    return
                }
                guard !didEnterPrevious else { return }
                didEnterPrevious = true
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredPrevious(position)
                }
                return
            }
            if let continuationSectionStart,
               let continuationBodyStart,
               renderedCharacter >= continuationSectionStart {
                pendingPreviousPosition = nil
                let position = max(renderedCharacter - continuationBodyStart, 0)
                if isUserDragging || view.isDecelerating {
                    pendingContinuationPosition = position
                    return
                }
                guard !didEnterContinuation else { return }
                didEnterContinuation = true
                let generation = layoutGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredContinuation(position)
                }
                return
            }
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            if parent.pageAnimation != 3 {
                if isSpreadAnchorTrailing, abs(view.contentOffset.y - spreadAnchorOffset) > 0.5 {
                    isSpreadAnchorTrailing = false
                }
                if !isSpreadAnchorTrailing { viewportAnchor = contentCharacter }
            }
            guard contentCharacter != parent.readerPosition else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.readerPosition = contentCharacter
            }
        }

        func reportPage(in view: UITextView) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            updatePageMask(in: view)
            loadNearbyIllustrations(in: view)
            let metrics = pageMetrics(for: view)
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-uiPagingDiagnostics") {
                view.accessibilityLabel = "bounds=\(view.bounds.size) frame=\(view.convert(view.bounds, to: nil)) offset=\(view.contentOffset) clip=\(view.clipsToBounds) mask=\(pageMask.path?.boundingBoxOfPath ?? .zero) content=\(view.contentSize) used=\(view.layoutManager.usedRect(for: view.textContainer)) mode=\(parent.pageAnimation) pages=\(metrics.total)"
            }
            #endif
            guard metrics.current != parent.currentPage || metrics.total != parent.totalPages else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.currentPage = metrics.current
                self.parent.totalPages = metrics.total
            }
        }

        private func publishPageMetrics(in view: UITextView) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            let metrics = pageMetrics(for: view)
            let changed = parent.currentPage != metrics.current
            if changed { parent.currentPage = metrics.current }
            if parent.totalPages != metrics.total { parent.totalPages = metrics.total }
            guard changed else { return }
            scheduleCurlPrewarm(in: view)
        }

        /// Warms the next turn once the page has been still for a moment, so the
        /// finger never waits for a photograph.
        fileprivate func scheduleCurlPrewarm(in view: UITextView) {
            guard !curlPrewarmScheduled else { return }
            curlPrewarmScheduled = true
            let generation = layoutGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak view] in
                guard let self, let view else { return }
                self.curlPrewarmScheduled = false
                guard self.layoutGeneration == generation else { return }
                self.prewarmCurlImages(in: view)
            }
        }

        private func pageKey(in view: UITextView, surface: UIView, lead: Int,
                             forward: Bool) -> ReaderCurlPageKey {
            let paper = parent.pagePaperColor ?? parent.backgroundColor
            return ReaderCurlPageKey(
                renderer: preparedTurns.renderer,
                generation: layoutGeneration,
                chapter: parent.chapterGeneration,
                lead: lead,
                forward: forward,
                appearance: parent.pageTurnSurface?.appearanceIdentity ?? 0,
                style: styleKey.hashValue,
                width: surface.bounds.width,
                height: surface.bounds.height,
                scale: surface.traitCollection.displayScale,
                spreadGap: isSpreadPaged ? max(parent.spreadGap ?? 0, 0) : nil,
                paper: paper.description.hashValue,
                background: parent.pageBackgroundImage.map { ObjectIdentifier($0).hashValue } ?? 0
            )
        }

        /// Paints both whole pages and uploads their atlases without touching
        /// the live scroll view: this replaces the old capture that moved the
        /// text to the destination and photographed the hierarchy there.
        private func preparedTurn(in view: UITextView, surface: UIView, lead: Int,
                                  target: Int, forward: Bool) -> ReaderPageTurnImages? {
            let key = pageKey(in: view, surface: surface, lead: lead, forward: forward)
            if let cached = preparedTurns.take(key) {
                if ReaderCurlAnimation.isPrepared(key) {
                    return ReaderPageTurnImages(
                        key: key,
                        origin: cached.origin,
                        destination: cached.destination,
                        originPage: cached.originPage,
                        destinationPage: cached.destinationPage,
                        cacheHit: true,
                        snapshotMilliseconds: 0,
                        textureMilliseconds: 0
                    )
                }
                // The images outlived the atlas cache. Upload again here, on the
                // idle turn, rather than letting the gesture pay on its first frame.
                let start = ReaderCurlClock.uptime()
                let uploaded = ReaderCurlAnimation.prepare(
                    from: cached.origin, to: cached.destination, size: surface.bounds.size,
                    scale: key.scale, spreadGap: key.spreadGap, forward: forward,
                    paper: parent.pagePaperColor ?? parent.backgroundColor, key: key
                )
                guard uploaded else { return nil }
                return ReaderPageTurnImages(
                    key: key,
                    origin: cached.origin,
                    destination: cached.destination,
                    originPage: cached.originPage,
                    destinationPage: cached.destinationPage,
                    cacheHit: false,
                    snapshotMilliseconds: 0,
                    textureMilliseconds: (ReaderCurlClock.uptime() - start) * 1_000
                )
            }
            let pages = pages(in: view)
            guard pages.indices.contains(lead), pages.indices.contains(target) else { return nil }
            let size = surface.bounds.size
            guard size.width >= 2, size.height >= 2 else { return nil }
            let total = pages.count
            let paper = parent.pagePaperColor ?? parent.backgroundColor
            let picture = parent.pageBackgroundImage
            let snapshotStart = ReaderCurlClock.uptime()
            let chrome = (surface as? ReaderPageTurnSurface)?.renderChrome
            let originChrome = chrome?(lead + 1, total, size)
            let destinationChrome = target == lead
                ? originChrome
                : chrome?(target + 1, total, size)
            let origin = ReaderPageImageRenderer.image(
                pages: pages, pageIndex: lead, textView: view, surface: surface,
                isSpread: isSpreadPaged, spreadGap: max(parent.spreadGap ?? 0, 0),
                paper: paper, backgroundImage: picture, chrome: originChrome
            )
            let destination = ReaderPageImageRenderer.image(
                pages: pages, pageIndex: target, textView: view, surface: surface,
                isSpread: isSpreadPaged, spreadGap: max(parent.spreadGap ?? 0, 0),
                paper: paper, backgroundImage: picture, chrome: destinationChrome
            )
            let snapshotMilliseconds = (ReaderCurlClock.uptime() - snapshotStart) * 1_000

            let textureStart = ReaderCurlClock.uptime()
            let uploaded = ReaderCurlAnimation.prepare(
                from: origin, to: destination, size: size, scale: key.scale,
                spreadGap: key.spreadGap, forward: forward, paper: paper, key: key
            )
            let textureMilliseconds = (ReaderCurlClock.uptime() - textureStart) * 1_000
            guard uploaded else { return nil }
            let prepared = ReaderPageTurnImages(
                key: key,
                origin: origin,
                destination: destination,
                originPage: lead + 1,
                destinationPage: target + 1,
                cacheHit: false,
                snapshotMilliseconds: snapshotMilliseconds,
                textureMilliseconds: textureMilliseconds
            )
            preparedTurns.put(prepared)
            return prepared
        }

        /// Starts the one interactive turn tap and drag share. The live page is
        /// untouched until `finishTurn(landed:)`; a cancelled drag keeps the old
        /// offset and simply drops the leaf.
        @discardableResult
        private func startPreparedTurn(in view: UITextView, forward: Bool, tap: Bool,
                                       inputUptime: CFTimeInterval) -> Bool {
            guard let surface = parent.pageTurnSurface?.view ?? textView else { return false }
            let pages = pages(in: view)
            guard pages.count > 1 else { return false }
            let current = pageIndex(in: view, pages: pages)
            let lead = isSpreadPaged ? current - current % 2 : current
            let step = isSpreadPaged ? 2 : 1
            let target = lead + (forward ? step : -step)
            guard pages.indices.contains(target) else { return false }
            if isAutoReading { resetAutoReadForPageChange() }
            guard let images = preparedTurn(in: view, surface: surface, lead: lead,
                                            target: target, forward: forward) else {
                return false
            }
            let width = isSpreadPaged
                ? max((view.bounds.width - max(parent.spreadGap ?? 0, 0)) / 2, 1)
                : max(view.bounds.width, 1)
            let recording = ReaderCurlTurnRecording(
                category: images.cacheHit ? .warm : .cold,
                forward: forward,
                cacheHit: images.cacheHit,
                snapshotMilliseconds: images.snapshotMilliseconds,
                textureMilliseconds: images.textureMilliseconds,
                inputUptime: inputUptime
            )
            guard let turn = ReaderCurlTurn.begin(
                in: surface, from: images.origin, to: images.destination,
                spreadGap: parent.spreadGap, forward: forward,
                paper: parent.pagePaperColor ?? parent.backgroundColor,
                depth: width * 2, key: images.key, recording: recording
            ) else {
                return false
            }
            curlTurn = turn
            curlOriginOffset = pages[lead].offset
            curlDestinationOffset = pages[target].offset
            // A reverse spread lifts the left leaf, whose free edge is on the
            // left, so its geometry flips; a single page instead starts turned.
            let reverses = !forward
            curlFlip = reverses && isSpreadPaged ? -1 : 1
            curlReversed = reverses && !isSpreadPaged
            curlWidth = width
            curlAmount = 0
            isTurningPage = true
            curlCommitted = false
            curlTracksFinger = !tap
            if tap {
                let generation = layoutGeneration
                turn.held(at: min(max(curlGrabY, 0.05), 0.95))
                // The destination goes into the live text view now, under the opaque leaf: the
                // leaf settles in a few frames and TextKit has to have painted the page it
                // uncovers by then, not after it.
                commitTurnTarget(in: view)
                turn.settle(landed: true, velocity: 2) { [weak self, weak view] in
                    guard let self, let view else { return }
                    self.finishTurn(landed: true, generation: generation, in: view)
                }
            }
            return true
        }

        /// Puts the page the leaf is heading for into the live text view while the opaque leaf
        /// still covers the surface, so the glyphs are painted before it lifts. One commit per
        /// turn: the settle's completion finds it done.
        @discardableResult
        private func commitTurnTarget(in view: UITextView) -> Bool {
            guard !curlCommitted else { return false }
            curlCommitted = true
            isApplyingContent = true
            view.setContentOffset(CGPoint(x: 0, y: curlDestinationOffset), animated: false)
            view.layoutIfNeeded()
            updateSpreadTrailingPage(in: view)
            isApplyingContent = false
            return true
        }

        /// Commits a settled turn. Only a landed leaf moves the reader; a
        /// cancelled one leaves the position and its published page untouched.
        private func finishTurn(landed: Bool, generation: Int, in view: UITextView) {
            turnInputUptime = nil
            guard layoutGeneration == generation else {
                curlTurn = nil
                curlCommitted = false
                isTurningPage = false
                return
            }
            if landed {
                // Whoever committed the destination under the leaf has nothing left here; a turn
                // that settled without that commit still puts its page in now, while the settled
                // leaf covers the surface.
                commitTurnTarget(in: view)
                let character = contentCharacter(at: view.contentOffset, in: view)
                viewportAnchor = character
                reflowedPage = nil
                parent.readerPosition = character
            } else {
                // The leaf went back to its own page: the text view never left it.
                curlCommitted = false
                isApplyingContent = true
                view.setContentOffset(CGPoint(x: 0, y: curlOriginOffset), animated: false)
                view.layoutIfNeeded()
                updateSpreadTrailingPage(in: view)
                isApplyingContent = false
            }
            reportPage(in: view)
            reportPageRanges(in: view)
            publishPageMetrics(in: view)
            curlTurn = nil
            curlCommitted = false
            curlTracksFinger = false
            isTurningPage = false
        }

        /// Prepares one page pair per idle turn so a long session never renders
        /// three whole pages in one SwiftUI frame.
        private func prewarmCurlImages(in view: UITextView) {
            guard parent.pageAnimation == 2, !parent.isEInkMode, !isScrollMode,
                  !isTurningPage, !isApplyingContent, curlTurn == nil,
                  !UIAccessibility.isReduceMotionEnabled, !isUserDragging,
                  !view.isDragging, !view.isDecelerating,
                  let surface = parent.pageTurnSurface?.view else { return }
            let pages = pages(in: view)
            guard pages.count > 1 else { return }
            let current = pageIndex(in: view, pages: pages)
            let lead = isSpreadPaged ? current - current % 2 : current
            let step = isSpreadPaged ? 2 : 1
            let candidates: [(lead: Int, forward: Bool)] = [
                (lead, true),
                (lead + step, true),
                (lead - step, false)
            ]
            let generation = layoutGeneration
            var preparedSomething = false
            for candidate in candidates where pages.indices.contains(candidate.lead) {
                let key = pageKey(in: view, surface: surface, lead: candidate.lead,
                                  forward: candidate.forward)
                if preparedTurns.take(key) != nil, ReaderCurlAnimation.isPrepared(key) {
                    continue
                }
                let target = candidate.lead + (candidate.forward ? step : -step)
                guard pages.indices.contains(target) else { continue }
                if preparedTurn(in: view, surface: surface, lead: candidate.lead,
                                target: target, forward: candidate.forward) != nil {
                    preparedSomething = true
                }
                break
            }
            guard preparedSomething, layoutGeneration == generation else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak view] in
                guard let self, let view, self.layoutGeneration == generation,
                      self.curlTurn == nil, !self.isTurningPage else { return }
                self.prewarmCurlImages(in: view)
            }
        }

        func reportPageRanges(in view: UITextView) {
            guard view.bounds.width > 0, view.bounds.height > 0 else { return }
            if parent.pageAnimation == 3 {
                let ranges = parent.text.isEmpty
                    ? []
                    : [NSRange(location: 0, length: parent.text.utf16.count)]
                guard ranges != parent.pageRanges else { return }
                DispatchQueue.main.async { [weak self] in self?.parent.pageRanges = ranges }
                return
            }
            guard !view.text.isEmpty else { return }
            var ranges: [NSRange] = []
            for page in pages(in: view) {
                let characterRange = page.characterRange
                let start = displayBodyOffset(max(characterRange.location - renderedPrefixLength, 0))
                let end = min(
                    displayBodyOffset(max(NSMaxRange(characterRange) - renderedPrefixLength, 0)),
                    parent.text.utf16.count
                )
                ranges.append(NSRange(location: start, length: max(end - start, 0)))
            }
            if ranges.isEmpty {
                guard pageRangeRetryCount < 10 else { return }
                pageRangeRetryCount += 1
                let generation = layoutGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.reportPageRanges(in: view)
                }
                return
            }
            pageRangeRetryCount = 0
            guard ranges != parent.pageRanges else { return }
            let generation = layoutGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.layoutGeneration == generation else { return }
                self.parent.pageRanges = ranges
            }
        }

        func resetPageRangeRetry() {
            pageRangeRetryCount = 0
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserDragging = true
            lastDragOffsetY = scrollView.contentOffset.y
            dragDirection = 0
            didReachEnd = false
            didReachStart = false
        }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if parent.pageAnimation == 3, let view = scrollView as? UITextView {
                triggerChapterBoundaryIfNeeded(in: view)
            }
            if !decelerate {
                isUserDragging = false
                flushPendingChapterTransition()
                requestDeferredRenderIfNeeded()
            }
        }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            if parent.pageAnimation == 3, let view = scrollView as? UITextView {
                triggerChapterBoundaryIfNeeded(in: view)
            }
            isUserDragging = false
            flushPendingChapterTransition()
            requestDeferredRenderIfNeeded()
        }

        private func requestDeferredRenderIfNeeded() {
            guard needsDeferredRender else { return }
            needsDeferredRender = false
            DispatchQueue.main.async { [weak self] in self?.parent.onDeferredRender() }
        }

        private func flushPendingChapterTransition() {
            let previous = pendingPreviousPosition
            let continuation = pendingContinuationPosition
            pendingPreviousPosition = nil
            pendingContinuationPosition = nil
            let generation = layoutGeneration
            if let previous, !didEnterPrevious {
                didEnterPrevious = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredPrevious(previous)
                }
            } else if let continuation, !didEnterContinuation {
                didEnterContinuation = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutGeneration == generation else { return }
                    self.parent.onEnteredContinuation(continuation)
                }
            }
        }

        private func triggerChapterBoundaryIfNeeded(in view: UITextView) {
            let (minimum, maximum) = scrollLimits(for: view)
            let atEnd = view.contentOffset.y >= maximum - 0.5
            let atStart = view.contentOffset.y <= minimum + 0.5
            if atEnd, dragDirection > 0, continuationSectionStart == nil, !didReachEnd {
                didReachEnd = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
            } else if atStart, dragDirection < 0, previousBodyStart == nil, !didReachStart {
                didReachStart = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onReachedStart(contentCharacter(at: view.contentOffset, in: view))
            }
        }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = textView, gesture.state == .ended else { return }
            // Before anything is photographed: the latency we report starts
            // here, not at the physical touch and not on the Metal GPU.
            turnInputUptime = ReaderCurlClock.uptime()
            let point = gesture.location(in: view)
            // UIScrollView changes its bounds origin as content scrolls, and
            // gesture locations use that content coordinate space. Convert
            // back to viewport coordinates before dividing the visible screen
            // into the 3×3 tap grid.
            let viewportX = point.x - view.bounds.minX
            let viewportY = point.y - view.bounds.minY
            curlGrabY = min(max(viewportY / max(view.bounds.height, 1), 0.05), 0.95)
            let action = Self.tapAction(at: CGPoint(x: viewportX, y: viewportY),
                                        viewport: view.bounds.size,
                                        spreadGap: isSpreadPaged ? parent.spreadGap : nil,
                                        clickActions: parent.clickActions)

            if parent.pageAnimation == 3, action == 1 || action == 2 {
                return
            }
            switch action {
            case 1: turnPage(1)
            case 2: turnPage(-1)
            case -1: turnInputUptime = nil
            default:
                turnInputUptime = nil
                parent.onTapAction(action)
            }
        }

        static func tapAction(at point: CGPoint, viewport: CGSize, spreadGap: CGFloat?, clickActions: [Int]) -> Int {
            guard viewport.width > 0, viewport.height > 0 else { return 0 }
            let row = min(max(Int(point.y / (viewport.height / 3)), 0), 2)
            let windowColumn = min(max(Int(point.x / (viewport.width / 3)), 0), 2)
            // The unfolded screen's centre includes the gutter. Resolve it
            // before mapping custom zones onto the page under the finger.
            if row == 1, windowColumn == 1 { return 0 }
            let column: Int
            if let spreadGap {
                let gap = max(spreadGap, 0)
                let width = max((viewport.width - gap) / 2, 1)
                let localX = point.x >= width + gap ? point.x - width - gap : min(point.x, width)
                column = min(max(Int(localX / (width / 3)), 0), 2)
            } else {
                column = windowColumn
            }
            let index = row * 3 + column
            return index == 4 ? 0 : (clickActions.indices.contains(index) ? clickActions[index] : 0)
        }

        @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
            turnPage(gesture.direction == .left ? 1 : -1)
        }

        @objc private func panned(_ gesture: UIPanGestureRecognizer) {
            guard let view = textView,
                  parent.pageAnimation == 2, !parent.isEInkMode,
                  !UIAccessibility.isReduceMotionEnabled,
                  !isApplyingContent else { return }
            let inputUptime = ReaderCurlClock.uptime()
            let translation = gesture.translation(in: view)
            switch gesture.state {
            case .began, .changed:
                if curlTurn != nil {
                    if curlTracksFinger {
                        trackCurl(translation: translation,
                                  finger: gesture.location(in: view), in: view)
                    }
                    return
                }
                let drag = CGSize(width: translation.x, height: translation.y)
                guard !isTurningPage, ReaderCurlGesture.accepts(translation: drag) else { return }
                let forward = translation.x < 0
                turnInputUptime = inputUptime
                if beginCurl(in: view, forward: forward, inputUptime: inputUptime) {
                    trackCurl(translation: translation, finger: gesture.location(in: view), in: view)
                } else {
                    // No neighbouring page: the drag reaches the chapter boundary and
                    // hands the turn to the chapter transition, which paginates first.
                    isTurningPage = true
                    requestChapterTurn(forward ? 1 : -1, in: view)
                }
            case .ended, .cancelled, .failed:
                guard curlTracksFinger else { return }
                endCurl(velocityX: gesture.velocity(in: view).x,
                        cancelled: gesture.state != .ended, in: view)
            default:
                break
            }
        }

        /// Starts a finger-driven leaf. Returns false at a chapter boundary,
        /// where the tap path still owns the turn: the next chapter's text is
        /// not paginated yet, so there is no destination page to show under
        /// the leaf.
        private func beginCurl(in view: UITextView, forward: Bool,
                               inputUptime: CFTimeInterval) -> Bool {
            let pages = pages(in: view)
            guard pages.count > 1 else { return false }
            let current = pageIndex(in: view, pages: pages)
            let lead = isSpreadPaged ? current - current % 2 : current
            let step = isSpreadPaged ? 2 : 1
            guard pages.indices.contains(lead + (forward ? step : -step)) else { return false }
            if startPreparedTurn(in: view, forward: forward, tap: false,
                                 inputUptime: inputUptime) {
                return true
            }
            // No drawable leaf: the ordinary turn still takes the page.
            turnPage(forward ? 1 : -1, allowCurl: false)
            return true
        }

        private func trackCurl(translation: CGPoint, finger: CGPoint, in view: UITextView) {
            guard let turn = curlTurn else { return }
            let amount = ReaderCurlGesture.amount(fingerTravel: translation.x, width: curlWidth,
                                                  flip: curlFlip, reversed: curlReversed)
            curlAmount = amount
            let grab = min(max((finger.y - view.bounds.minY) / max(view.bounds.height, 1),
                               0.05), 0.95)
            turn.track(amount: amount, grabY: grab)
        }

        private func endCurl(velocityX: CGFloat, cancelled: Bool, in view: UITextView) {
            guard let turn = curlTurn else { return }
            let rate = ReaderCurlGesture.rate(velocityX: velocityX, width: curlWidth, flip: curlFlip)
            let landed = !cancelled && ReaderCurlGesture.lands(amount: curlAmount, rate: rate,
                                                               reversed: curlReversed)
            let generation = layoutGeneration
            // A landed drag commits its page while the leaf still covers the surface; the spring
            // only lands what is already painted. A cancelled one never touched the live page.
            if landed { commitTurnTarget(in: view) }
            turn.settle(landed: landed, velocity: rate) { [weak self, weak view] in
                guard let self, let view else { return }
                self.finishTurn(landed: landed, generation: generation, in: view)
            }
        }

        func turnPage(_ direction: Int, allowCurl: Bool = true) {
            guard !isTurningPage, let view = textView else { return }
            if isAutoReading { resetAutoReadForPageChange() }
            let target: CGFloat
            if isSpreadPaged {
                // Spreads advance two physical pages; a missing neighbour marks
                // the chapter boundary even when the last page is unpaired.
                guard let next = nextSpreadOffset(in: view, direction: direction) else {
                    if direction > 0 {
                        requestChapterTurn(1, in: view)
                    } else {
                        requestChapterTurn(-1, in: view)
                    }
                    return
                }
                target = next
            } else {
                let (minimum, maximum) = scrollLimits(for: view)
                target = nextPageOffset(in: view, direction: direction)
                if direction < 0, view.contentOffset.y <= minimum + 0.5 {
                    requestChapterTurn(-1, in: view)
                    return
                }
                if direction > 0, view.contentOffset.y >= maximum - 0.5 {
                    requestChapterTurn(1, in: view)
                    return
                }
            }
            if allowCurl, parent.pageAnimation == 2, !parent.isEInkMode,
               !UIAccessibility.isReduceMotionEnabled,
               startPreparedTurn(in: view, forward: direction > 0, tap: true,
                                 inputUptime: turnInputUptime ?? ReaderCurlClock.uptime()) {
                // A tap owns the same prepared leaf a drag would have used and
                // settles it before anything is published.
                turnInputUptime = nil
                return
            }
            isTurningPage = true
            let style = ReaderPageTurnAnimation.style(
                pageAnimation: parent.pageAnimation,
                isEInkMode: parent.isEInkMode,
                direction: direction
            )
            runTurn(style, in: view) {
                view.setContentOffset(CGPoint(x: 0, y: target), animated: style.animatesOffset)
            } completion: { [weak self] in
                self?.isTurningPage = false
            }
        }

        private func requestChapterTurn(_ direction: Int, in view: UITextView) {
            if parent.pageAnimation == 2, !parent.isEInkMode, !UIAccessibility.isReduceMotionEnabled {
                chapterCurlSnapshot = pageSnapshot(parent.pageTurnSurface?.view ?? view)
            } else {
                chapterCurlSnapshot = nil
            }
            let position = contentCharacter(at: view.contentOffset, in: view)
            if direction > 0 { parent.onReachedEnd(position) }
            else { parent.onReachedStart(position) }
        }

        private func pageSnapshot(_ surface: UIView) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = surface.window?.screen.scale ?? surface.contentScaleFactor
            format.preferredRange = .standard
            format.opaque = true
            return UIGraphicsImageRenderer(size: surface.bounds.size, format: format).image { context in
                (parent.pagePaperColor ?? parent.backgroundColor).setFill()
                context.fill(CGRect(origin: .zero, size: surface.bounds.size))
                if let image = parent.pageBackgroundImage {
                    // Match the outer full-window aspect-fill background,
                    // without copying the independent system rail into paper.
                    let canvas = surface.window?.bounds ?? CGRect(origin: .zero, size: surface.bounds.size)
                    let crop = surface.window.map { surface.convert(surface.bounds, to: $0) } ?? surface.bounds
                    let scale = max(canvas.width / image.size.width, canvas.height / image.size.height)
                    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                    image.draw(in: CGRect(x: canvas.midX - size.width / 2 - crop.minX,
                                          y: canvas.midY - size.height / 2 - crop.minY,
                                          width: size.width, height: size.height))
                }
                surface.drawHierarchy(in: CGRect(origin: .zero, size: surface.bounds.size),
                                      afterScreenUpdates: false)
            }
        }

        /// The only place that installs a page animation.
        func runTurn(_ style: ReaderPageTurnAnimation, in view: UITextView, chapterTurn: Bool = false,
                     animation: @escaping () -> Void, completion: @escaping () -> Void) {
            let surface = parent.pageTurnSurface?.view ?? view
            // The clock starts before this path photographs or uploads anything,
            // and chapter handoffs stay in their own latency category.
            let inputUptime = turnInputUptime ?? ReaderCurlClock.uptime()
            turnInputUptime = nil
            switch style {
            case .none:
                animation()
                completion()
            case .cover(let reversed):
                let transition = CATransition()
                transition.duration = 0.3
                transition.type = reversed ? .moveIn : .reveal
                transition.subtype = reversed ? .fromLeft : .fromRight
                surface.layer.add(transition, forKey: "reader-cover")
                animation()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.31, execute: completion)
            case .push(let reversed):
                let transition = CATransition()
                transition.duration = 0.3
                transition.type = .push
                transition.subtype = reversed ? .fromLeft : .fromRight
                surface.layer.add(transition, forKey: "reader-slide")
                animation()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.31, execute: completion)
            case .curl(let reversed):
                guard !UIAccessibility.isReduceMotionEnabled else {
                    chapterCurlSnapshot = nil
                    animation()
                    completion()
                    return
                }
                let origin = chapterTurn ? (chapterCurlSnapshot ?? pageSnapshot(surface)) : pageSnapshot(surface)
                chapterCurlSnapshot = nil
                let cover = UIImageView(image: origin)
                cover.frame = surface.bounds
                cover.isUserInteractionEnabled = false
                animation()
                cover.frame = surface.bounds
                surface.addSubview(cover)
                curlStagingCover = cover
                let generation = layoutGeneration
                // Publish outside updateUIView, then let SwiftUI render the
                // running head and folio before photographing the destination.
                // The old page stays opaque during this one-frame handoff.
                DispatchQueue.main.async { [weak self, weak surface, weak view] in
                    guard let self, let surface, let view, self.layoutGeneration == generation else {
                        cover.removeFromSuperview()
                        completion()
                        return
                    }
                    self.publishPageMetrics(in: view)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60.0) { [weak self, weak surface] in
                        guard let self, let surface, self.layoutGeneration == generation else {
                            cover.removeFromSuperview()
                            completion()
                            return
                        }
                        surface.window?.layoutIfNeeded()
                        surface.layoutIfNeeded()
                        cover.isHidden = true
                        let destination = self.pageSnapshot(surface)
                        cover.isHidden = false
                        let recording = ReaderCurlTurnRecording(
                            category: chapterTurn ? .crossChapter : .cold,
                            forward: !reversed,
                            cacheHit: false,
                            snapshotMilliseconds: 0,
                            textureMilliseconds: 0,
                            inputUptime: inputUptime
                        )
                        ReaderCurlAnimation.animate(in: surface, from: origin, to: destination,
                                                    spreadGap: self.parent.spreadGap,
                                                    forward: !reversed, paper: self.parent.pagePaperColor ?? self.parent.backgroundColor,
                                                    grabY: self.curlGrabY, recording: recording,
                                                    completion: completion)
                        cover.removeFromSuperview()
                        self.curlStagingCover = nil
                    }
                }
            case .scroll:
                animation()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: completion)
            }
        }

        private func resetAutoPage() {
            autoPageProgress = 0
            eInkElapsed = 0
            eInkPageInterval = secondsPerScreen
            autoPageTarget = nil
            autoPageOverlay?.removeFromSuperview()
            autoPageOverlay = nil
            lastTimestamp = 0
        }

        private func prepareAutoPage(in view: UITextView) -> Bool {
            let maximum = scrollLimits(for: view).maximum
            guard view.contentOffset.y < maximum - 0.5 else { return false }
            let target: CGFloat
            if isSpreadPaged {
                guard let spreadTarget = nextSpreadOffset(in: view, direction: 1) else { return false }
                target = spreadTarget
            } else {
                target = nextPageOffset(in: view)
            }
            let originalOffset = view.contentOffset
            isRenderingAutoPage = true
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            view.layoutIfNeeded()
            updatePageMask(in: view)
            let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
            let image = renderer.image { context in view.layer.render(in: context.cgContext) }
            view.setContentOffset(originalOffset, animated: false)
            updatePageMask(in: view)
            isRenderingAutoPage = false

            let overlay = UIImageView(image: image)
            overlay.isUserInteractionEnabled = false
            overlay.contentMode = .top
            overlay.clipsToBounds = true
            overlay.layer.borderColor = view.tintColor.cgColor
            overlay.layer.borderWidth = 0
            overlay.frame = CGRect(x: 0, y: originalOffset.y, width: view.bounds.width, height: 0)
            view.addSubview(overlay)
            autoPageOverlay = overlay
            autoPageTarget = target
            return true
        }

        private func advancePagedAutoRead(in view: UITextView, elapsed: CFTimeInterval) {
            if autoPageOverlay == nil, !prepareAutoPage(in: view) {
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
                return
            }
            didReachEnd = false
            let pageHeight = readingViewportHeight(for: view)
            autoPageProgress += pageHeight / CGFloat(secondsPerScreen) * CGFloat(elapsed)
            let revealedHeight = min(autoPageProgress, pageHeight)
            if let overlay = autoPageOverlay {
                overlay.frame = CGRect(
                    x: 0,
                    y: view.contentOffset.y,
                    width: view.bounds.width,
                    height: revealedHeight
                )
                overlay.layer.borderWidth = revealedHeight > 0 ? 0.5 : 0
            }
            guard autoPageProgress >= pageHeight, let target = autoPageTarget else { return }
            autoPageOverlay?.removeFromSuperview()
            autoPageOverlay = nil
            autoPageTarget = nil
            autoPageProgress = 0
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }

        private func advanceEInkAutoRead(in view: UITextView, elapsed: CFTimeInterval) {
            eInkElapsed += elapsed
            guard eInkElapsed >= eInkPageInterval else { return }
            eInkElapsed = 0
            eInkPageInterval = secondsPerScreen
            let maximum = scrollLimits(for: view).maximum
            guard view.contentOffset.y < maximum - 0.5 else {
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
                return
            }
            didReachEnd = false
            let target = isSpreadPaged
                ? nextSpreadOffset(in: view, direction: 1)
                : nextPageOffset(in: view)
            guard let target else { return }
            view.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        }

        @objc private func step(_ link: CADisplayLink) {
            guard isAutoReading, !isAutoReadPaused, !isUserDragging, let view = textView else {
                lastTimestamp = link.timestamp
                return
            }
            guard lastTimestamp > 0 else {
                lastTimestamp = link.timestamp
                return
            }
            let elapsed = link.timestamp - lastTimestamp
            lastTimestamp = link.timestamp
            if parent.isEInkMode {
                advanceEInkAutoRead(in: view, elapsed: elapsed)
                return
            }
            if parent.pageAnimation != 3 {
                advancePagedAutoRead(in: view, elapsed: elapsed)
                return
            }
            let maximum = scrollLimits(for: view).maximum
            let next = view.contentOffset.y
                + readingViewportHeight(for: view) / CGFloat(secondsPerScreen) * CGFloat(elapsed)
            if next >= maximum - 0.5 {
                view.setContentOffset(CGPoint(x: 0, y: maximum), animated: false)
                guard !didReachEnd else { return }
                didReachEnd = true
                parent.onReachedEnd(contentCharacter(at: view.contentOffset, in: view))
            } else {
                didReachEnd = false
                view.setContentOffset(CGPoint(x: 0, y: next), animated: false)
            }
        }
    }
}
