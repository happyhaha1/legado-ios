import SafariServices
import SwiftUI
import UIKit

struct ReaderChapterCommentsView: View {
    let target: ReaderChapterCommentsTarget

    @Environment(\.dismiss) private var dismiss
    @State private var state: StateOfComments = .loading
    @State private var attempt = 0
    @State private var showsSourcePage = false
    @State private var pages = ReaderChapterCommentPages()
    @State private var more: MoreComments = .idle

    private enum StateOfComments {
        case loading, loaded, page(URL), failed(String)
    }

    private enum MoreComments { case idle, loading(URL), failed(String) }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    if target.source.ruleReview?.supportsChapterComments == true ||
                        target.source.ruleReview?.supportsChapterCommentsPage == true {
                        sourceComments
                    }
                    if let official = target.official {
                        Link(destination: official.url) {
                            Label("在\(official.platformName)查看此章", systemImage: "arrow.up.right.square")
                        }
                        .accessibilityIdentifier("reader.comments.officialChapter")
                    }
                } header: {
                    Text(target.chapter.title)
                } footer: {
                    if let official = target.official {
                        if official.platform == .fanqie {
                            Text("在官方章节页进入番茄小说 App，在章节结尾选择「\(official.discussionName)」。")
                        } else {
                            Text("打开官方章节后，在阅读页选择「\(official.discussionName)」。")
                        }
                    }
                }
            }
            .navigationTitle("本章评论")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("reader.comments.close")
                }
            }
        }
        .readingPresentationDetents([.medium, .large])
        .readingPresentationDragIndicator()
        .sheet(isPresented: $showsSourcePage) {
            if case .page(let url) = state {
                ReaderCommentsBrowser(url: url, close: { showsSourcePage = false })
                    .ignoresSafeArea()
            }
        }
        .task(id: attempt) {
            let service = NetworkBookService()
            if case .loading(let nextURL) = more {
                do {
                    let page = try await service.loadChapterCommentsPage(
                        book: target.book, chapter: target.chapter, source: target.source, nextPageURL: nextURL
                    )
                    guard !Task.isCancelled else { return }
                    pages.append(page, requestedURL: nextURL)
                    more = .idle
                } catch {
                    guard !Task.isCancelled else { return }
                    more = .failed(error.localizedDescription)
                }
                return
            }
            guard case .loading = state else { return }
            do {
                if target.source.ruleReview?.supportsChapterComments == true {
                    let page = try await service.loadChapterCommentsPage(
                        book: target.book, chapter: target.chapter, source: target.source
                    )
                    guard !Task.isCancelled else { return }
                    pages.append(page, requestedURL: nil)
                    state = .loaded
                } else if target.source.ruleReview?.supportsChapterCommentsPage == true {
                    let url = try await service.chapterCommentsPageURL(
                        book: target.book, chapter: target.chapter, source: target.source
                    )
                    guard !Task.isCancelled else { return }
                    state = .page(url)
                }
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error.localizedDescription)
            }
        }
    }

    @ViewBuilder private var sourceComments: some View {
        switch state {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在加载评论")
            }
        case .page:
            Button {
                showsSourcePage = true
            } label: {
                Label("打开书源评论页", systemImage: "safari")
            }
            .accessibilityIdentifier("reader.comments.sourcePage")
        case .failed(let message):
            Text(message)
                .accessibilityIdentifier("reader.comments.error")
            Button("重试") {
                state = .loading
                attempt += 1
            }
            .accessibilityIdentifier("reader.comments.retry")
        case .loaded:
            if pages.comments.isEmpty, pages.nextPageURL == nil {
                Text("本章暂无评论")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("reader.comments.empty")
            } else {
                ForEach(pages.comments) { comment in
                    VStack(alignment: .leading, spacing: 6) {
                        if let author = comment.author {
                            Text(author).font(.subheadline.weight(.semibold))
                        }
                        Text(comment.content).textSelection(.enabled)
                        if let postedAt = comment.postedAt {
                            Text(postedAt).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                }
                if let nextURL = pages.nextPageURL {
                    switch more {
                    case .loading:
                        ProgressView("正在加载更多评论")
                    case .idle:
                        Button("加载更多") { loadMore(nextURL) }
                            .accessibilityIdentifier("reader.comments.more")
                    case .failed(let message):
                        Text(message).accessibilityIdentifier("reader.comments.moreError")
                        Button("重试加载更多") { loadMore(nextURL) }
                            .accessibilityIdentifier("reader.comments.retryMore")
                    }
                }
            }
        }
    }

    private func loadMore(_ url: URL) {
        guard pages.nextPageURL == url else { return }
        if case .loading = more { return }
        more = .loading(url)
        attempt += 1
    }
}

private struct ReaderCommentsBrowser: UIViewControllerRepresentable {
    let url: URL
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(close: close) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let close: () -> Void
        init(close: @escaping () -> Void) { self.close = close }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { close() }
    }
}

struct ReaderInteractivePopEnabler: UIViewControllerRepresentable {
    var orientation: String? = nil

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.orientation = orientation
        return controller
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.orientation = orientation
        uiViewController.updateReaderOrientation()
        uiViewController.enableInteractivePopIfAvailable()
    }

    static func dismantleUIViewController(_ uiViewController: Controller, coordinator: Void) {
        uiViewController.restoreInteractivePopDelegate()
        uiViewController.restoreReaderOrientation()
    }

    final class Controller: UIViewController {
        private weak var popGesture: UIGestureRecognizer?
        private var previousDelegate: (any UIGestureRecognizerDelegate)?
        private var releasedDelegate = false
        var orientation: String?
        private weak var orientationWindow: UIWindow?
        private var hasHinge = false

        override func viewDidLoad() {
            super.viewDidLoad()
            if #available(iOS 27.1, *), orientation != nil {
                view.addInteraction(UIHingeInteraction { [weak self] _, update in
                    self?.hasHinge = update.hinge != nil
                    self?.updateReaderOrientation()
                })
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableInteractivePopIfAvailable()
            updateReaderOrientation()
        }

        func updateReaderOrientation() {
            guard let orientation, let window = viewIfLoaded?.window else { return }
            if orientationWindow !== window {
                restoreReaderOrientation()
                orientationWindow = window
            }
            let followsWindow: Bool
            if #available(iOS 27.1, *) {
                followsWindow = hasHinge || window.traitCollection.verticalBarEdge != .unspecified
                    || !window.reservedRegions(kind: .division, options: .includeInactive).isEmpty
            } else {
                followsWindow = false
            }
            ReaderScreenOrientation.apply(followsWindow ? "0" : orientation, to: window)
        }

        func restoreReaderOrientation() {
            if let orientationWindow { ReaderScreenOrientation.apply("0", to: orientationWindow) }
            orientationWindow = nil
        }

        func enableInteractivePopIfAvailable() {
            guard let navigationController,
                  navigationController.viewControllers.count > 1,
                  let gesture = navigationController.interactivePopGestureRecognizer else { return }
            if gesture.delegate != nil {
                previousDelegate = gesture.delegate
                gesture.delegate = nil
                releasedDelegate = true
            }
            gesture.isEnabled = true
            popGesture = gesture
        }

        func restoreInteractivePopDelegate() {
            guard releasedDelegate, let popGesture, popGesture.delegate == nil else { return }
            popGesture.delegate = previousDelegate
            previousDelegate = nil
            releasedDelegate = false
        }

    }
}

struct ReaderMenuDismissShape: Shape {
    var leadingExclusion: CGFloat = 24

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: min(max(leadingExclusion, 0), rect.width),
            y: 0,
            width: max(rect.width - leadingExclusion, 0),
            height: rect.height
        ))
    }
}

extension View {
    @ViewBuilder
    func readerWindowLayout<Controls: View>(showsControls: Bool, @ViewBuilder controls: @escaping () -> Controls) -> some View {
        if #available(iOS 27.1, *), !ReadingCompatibility.usesLegacyUI {
            GeometryReader { proxy in
                ReaderPanelLayout(
                    division: proxy.reservedRegions(kind: .division).first?.frame,
                    occlusions: proxy.reservedRegions(kind: .occlusion).map(\.frame)
                ) {
                    self.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showsControls { controls() }
                }
            }
        } else {
            self
        }
    }
}

@available(iOS 27.1, *)
struct ReaderPanelLayout: Layout {
    let division: CGRect?
    let occlusions: [CGRect]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var reading = CGRect(origin: .zero, size: bounds.size)
        var controlsPanel: CGRect?
        if let division {
            if division.height > division.width, division.minX > 0, division.maxX < reading.maxX {
                let trailingWidth = reading.maxX - division.maxX
                if trailingWidth > division.minX {
                    reading.origin.x = division.maxX
                    reading.size.width = trailingWidth
                } else {
                    reading.size.width = division.minX
                }
            } else if division.width >= division.height, division.minY > 0, division.maxY < reading.maxY {
                controlsPanel = CGRect(x: 0, y: division.maxY, width: reading.width,
                                       height: reading.maxY - division.maxY)
                reading.size.height = division.minY
            }
        }
        reading = avoidingOcclusions(in: reading)
        if subviews.count == 2 {
            let panel = controlsPanel.map(avoidingOcclusions(in:)) ?? reading
            let height = min(panel.height, subviews[1].sizeThatFits(.init(width: panel.width, height: nil)).height)
            subviews[1].place(at: CGPoint(x: bounds.minX + panel.minX, y: bounds.minY + panel.maxY - height),
                              anchor: .topLeading, proposal: .init(width: panel.width, height: height))
            if controlsPanel == nil { reading.size.height -= height }
        }
        subviews[0].place(at: CGPoint(x: bounds.minX + reading.minX, y: bounds.minY + reading.minY),
                          anchor: .topLeading, proposal: .init(reading.size))
    }

    private func avoidingOcclusions(in panel: CGRect) -> CGRect {
        occlusions.reduce(panel) { available, occlusion in
            let overlap = available.intersection(occlusion)
            guard !overlap.isNull, !overlap.isEmpty else { return available }
            let candidates = [
                CGRect(x: available.minX, y: available.minY, width: overlap.minX - available.minX, height: available.height),
                CGRect(x: overlap.maxX, y: available.minY, width: available.maxX - overlap.maxX, height: available.height),
                CGRect(x: available.minX, y: available.minY, width: available.width, height: overlap.minY - available.minY),
                CGRect(x: available.minX, y: overlap.maxY, width: available.width, height: available.maxY - overlap.maxY)
            ]
            return candidates.max { $0.width * $0.height < $1.width * $1.height } ?? available
        }
    }
}

enum DuoNovelPageMode: String, CaseIterable {
    case automatic, single, double

    var title: String {
        switch self {
        case .automatic: "自动"
        case .single: "单栏"
        case .double: "双栏"
        }
    }
}

/// Hysteresis for the automatic single/double decision. A fold transition sweeps
/// the window through the width threshold, and a bare threshold flaps between one
/// and two columns on the way; this latch settles once (WeRead keeps the spine
/// fixed for the duration of a foldable resize for the same reason).
struct DuoPageModeLatch: Equatable {
    private(set) var isDouble = false
    static let enterMargin: CGFloat = 1.06
    static let exitMargin: CGFloat = 0.94

    mutating func update(mode: DuoNovelPageMode, allowsSpread: Bool, pageWidth: CGFloat?,
                         minimumPageWidth: CGFloat) -> DuoNovelPageMode {
        guard mode == .automatic else {
            isDouble = mode == .double
            return mode
        }
        guard allowsSpread, let pageWidth else {
            isDouble = false
            return .single
        }
        if pageWidth >= minimumPageWidth * Self.enterMargin {
            isDouble = true
        } else if pageWidth < minimumPageWidth * Self.exitMargin {
            isDouble = false
        }
        return isDouble ? .double : .single
    }
}

struct DuoNovelPageLayout: Equatable {
    let reading: CGRect
    let spreadGap: CGFloat?
    let lowerPanel: CGRect?
    let occlusions: [CGRect]
    let bottomInset: CGFloat

    var pageWidth: CGFloat { (reading.width - (spreadGap ?? 0)) / (spreadGap == nil ? 1 : 2) }

    init(size: CGSize, hinge: CGRect?, hingeActive: Bool, occlusions: [CGRect], homeInset: CGFloat,
         mode: DuoNovelPageMode, allowsSpread: Bool, minimumPageWidth: CGFloat) {
        let window = CGRect(origin: .zero, size: size)
        var reading = window
        var gap: CGFloat?
        var lowerPanel: CGRect?
        if let hinge, let split = Self.horizontalDivision(size: size, hinge: hinge) {
            let leftEdge = split.leftEdge
            let rightEdge = split.rightEdge
            let pageWidth = split.pageWidth
            if mode != .single, allowsSpread, pageWidth >= minimumPageWidth {
                gap = rightEdge - leftEdge
                reading.origin.x = leftEdge - pageWidth
                reading.size.width = 2 * pageWidth + (rightEdge - leftEdge)
            } else if hingeActive {
                let leftWidth = hinge.minX
                let rightWidth = window.maxX - hinge.maxX
                reading.origin.x = rightWidth > leftWidth ? hinge.maxX : 0
                reading.size.width = max(leftWidth, rightWidth)
            }
        } else if let hinge, hingeActive, hinge.width >= hinge.height,
                  hinge.minY > 0, hinge.maxY < window.maxY {
            reading.size.height = hinge.minY
            lowerPanel = CGRect(x: 0, y: hinge.maxY, width: size.width, height: size.height - hinge.maxY)
        }
        self.reading = reading
        spreadGap = gap
        self.lowerPanel = lowerPanel
        self.occlusions = occlusions.map { $0.intersection(reading) }.filter { !$0.isNull && !$0.isEmpty }
        bottomInset = lowerPanel == nil ? min(homeInset, 8) : 0
    }

    /// Widest page each half of a vertical fold can hold. Kept in one place so the
    /// automatic mode latch measures exactly what the layout will use.
    static func horizontalDivision(size: CGSize, hinge: CGRect)
        -> (leftEdge: CGFloat, rightEdge: CGFloat, pageWidth: CGFloat)? {
        let window = CGRect(origin: .zero, size: size)
        guard hinge.height > hinge.width, hinge.minX > 0, hinge.maxX < window.maxX else { return nil }
        let gutter = max(hinge.width + 4, 44)
        let leftEdge = (hinge.midX - gutter / 2).rounded(.down)
        let rightEdge = (hinge.midX + gutter / 2).rounded(.up)
        return (leftEdge, rightEdge, min(leftEdge, window.maxX - rightEdge).rounded(.down))
    }

    func topInset(minimum: CGFloat) -> CGFloat {
        occlusions.filter { $0.midY < reading.midY }.reduce(minimum) { max($0, $1.maxY - reading.minY + 2) }
    }

    var footerInset: CGFloat {
        bottomOcclusions.reduce(bottomInset) { max($0, reading.maxY - $1.minY + 2) }
    }

    var footerSideInset: (left: CGFloat, right: CGFloat) {
        bottomOcclusions.reduce(into: (left: CGFloat.zero, right: CGFloat.zero)) { insets, hole in
            if hole.midX < reading.midX {
                insets.left = max(insets.left, hole.maxX - reading.minX + 8)
            } else {
                insets.right = max(insets.right, reading.maxX - hole.minX + 8)
            }
        }
    }

    private var bottomOcclusions: [CGRect] {
        occlusions.filter { $0.midY >= reading.midY }
    }

    func headingWidth(page: Int, y: CGFloat, height: CGFloat, left: CGFloat, right: CGFloat) -> CGFloat {
        let pageX = reading.minX + CGFloat(page) * (pageWidth + (spreadGap ?? 0))
        let center = pageX + pageWidth / 2
        var halfWidth = max(0, pageWidth / 2 - max(left, right))
        for hole in occlusions where hole.minY < reading.minY + y + height && hole.maxY > reading.minY + y {
            let distance = max(hole.minX - center, center - hole.maxX)
            halfWidth = min(halfWidth, max(0, distance - 8))
        }
        return halfWidth * 2
    }
}

enum DuoNovelDisplay: Equatable {
    case cover, inner

    init?(points: CGSize, nativePixels: CGSize = .zero) {
        func matches(_ size: CGSize, short: CGFloat, long: CGFloat) -> Bool {
            abs(min(size.width, size.height) - short) < 1 && abs(max(size.width, size.height) - long) < 1
        }
        if matches(points, short: 466, long: 678) {
            self = .cover
        } else if matches(points, short: 669, long: 951) {
            self = .inner
        } else if matches(nativePixels, short: 1398, long: 2034) {
            self = .cover
        } else if matches(nativePixels, short: 2007, long: 2853) {
            self = .inner
        } else {
            return nil
        }
    }
}

@available(iOS 27.1, *)
struct DuoNovelReaderWindow<Content: View, Controls: View>: View {
    let mode: DuoNovelPageMode
    let allowsSpread: Bool
    let minimumPageWidth: CGFloat
    let showsControls: Bool
    let onDuoChanged: (Bool) -> Void
    @ViewBuilder let content: (DuoNovelPageLayout?) -> Content
    @ViewBuilder let controls: (_ usesFloatingProgress: Bool) -> Controls

    @Environment(\.displayScale) private var displayScale
    @State private var traits = WindowTraits()
    @State private var windowGeometry: WindowGeometry?
    @State private var pageModeLatch = DuoPageModeLatch()
    @State private var effectiveMode: DuoNovelPageMode = .single

    private struct DuoModeRequest: Equatable {
        let mode: DuoNovelPageMode
        let allowsSpread: Bool
        let pageWidth: CGFloat?
        let minimumPageWidth: CGFloat
    }

    var body: some View {
        GeometryReader { proxy in
            let readerFrame = proxy.frame(in: .global)
            let full = windowGeometry?.frame.offsetBy(dx: -readerFrame.minX, dy: -readerFrame.minY)
                ?? traits.boundsInReader
            let window = CGSize(width: snap(full.width), height: snap(full.height))
            let safe = CGRect(origin: CGPoint(x: -full.minX, y: -full.minY), size: proxy.size)
            let display = DuoNovelDisplay(points: window, nativePixels: traits.nativePixels)
            let division = windowGeometry?.division ?? traits.hinge?.frame
            let divisionActive = windowGeometry?.division != nil
                ? windowGeometry?.divisionActive == true : traits.hinge?.isActive == true
            let isCover = display == .cover
            // The inner display can become visible before its inactive fold is reported.
            let flatFold = display == .inner && window.width > window.height
                ? CGRect(x: window.width / 2, y: 0, width: 0, height: window.height) : nil
            let split = (division ?? flatFold).flatMap {
                DuoNovelPageLayout.horizontalDivision(size: window, hinge: $0)
            }
            let isDuo = !full.isEmpty && (traits.verticalBar || division != nil || display != nil)
            Group {
                if isDuo {
                    let layout = DuoNovelPageLayout(size: window, hinge: division ?? flatFold,
                                                   hingeActive: divisionActive,
                                                   occlusions: readingOcclusions(cover: isCover, size: window), homeInset: traits.homeInset,
                                                   mode: effectiveMode, allowsSpread: allowsSpread, minimumPageWidth: minimumPageWidth)
                    ZStack(alignment: .topLeading) {
                        content(layout)
                            .frame(width: layout.reading.width, height: layout.reading.height)
                            .position(x: layout.reading.midX - safe.minX, y: layout.reading.midY - safe.minY)
                        if showsControls {
                            let panel = (layout.lowerPanel ?? layout.reading).intersection(safe)
                            if !panel.isNull, !panel.isEmpty {
                                controls(true)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .frame(maxWidth: 560)
                                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, max(8, layout.footerInset - (layout.reading.maxY - panel.maxY)))
                                    .frame(width: panel.width)
                                    .frame(height: panel.height, alignment: .bottom)
                                    .position(x: panel.midX - safe.minX, y: panel.midY - safe.minY)
                            }
                        }
                    }
                    .frame(width: safe.width, height: safe.height)
                    .toolbar(removing: .title)
                    .scrollEdgeEffectHidden(true, for: .bottom)
                } else {
                    content(nil).readerWindowLayout(showsControls: showsControls) { controls(false) }
                }
            }
            .onChange(of: isDuo, initial: true) { _, value in onDuoChanged(value) }
            .onChange(of: DuoModeRequest(mode: mode, allowsSpread: allowsSpread,
                                         pageWidth: split?.pageWidth,
                                         minimumPageWidth: minimumPageWidth), initial: true) { _, request in
                effectiveMode = pageModeLatch.update(mode: request.mode,
                                                     allowsSpread: request.allowsSpread,
                                                     pageWidth: request.pageWidth,
                                                     minimumPageWidth: request.minimumPageWidth)
            }
        }
        .background {
            GeometryReader { proxy in
                // Query regions in the full window, including the area beneath the rails.
                let geometry = WindowGeometry(proxy)
                Color.clear.onChange(of: geometry, initial: true) { _, value in windowGeometry = value }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
        .background { WindowObserver { traits = $0 }.allowsHitTesting(false) }
        .ignoresSafeArea(.keyboard)
    }

    private func snap(_ value: CGFloat) -> CGFloat { (value * displayScale).rounded() / displayScale }

    private struct WindowGeometry: Equatable {
        let frame: CGRect
        let division: CGRect?
        let divisionActive: Bool

        init(_ proxy: GeometryProxy) {
            frame = proxy.frame(in: .global)
            let regions = proxy.reservedRegions(kind: .division, options: .includeInactive,
                                                layoutDirectionBehavior: .fixed)
            let region = regions.first(where: \.isActive) ?? regions.first
            division = region?.frame
            divisionActive = region?.isActive == true
        }
    }

    private func readingOcclusions(cover: Bool, size: CGSize) -> [CGRect] {
        if traits.hinge != nil {
            return traits.hardwareOcclusions
        }
        guard cover else { return [] }
        let expected = traits.coverCamera(in: size)
        // The public ID tracks a region over time but doesn't identify the cover camera.
        // Keep its known bounds when the runtime aggregates it with transient system items.
        for region in traits.occlusions where region.isActive {
            let frame = region.frame
            if abs(frame.midX - expected.midX) <= 8, abs(frame.midY - expected.midY) <= 8,
               frame.width <= 55, frame.height <= 55 {
                return [frame.union(expected)]
            }
        }
        return [expected]
    }

    private struct WindowTraits: Equatable {
        var boundsInReader = CGRect.zero
        var nativePixels = CGSize.zero
        var hinge: UIView.ReservedRegion?
        var occlusions: [UIView.ReservedRegion] = []
        var hardwareOcclusions: [CGRect] = []
        var verticalBar = false
        var orientation: UIInterfaceOrientation = .unknown
        var homeInset: CGFloat = 0

        func coverCamera(in size: CGSize) -> CGRect {
            let portrait = size.height > size.width
            let edge: CGFloat = 88 / 3
            let side: CGFloat = 37
            let farX = size.width - edge - side
            let farY = size.height - edge - side
            let origin: CGPoint
            if portrait {
                origin = orientation == .portraitUpsideDown ? CGPoint(x: edge, y: farY) : CGPoint(x: farX, y: edge)
            } else {
                origin = orientation == .landscapeLeft ? CGPoint(x: farX, y: farY) : CGPoint(x: edge, y: edge)
            }
            return CGRect(origin: origin, size: CGSize(width: side, height: side))
        }
    }

    private struct WindowObserver: UIViewRepresentable {
        let onChange: (WindowTraits) -> Void

        func makeUIView(context: Context) -> Probe {
            let view = Probe()
            view.isUserInteractionEnabled = false
            view.addInteraction(UIHingeInteraction { [weak view] _, _ in view?.report() })
            view.registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
                (view: Probe, _) in view.report()
            }
            return view
        }

        func updateUIView(_ view: Probe, context: Context) {
            view.onChange = onChange
            view.report()
        }

        final class Probe: UIView {
            var onChange: ((WindowTraits) -> Void)?
            private var last: WindowTraits?
            private var hardwareOcclusionIDs: Set<UIView.ReservedRegion.ID> = []

            override func didMoveToWindow() {
                super.didMoveToWindow()
                report()
            }

            override func layoutSubviews() {
                super.layoutSubviews()
                report()
            }

            override func safeAreaInsetsDidChange() {
                super.safeAreaInsetsDidChange()
                report()
            }

            func report() {
                guard let window else { return }
                let hinge = window.reservedRegions(kind: .division, options: .includeInactive).first
                let occlusions = window.reservedRegions(kind: .occlusion, options: .includeInactive)
                if hinge?.id != last?.hinge?.id { hardwareOcclusionIDs.removeAll() }
                hardwareOcclusionIDs.formUnion(occlusions.lazy.filter { !$0.isActive }.map(\.id))
                let hardwareOcclusions = occlusions.compactMap { region in
                    region.isActive && hardwareOcclusionIDs.contains(region.id) ? region.frame : nil
                }
                let value = WindowTraits(boundsInReader: window.convert(window.bounds, to: self),
                                         nativePixels: window.windowScene?.screen.nativeBounds.size ?? .zero,
                                         hinge: hinge, occlusions: occlusions, hardwareOcclusions: hardwareOcclusions,
                                         verticalBar: traitCollection.verticalBarEdge != .unspecified,
                                         orientation: window.windowScene?.effectiveGeometry.interfaceOrientation ?? .unknown,
                                         homeInset: window.safeAreaInsets.bottom)
                guard value != last else { return }
                last = value
                DispatchQueue.main.async { [weak self] in
                    guard self?.last == value else { return }
                    self?.onChange?(value)
                }
            }
        }
    }
}

@MainActor enum ReaderScreenOrientation {
    private static let masks = NSMapTable<UIWindow, NSNumber>.weakToStrongObjects()

    static func supportedOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        guard let window, let mask = masks.object(forKey: window) else { return .allButUpsideDown }
        return UIInterfaceOrientationMask(rawValue: mask.uintValue)
    }

    static func apply(_ value: String, to window: UIWindow) {
        let mask: UIInterfaceOrientationMask = switch value {
        case "1": .portrait
        case "2": .landscape
        case "3": .all
        case "4": .portraitUpsideDown
        case "5": .landscapeLeft
        default: .allButUpsideDown
        }
        guard mask != supportedOrientations(for: window) else { return }
        if mask == .allButUpsideDown {
            masks.removeObject(forKey: window)
        } else {
            masks.setObject(NSNumber(value: mask.rawValue), forKey: window)
        }
        if #available(iOS 16.0, *) {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if value != "0" {
                window.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
            }
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

struct ReaderProgressRow<Track: View>: View {
    let previousLabel: String
    let nextLabel: String
    let onPrevious: (() -> Void)?
    let onNext: (() -> Void)?
    @ViewBuilder let track: () -> Track

    var body: some View {
        HStack(spacing: 8) {
            arrow("chevron.backward", label: previousLabel, action: onPrevious)
            track().frame(minHeight: 44)
            arrow("chevron.forward", label: nextLabel, action: onNext)
        }
    }

    private func arrow(_ icon: String, label: String, action: (() -> Void)?) -> some View {
        Button { action?() } label: {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .opacity(action == nil ? 0.35 : 1)
        .accessibilityLabel(label)
    }
}

struct ReaderChapterSlider: View {
    let directory: ReaderChapterDirectory
    let currentNumber: Int
    let progress: Double
    let onSelect: (Int) -> Void
    var floatingTitle: String? = nil
    var onPrevious: (() -> Void)? = nil
    var onNext: (() -> Void)? = nil
    @State private var previewNumber: Int?

    var body: some View {
        let count = directory.readableIndices.count
        let number = previewNumber ?? currentNumber
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let previewNumber, directory.readableIndices.indices.contains(previewNumber - 1) {
                    Text(directory.rows[directory.readableIndices[previewNumber - 1]].title)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                    Text("\(previewNumber)/\(count)")
                } else if let floatingTitle {
                    Text(floatingTitle).foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                } else {
                    Text("第 \(currentNumber) 章 / 共 \(count) 章")
                    Spacer(minLength: 0)
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            if floatingTitle != nil {
                ReaderProgressRow(previousLabel: "上一章", nextLabel: "下一章",
                                  onPrevious: onPrevious, onNext: onNext) {
                    track(count: count, number: number)
                }
            } else {
                track(count: count, number: number)
            }
        }
    }

    @ViewBuilder private func track(count: Int, number: Int) -> some View {
        if count > 1 {
            Slider(value: Binding(
                get: { Double(max(number, 1)) },
                set: { previewNumber = Int($0.rounded()) }
            ), in: 1...Double(count), step: 1) { editing in
                if !editing, let previewNumber {
                    self.previewNumber = nil
                    select(previewNumber)
                }
            }
            .tint(floatingTitle == nil ? ReadingTheme.accent : .primary)
            .accessibilityLabel("章节跳转")
            .accessibilityValue("第 \(number) 章，共 \(count) 章")
            .accessibilityIdentifier("reader.chapterSlider")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: select(currentNumber + 1)
                case .decrement: select(currentNumber - 1)
                @unknown default: break
                }
            }
        } else {
            ProgressView(value: progress).tint(floatingTitle == nil ? ReadingTheme.accent : .primary)
        }
    }

    private func select(_ number: Int) {
        guard directory.readableIndices.indices.contains(number - 1) else { return }
        onSelect(directory.readableIndices[number - 1])
    }
}

struct ReaderTableOfContents: View {
    let directory: ReaderChapterDirectory
    let hierarchy: ReaderChapterDirectory.Hierarchy?
    let currentIndex: Int
    let bookTitle: String
    let bookURL: String
    let sourceID: String?
    let cache: ChapterContentCache
    @Binding var descending: Bool
    @Binding var collapsed: Set<Int>
    let onSelect: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        ReadingNavigationStack {
            ScrollViewReader { proxy in
                let entries = hierarchy?.rows(matching: search, descending: descending, collapsed: collapsed)
                let rows = entries == nil ? directory.rows(matching: search, descending: descending) : []
                List {
                    Section {
                        if let entries {
                            ForEach(entries) { entry in
                                hierarchyRow(entry).id(entry.id)
                            }
                        } else {
                            ForEach(rows) { row in
                                chapterRow(row).id(row.id)
                            }
                        }
                    } header: {
                        HStack {
                            Text(bookTitle).lineLimit(1)
                            Spacer()
                            Text("共 \(directory.readableIndices.count) 章")
                        }
                        .textCase(nil)
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if (entries?.isEmpty ?? rows.isEmpty) && isSearching { ReadingUnavailableView.search(text: search) }
                }
                .onAppear { scrollToCurrent(using: proxy) }
                .onChange(of: hierarchy != nil) { _ in
                    if !isSearching { scrollToCurrent(using: proxy) }
                }
                .onChange(of: descending) { _ in
                    scrollToCurrent(using: proxy)
                }
                .onChange(of: isSearching) { searching in
                    if !searching { scrollToCurrent(using: proxy) }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            if let hierarchy { collapsed.subtract(hierarchy.ancestors(for: currentIndex)) }
                            search = ""
                            scrollToCurrent(using: proxy)
                        } label: { Image(systemName: "scope") }
                        .accessibilityLabel("定位当前章节")
                        Button(descending ? "正序" : "倒序") { descending.toggle() }
                    }
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索章节")
        }
    }

    private var isSearching: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func scrollToCurrent(using proxy: ScrollViewProxy) {
        let id = hierarchy?.visibleID(for: currentIndex, collapsed: isSearching ? [] : collapsed) ?? currentIndex
        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
    }

    private func toggle(_ id: Int) {
        if !collapsed.insert(id).inserted { collapsed.remove(id) }
    }

    @ViewBuilder private func chapterRow(_ row: ReaderChapterDirectory.Row) -> some View {
        if row.number != nil {
            chapterButton(row, title: row.title)
                .listRowBackground(rowBackground(for: row.id))
        } else {
            Label(row.title, systemImage: "books.vertical")
                .font(.headline)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        }
    }

    private func hierarchyRow(_ entry: ReaderChapterDirectory.Hierarchy.Row) -> some View {
        let canToggle = entry.hasChildren && !isSearching
        let isCollapsed = collapsed.contains(entry.id)
        let disclosureLabel = "\(isCollapsed ? "展开" : "折叠")\(entry.title)"
        let chevron = Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
            .font(.caption.weight(.semibold))
            .frame(width: 44, height: 44)
        let heading = Text(entry.title).font(.headline)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        return HStack(spacing: 4) {
            if let chapter = entry.chapter {
                chapterButton(chapter, title: entry.title)
                if canToggle {
                    Button { toggle(entry.id) } label: { chevron.contentShape(Rectangle()) }
                        .accessibilityLabel(disclosureLabel)
                }
            } else if canToggle {
                Button { toggle(entry.id) } label: {
                    HStack {
                        heading
                        chevron
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(disclosureLabel)
            } else {
                heading
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, CGFloat(min(entry.depth, 8)) * 16)
        .listRowBackground(rowBackground(for: entry.chapter?.id))
    }

    private func rowBackground(for chapter: Int?) -> Color {
        chapter == currentIndex ? ReadingTheme.accent.opacity(0.08) : Color.clear
    }

    private func chapterButton(_ row: ReaderChapterDirectory.Row, title: String) -> some View {
        let current = row.id == currentIndex
        return Button { onSelect(row.id) } label: {
            HStack(spacing: 12) {
                if let number = row.number {
                    Text("\(number)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(current ? ReadingTheme.accent : .secondary)
                        .frame(minWidth: 28, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).lineLimit(2)
                    if current {
                        Text("正在阅读")
                            .font(.caption)
                            .foregroundStyle(ReadingTheme.accent)
                    }
                }
                Spacer(minLength: 0)
                if let sourceID {
                    ChapterAvailabilityIcon(bookURL: bookURL, chapterURL: row.chapterURL, sourceID: sourceID, cache: cache)
                }
            }
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("reader.toc.\(row.id)")
    }
}

struct ChapterAvailabilityIcon: View {
    let bookURL: String
    let chapterURL: String
    let sourceID: String
    var cache: ChapterContentCache = .live()
    @State private var isCached: Bool?

    var body: some View {
        ZStack {
            if isCached == false {
                Image(systemName: "icloud")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("未下载")
            }
        }
        .frame(width: 24)
        .task(id: [bookURL, chapterURL, sourceID]) {
            isCached = nil
            let changes = await cache.availability(bookURL: bookURL, chapterURL: chapterURL, sourceID: sourceID)
            for await cached in changes {
                guard !Task.isCancelled else { return }
                isCached = cached
            }
        }
    }
}

struct ReaderChapterLoadingOverlay: View {
    let title: String
    let foreground: Color
    let background: Color
    @State private var showsIndicator = false

    var body: some View {
        ZStack {
            if showsIndicator {
                HStack(spacing: 12) {
                    ProgressView().tint(foreground)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("正在打开本章").font(.subheadline.weight(.semibold))
                        Text(title).font(.caption).lineLimit(1)
                    }
                }
                .foregroundStyle(foreground)
                .padding(.horizontal, 18)
                .padding(.vertical, 13)
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(background.opacity(0.82))
                        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(foreground.opacity(0.14))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("reader.chapterLoading")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .task {
            do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
            showsIndicator = true
        }
    }
}
