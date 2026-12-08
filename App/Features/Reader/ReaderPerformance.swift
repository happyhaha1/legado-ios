import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Everything that makes a curl turn drawable before the finger asks for it: the page key, the
// bounded store of prepared whole-page images, the offscreen renderer that paints one page (paper,
// photograph, running head and folio, then TextKit's glyphs), and the measurements that prove the
// pixels reached the screen.

/// Which prepared turn a measurement belongs to. `cold` means the images had to be rendered when
/// the turn began; `warm` means an idle prewarm had already put them, and the Metal atlases, in
/// place.
enum ReaderCurlTurnCategory: String, Codable, Sendable {
    case cold
    case warm
    case crossChapter = "cross_chapter"
    case cancel
}

/// Everything a prepared turn depends on. A key that does not change while any of these do would
/// serve a stale page: the renderer's identity keeps two readers' caches apart, the generation is
/// bumped whenever the text, style or layout is reflowed, and the rest pins the appearance.
struct ReaderCurlPageKey: Hashable {
    /// The preparation store this turn belongs to; the same book opened twice gets two stores.
    let renderer: Int
    /// Bumped on reflow, content change, hold and chapter move; an old generation never commits.
    let generation: Int
    let chapter: Int
    /// The leading page of the origin, not the raw scroll position.
    let lead: Int
    let forward: Bool
    /// The chrome's appearance identity, so a changed running head invalidates the images.
    let appearance: Int
    /// A hash of the text style that produced the pagination.
    let style: Int
    let width: CGFloat
    let height: CGFloat
    let scale: CGFloat
    let spreadGap: CGFloat?
    let paper: Int
    let background: Int
}

/// One prepared turn: the page it starts on and the page it lands on, both whole.
struct ReaderPageTurnImages {
    let key: ReaderCurlPageKey
    let origin: UIImage
    let destination: UIImage
    let originPage: Int
    let destinationPage: Int
    let cacheHit: Bool
    let snapshotMilliseconds: Double
    let textureMilliseconds: Double
}

/// A small LRU-ish store for the current, previous and next turns. Bounded so a long reading
/// session cannot keep whole-page bitmaps alive; `removeAll` when the reader goes away.
final class ReaderPagePreparationStore {
    /// Identity of this reader's store, part of every scene key. Derived from the instance
    /// instead of a process-wide counter: no shared mutable state to synchronise, and two
    /// readers can never hand each other a texture built for different content.
    var renderer: Int { Int(bitPattern: ObjectIdentifier(self)) }

    private let limit: Int
    private var entries: [ReaderCurlPageKey: ReaderPageTurnImages] = [:]
    private var order: [ReaderCurlPageKey] = []

    init(limit: Int = 3) {
        self.limit = max(limit, 1)
    }

    var count: Int { entries.count }

    func take(_ key: ReaderCurlPageKey) -> ReaderPageTurnImages? {
        entries[key]
    }

    func put(_ prepared: ReaderPageTurnImages) {
        if entries[prepared.key] == nil { order.append(prepared.key) }
        entries[prepared.key] = prepared
        while order.count > limit {
            entries.removeValue(forKey: order.removeFirst())
        }
    }

    /// Forgets everything this store prepared. Called when the reader is torn down or reflows.
    func removeAll() {
        entries.removeAll()
        order.removeAll()
    }
}

// MARK: - Page rendering

/// Paints one page exactly as the live pager does, without moving the live pager: the paper and
/// the photograph from the existing snapshot recipe, the running head and folio from the chrome
/// closure, and TextKit's own glyphs for each column, clipped to the page's band.
@MainActor
enum ReaderPageImageRenderer {
    static func image(pages: [ReaderTextPage], pageIndex: Int,
                      textView: UITextView, surface: UIView,
                      isSpread: Bool, spreadGap: CGFloat,
                      paper: UIColor, backgroundImage: UIImage?,
                      chrome: UIImage?) -> UIImage {
        let size = surface.bounds.size
        let scale = surface.window?.screen.scale ?? surface.contentScaleFactor
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.preferredRange = .standard
        format.opaque = true
        let insets = textView.textContainerInset
        // A UIScrollView's bounds origin is its content offset, so converting `bounds` would
        // shift the page by however far the reader has scrolled. The frame is the viewport.
        let body = textView.superview.map { $0.convert(textView.frame, to: surface) }
            ?? textView.frame
        let viewport = max(body.height - insets.top - insets.bottom, 1)
        let columnWidth = isSpread ? max((body.width - spreadGap) / 2, 1) : body.width

        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            // Glyphs painted into an opaque bitmap get CoreGraphics stem darkening, the live
            // UITextView draws its own and does not. A page that goes on to replace that view in
            // place would show the text snapping heavier the moment the bitmap takes over.
            context.setAllowsFontSmoothing(false)
            context.setShouldSmoothFonts(false)
            paper.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            if let backgroundImage {
                drawBackground(backgroundImage, in: size, surface: surface, context: context)
            }
            chrome?.draw(in: CGRect(origin: .zero, size: size))

            if pages.indices.contains(pageIndex) {
                drawColumn(pages[pageIndex], x: 0, columnWidth: columnWidth,
                           textView: textView, body: body, viewport: viewport, context: context)
            }
            if isSpread, pages.indices.contains(pageIndex + 1) {
                drawColumn(pages[pageIndex + 1], x: columnWidth + spreadGap, columnWidth: columnWidth,
                           textView: textView, body: body, viewport: viewport, context: context)
            }
        }
    }

    private static func drawColumn(_ page: ReaderTextPage, x: CGFloat, columnWidth: CGFloat,
                                   textView: UITextView, body: CGRect, viewport: CGFloat,
                                   context: CGContext) {
        let manager = textView.layoutManager
        let container = textView.textContainer
        manager.ensureLayout(for: container)
        let glyphs = manager.glyphRange(forCharacterRange: page.characterRange,
                                        actualCharacterRange: nil)
        guard glyphs.length > 0 else { return }
        let inset = textView.textContainerInset
        let clip = CGRect(x: body.minX + x, y: body.minY + inset.top,
                          width: columnWidth, height: min(page.height, viewport))
        context.saveGState()
        context.clip(to: clip)
        manager.drawGlyphs(forGlyphRange: glyphs,
                           at: CGPoint(x: body.minX + x + inset.left,
                                       y: body.minY + inset.top - page.offset))
        context.restoreGState()
    }

    /// The photograph's recipe from `ReaderTextView.pageSnapshot`: cover the surface with the
    /// image as it would cover the window, offset by the surface's crop inside that window.
    private static func drawBackground(_ image: UIImage, in size: CGSize, surface: UIView,
                                       context: CGContext) {
        let canvas = surface.window?.bounds ?? CGRect(origin: .zero, size: size)
        let crop = surface.window.map { surface.convert(surface.bounds, to: $0) } ?? surface.bounds
        let factor = max(canvas.width / max(image.size.width, 1),
                         canvas.height / max(image.size.height, 1))
        let drawn = CGSize(width: image.size.width * factor, height: image.size.height * factor)
        let origin = CGPoint(x: (canvas.width - drawn.width) / 2 - crop.minX,
                             y: (canvas.height - drawn.height) / 2 - crop.minY)
        context.saveGState()
        context.clip(to: CGRect(origin: .zero, size: size))
        image.draw(in: CGRect(origin: origin, size: drawn))
        context.restoreGState()
    }

}

// MARK: - Chrome

/// Renders the reader's running head and folio offscreen, once per page and identity, through the
/// same chrome closure the live page uses. The body is left to the page renderer.
@MainActor
final class ReaderChromeImageRenderer {
    private struct Key: Hashable {
        let identity: Int
        let page: Int
        let total: Int
        let width: Int
        let height: Int
        let scale: Int
    }

    private let limit: Int
    private var build: ((Int, Int) -> AnyView)?
    private var environment = EnvironmentValues()
    private var identity = Int.min
    private var cache: [Key: UIImage] = [:]
    private var order: [Key] = []

    init(limit: Int = 4) {
        self.limit = max(limit, 1)
    }

    func update(identity: Int, environment: EnvironmentValues,
                build: @escaping (Int, Int) -> AnyView) {
        if identity != self.identity {
            cache.removeAll()
            order.removeAll()
        }
        self.identity = identity
        self.environment = environment
        self.build = build
    }

    func image(page: Int, total: Int, size: CGSize, scale: CGFloat,
               windowScene: UIWindowScene?) -> UIImage? {
        guard let build, size.width >= 1, size.height >= 1 else { return nil }
        let key = Key(identity: identity, page: page, total: total,
                      width: Int(size.width.rounded()), height: Int(size.height.rounded()),
                      scale: Int((scale * 100).rounded()))
        if let cached = cache[key] { return cached }

        let content = build(page, total)
            .environment(\.colorScheme, environment.colorScheme)
            .environment(\.dynamicTypeSize, environment.dynamicTypeSize)
            .environment(\.layoutDirection, environment.layoutDirection)
            .environment(\.locale, environment.locale)
        let host = UIHostingController(rootView: content)
        if #available(iOS 16.4, *) {
            host.safeAreaRegions = []
        }
        host.view.backgroundColor = .clear
        host.view.isOpaque = false
        host.view.frame = CGRect(origin: .zero, size: size)

        // SwiftUI needs a window to lay the chrome out at the page's size. The window sits off
        // screen and below everything else, and is torn down before this returns, so no pixel of
        // it is ever shown and the live hierarchy is not touched.
        var window: UIWindow?
        if let windowScene {
            let hostWindow = UIWindow(windowScene: windowScene)
            hostWindow.frame = CGRect(origin: CGPoint(x: -size.width, y: -size.height), size: size)
            hostWindow.windowLevel = UIWindow.Level(rawValue: -1_000)
            hostWindow.rootViewController = host
            hostWindow.isHidden = false
            window = hostWindow
        }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            host.view.layer.render(in: renderer.cgContext)
        }
        window?.isHidden = true
        window?.rootViewController = nil
        store(image, for: key)
        return image
    }

    private func store(_ image: UIImage, for key: Key) {
        if cache[key] == nil { order.append(key) }
        cache[key] = image
        while order.count > limit {
            cache.removeValue(forKey: order.removeFirst())
        }
    }
}

// MARK: - Clock

enum ReaderCurlClock {
    /// The uptime clock `CACurrentMediaTime` and `MTLDrawable.presentedTime` share: a gesture's
    /// timestamp and a frame's presentation can be subtracted without a conversion.
    static func uptime() -> CFTimeInterval { ProcessInfo.processInfo.systemUptime }
}

@MainActor
enum ReaderCurlDisplay {
    /// The display's own cadence, so a 120 Hz panel is not scored against 60.
    static var frameTargetFPS: Int { max(UIScreen.main.maximumFramesPerSecond, 60) }
    static var frameInterval: CFTimeInterval { 1 / Double(frameTargetFPS) }
}

// MARK: - Measurements

/// What the caller knows when a turn begins.
struct ReaderCurlTurnRecording {
    let category: ReaderCurlTurnCategory
    let forward: Bool
    let cacheHit: Bool
    let snapshotMilliseconds: Double
    let textureMilliseconds: Double
    let inputUptime: CFTimeInterval?
}

/// One recorded turn. Numbers and flags only: no book text, no source or chapter URLs, so a
/// report can be shared without leaking what the reader was reading.
struct ReaderCurlTurnSample: Codable, Sendable, Identifiable {
    let id: Int
    let category: String
    let forward: Bool
    let cacheHit: Bool
    let snapshotMilliseconds: Double
    let textureMilliseconds: Double
    let inputToFirstPresentMilliseconds: Double?
    let schedulerFrames: Int
    let schedulerLateFrames: Int
    let presentedFrames: Int
    let averagePresentedIntervalMilliseconds: Double?
    let maxPresentedIntervalMilliseconds: Double?
    let p95PresentedIntervalMilliseconds: Double?
    let unavailablePresentedIntervals: Int
    let frameTargetFPS: Int
    let landed: Bool
    let startedAt: Date
}

struct ReaderCurlMetricsSnapshot: Codable, Sendable {
    struct Category: Codable, Sendable, Identifiable {
        let category: String
        let turns: Int
        let cacheHits: Int
        let cancelled: Int
        let unavailableFirstPresentations: Int
        let averageFirstPresentMilliseconds: Double?
        /// CADisplayLink ticks and their late cadence. This is the scheduler, not the screen.
        let schedulerFrames: Int
        let schedulerLateFrames: Int
        /// Drawable presentation timestamps: frames that actually reached the display.
        let presentedFrames: Int
        let unavailablePresentedIntervals: Int
        let averagePresentedIntervalMilliseconds: Double?
        let maxPresentedIntervalMilliseconds: Double?
        /// Only kept with `-uiCurlDiagnostics`; nil means the ring was not recorded.
        let p95PresentedIntervalMilliseconds: Double?

        var id: String { category }
    }

    let generatedAt: Date
    /// The panel's maximum refresh rate, not a measured cadence.
    let frameTargetFPS: Int
    let diagnosticsEnabled: Bool
    let categories: [Category]
    let turns: [ReaderCurlTurnSample]
}

/// Bounded measurements, safe to touch from Metal's presentation thread. Every drawable
/// presentation is folded into constant-cost counters and sums; only `-uiCurlDiagnostics` also
/// keeps a bounded ring for p95 (the ring is written per frame, sorted only on snapshot).
final class ReaderCurlMetrics: @unchecked Sendable {
    static let shared = ReaderCurlMetrics()

    private final class IntervalRing {
        static let capacity = 128
        private var values = [Double](repeating: 0, count: IntervalRing.capacity)
        private var count = 0

        func append(_ value: Double) {
            values[count % IntervalRing.capacity] = value
            count &+= 1
        }

        /// Sorted only when a report is built, never per frame.
        var percentile95: Double? {
            guard count > 0 else { return nil }
            let kept = min(count, IntervalRing.capacity)
            var sorted = Array(values[0..<kept])
            sorted.sort()
            let rank = Int((0.95 * Double(kept)).rounded(.up)) - 1
            return sorted[min(max(rank, 0), kept - 1)]
        }
    }

    private struct IntervalAggregate {
        var presentedFrames = 0
        var samples = 0
        var total = 0.0
        var maximum = 0.0
        var unavailable = 0

        mutating func add(_ milliseconds: Double) {
            samples += 1
            total += milliseconds
            maximum = max(maximum, milliseconds)
        }

        var average: Double? { samples > 0 ? total / Double(samples) : nil }
    }

    private final class CategoryCounter {
        var turns = 0
        var cacheHits = 0
        var cancelled = 0
        var unavailableFirst = 0
        var firstTotal = 0.0
        var firstSamples = 0
        var schedulerFrames = 0
        var schedulerLateFrames = 0
        var intervals = IntervalAggregate()
        var ring: IntervalRing?
    }

    private struct Pending {
        let start: ReaderCurlTurnRecording
        let startedAt: Date
        var firstSeen = false
        var firstPresentMilliseconds: Double?
        var lastPresentedTime: CFTimeInterval?
        var intervals = IntervalAggregate()
        var ring: IntervalRing?
    }

    private let lock = NSLock()
    private let diagnosticsEnabled =
        ProcessInfo.processInfo.arguments.contains("-uiCurlDiagnostics")
    private let sampleLimit = 64
    private var samples: [ReaderCurlTurnSample] = []
    private var counters: [String: CategoryCounter] = [:]
    private var pending: [Int: Pending] = [:]
    private var nextToken = 1
    private var lastFrameTargetFPS = 0

    /// Starts a turn's measurement. The token is always returned; the counters it feeds are small
    /// and bounded, so they are kept even when the detailed recording is off.
    func begin(_ start: ReaderCurlTurnRecording) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let key = start.category.rawValue
        let counter = counters[key] ?? CategoryCounter()
        counter.turns += 1
        if start.cacheHit { counter.cacheHits += 1 }
        counters[key] = counter
        let token = nextToken
        nextToken &+= 1
        pending[token] = Pending(start: start, startedAt: Date())
        return token
    }

    /// One drawable reached the display. `presentedTime` is the drawable's own presentation
    /// timestamp, never the GPU completion time or the display link's tick. The first present
    /// latency is aggregated whether or not detailed recording is enabled; the ring/sample/log
    /// are gated by `-uiCurlDiagnostics`.
    func recordPresentation(token: Int, presentedTime: CFTimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = pending[token] else { return }
        let key = entry.start.category.rawValue
        let counter = counters[key] ?? CategoryCounter()
        let valid = presentedTime.isFinite && presentedTime > 0

        if !entry.firstSeen {
            entry.firstSeen = true
            if valid, let input = entry.start.inputUptime {
                let latency = max(0, (presentedTime - input) * 1_000)
                entry.firstPresentMilliseconds = latency
                counter.firstTotal += latency
                counter.firstSamples += 1
            } else {
                // Invalid timestamp, or no request time to measure from: no latency is invented.
                counter.unavailableFirst += 1
            }
        }

        if valid, let last = entry.lastPresentedTime {
            let interval = (presentedTime - last) * 1_000
            if interval.isFinite, interval > 0 {
                entry.intervals.add(interval)
                counter.intervals.add(interval)
                if diagnosticsEnabled {
                    let turnRing = entry.ring ?? IntervalRing()
                    turnRing.append(interval)
                    entry.ring = turnRing
                    let categoryRing = counter.ring ?? IntervalRing()
                    categoryRing.append(interval)
                    counter.ring = categoryRing
                }
            } else {
                entry.intervals.unavailable += 1
                counter.intervals.unavailable += 1
            }
        }

        if valid {
            entry.lastPresentedTime = presentedTime
            entry.intervals.presentedFrames += 1
            counter.intervals.presentedFrames += 1
        } else {
            entry.intervals.unavailable += 1
            counter.intervals.unavailable += 1
        }

        pending[token] = entry
        counters[key] = counter
    }

    /// Ends a turn's measurement. `schedulerFrames`/`schedulerLateFrames` are CADisplayLink ticks
    /// and are reported separately from the drawable-presented intervals.
    func end(token: Int, schedulerFrames: Int, schedulerLateFrames: Int,
             frameTargetFPS: Int, landed: Bool) {
        lock.lock()
        let entry = pending.removeValue(forKey: token)
        if let entry {
            let key = entry.start.category.rawValue
            let counter = counters[key] ?? CategoryCounter()
            counter.schedulerFrames += max(schedulerFrames, 0)
            counter.schedulerLateFrames += max(schedulerLateFrames, 0)
            if !landed { counter.cancelled += 1 }
            if frameTargetFPS > lastFrameTargetFPS { lastFrameTargetFPS = frameTargetFPS }
            if diagnosticsEnabled {
                samples.append(ReaderCurlTurnSample(
                    id: token,
                    category: entry.start.category.rawValue,
                    forward: entry.start.forward,
                    cacheHit: entry.start.cacheHit,
                    snapshotMilliseconds: entry.start.snapshotMilliseconds,
                    textureMilliseconds: entry.start.textureMilliseconds,
                    inputToFirstPresentMilliseconds: entry.firstPresentMilliseconds,
                    schedulerFrames: max(schedulerFrames, 0),
                    schedulerLateFrames: max(schedulerLateFrames, 0),
                    presentedFrames: entry.intervals.presentedFrames,
                    averagePresentedIntervalMilliseconds: entry.intervals.average,
                    maxPresentedIntervalMilliseconds: entry.intervals.samples > 0
                        ? entry.intervals.maximum : nil,
                    p95PresentedIntervalMilliseconds: entry.ring?.percentile95,
                    unavailablePresentedIntervals: entry.intervals.unavailable,
                    frameTargetFPS: frameTargetFPS,
                    landed: landed,
                    startedAt: entry.startedAt
                ))
                if samples.count > sampleLimit {
                    samples.removeFirst(samples.count - sampleLimit)
                }
            }
            counters[key] = counter
        }
        lock.unlock()

        if diagnosticsEnabled {
            NSLog("CURL_TURN category=%@ forward=%@ cacheHit=%@ schedulerLate=%d/%d presented=%d firstMs=%@ landed=%@",
                  entry?.start.category.rawValue ?? "unknown",
                  entry?.start.forward == true ? "1" : "0",
                  entry?.start.cacheHit == true ? "1" : "0",
                  schedulerLateFrames, schedulerFrames,
                  entry?.intervals.presentedFrames ?? 0,
                  entry?.firstPresentMilliseconds.map { String(format: "%.1f", $0) } ?? "unavailable",
                  landed ? "1" : "0")
        }
    }

    func snapshot() -> ReaderCurlMetricsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let categories = counters.keys.sorted().compactMap { key -> ReaderCurlMetricsSnapshot.Category? in
            guard let counter = counters[key] else { return nil }
            return ReaderCurlMetricsSnapshot.Category(
                category: key,
                turns: counter.turns,
                cacheHits: counter.cacheHits,
                cancelled: counter.cancelled,
                unavailableFirstPresentations: counter.unavailableFirst,
                averageFirstPresentMilliseconds: counter.firstSamples > 0
                    ? counter.firstTotal / Double(counter.firstSamples) : nil,
                schedulerFrames: counter.schedulerFrames,
                schedulerLateFrames: counter.schedulerLateFrames,
                presentedFrames: counter.intervals.presentedFrames,
                unavailablePresentedIntervals: counter.intervals.unavailable,
                averagePresentedIntervalMilliseconds: counter.intervals.average,
                maxPresentedIntervalMilliseconds: counter.intervals.samples > 0
                    ? counter.intervals.maximum : nil,
                p95PresentedIntervalMilliseconds: counter.ring?.percentile95
            )
        }
        return ReaderCurlMetricsSnapshot(
            generatedAt: Date(),
            frameTargetFPS: lastFrameTargetFPS,
            diagnosticsEnabled: diagnosticsEnabled,
            categories: categories,
            turns: samples
        )
    }

    /// JSON with only measurements, so a report can leave the device without book content.
    func reportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(snapshot())
    }

    func reset() {
        lock.lock()
        samples.removeAll()
        counters.removeAll()
        pending.removeAll()
        lastFrameTargetFPS = 0
        lock.unlock()
    }
}

// MARK: - Report

/// The exportable report: a `FileDocument` written through the real file exporter, so a failed
/// write reaches the UI instead of being swallowed.
struct ReaderCurlReportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    static var writableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data = Data()) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Settings entry: the bounded counters are always available; the per-turn detail and p95 need
/// the `-uiCurlDiagnostics` launch argument.
struct ReaderPerformanceView: View {
    @State private var snapshot = ReaderCurlMetrics.shared.snapshot()
    @State private var document: ReaderCurlReportDocument?
    @State private var showsExporter = false
    @State private var exportError = ""
    @State private var showsExportError = false

    var body: some View {
        List {
            Section {
                if snapshot.categories.isEmpty {
                    Text("还没有翻页记录。").foregroundStyle(.secondary)
                } else {
                    ForEach(snapshot.categories) { category in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(title(for: category.category)).font(.body.weight(.medium))
                                Spacer()
                                Text("\(category.turns) 次").font(.callout.monospacedDigit())
                            }
                            if let latency = category.averageFirstPresentMilliseconds {
                                Text("首帧均值 \(latency, specifier: "%.1f") ms")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if category.unavailableFirstPresentations > 0 {
                                Text("首帧测量不可用（\(category.unavailableFirstPresentations) 次无有效时间戳或请求时间）")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let average = category.averagePresentedIntervalMilliseconds,
                               let maximum = category.maxPresentedIntervalMilliseconds {
                                Text("实际呈现间隔 均值 \(average, specifier: "%.1f") · 最大 \(maximum, specifier: "%.1f") ms")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let p95 = category.p95PresentedIntervalMilliseconds {
                                    Text("p95 \(p95, specifier: "%.1f") ms · 有效呈现 \(category.presentedFrames) 帧")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if category.unavailablePresentedIntervals > 0 {
                                    Text("另有 \(category.unavailablePresentedIntervals) 次呈现时间不可用")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            } else if category.presentedFrames > 0 {
                                Text("实际呈现 \(category.presentedFrames) 帧，尚无可比较的呈现间隔")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if category.unavailablePresentedIntervals > 0 {
                                Text("实际呈现间隔不可用（\(category.unavailablePresentedIntervals) 次无有效时间戳）")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if category.schedulerFrames > 0 {
                                Text("调度器节拍 迟到 \(category.schedulerLateFrames) / \(category.schedulerFrames)（CADisplayLink，非实际掉帧） · 缓存命中 \(category.cacheHits) · 取消 \(category.cancelled)")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("缓存命中 \(category.cacheHits) · 取消 \(category.cancelled)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("reader.performance.category.\(category.category)")
                    }
                }
            } header: {
                Text("翻页")
            } footer: {
                Text("屏幕上限 \(snapshot.frameTargetFPS) Hz。首帧为请求发出到 drawable 呈现；实际呈现间隔来自相邻 drawable presentedTime，不是 GPU 完成时间或调度器节拍。"
                     + (snapshot.diagnosticsEnabled
                        ? "已启用逐帧细节（p95、最近翻页）。"
                        : "逐帧细节未启用（使用 -uiCurlDiagnostics 启动可记录 p95 与最近翻页）。"))
            }

            if !snapshot.turns.isEmpty {
                Section("最近翻页") {
                    ForEach(snapshot.turns.reversed()) { turn in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(title(for: turn.category))
                                if !turn.forward { Text("回翻").foregroundStyle(.secondary) }
                                Spacer()
                                Text(turn.cacheHit ? "预热" : "冷启动")
                                    .foregroundStyle(.secondary)
                            }
                            .font(.callout)
                            Text(measurement(turn)).font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                Button("导出 JSON") {
                    do {
                        document = ReaderCurlReportDocument(
                            data: try ReaderCurlMetrics.shared.reportData()
                        )
                        showsExporter = true
                    } catch {
                        exportError = error.localizedDescription
                        showsExportError = true
                    }
                }
                .accessibilityIdentifier("reader.performance.export")
                Button("清空记录", role: .destructive) {
                    ReaderCurlMetrics.shared.reset()
                    snapshot = ReaderCurlMetrics.shared.snapshot()
                }
            }
        }
        .navigationTitle("翻页性能")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .fileExporter(isPresented: $showsExporter, document: document,
                      contentType: .json, defaultFilename: "reader-page-turn-metrics") { result in
            if case .failure(let error) = result {
                exportError = error.localizedDescription
                showsExportError = true
            }
        }
        .alert("导出失败", isPresented: $showsExportError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(exportError)
        }
    }

    private func refresh() {
        snapshot = ReaderCurlMetrics.shared.snapshot()
    }

    private func title(for category: String) -> String {
        switch category {
        case ReaderCurlTurnCategory.cold.rawValue: return "冷启动"
        case ReaderCurlTurnCategory.warm.rawValue: return "已预热"
        case ReaderCurlTurnCategory.crossChapter.rawValue: return "跨章"
        case ReaderCurlTurnCategory.cancel.rawValue: return "取消"
        default: return category
        }
    }

    private func measurement(_ turn: ReaderCurlTurnSample) -> String {
        var parts: [String] = []
        if let latency = turn.inputToFirstPresentMilliseconds {
            parts.append(String(format: "首帧 %.1f ms", latency))
        } else {
            parts.append("首帧不可用")
        }
        if let average = turn.averagePresentedIntervalMilliseconds,
           let maximum = turn.maxPresentedIntervalMilliseconds {
            parts.append(String(format: "实际呈现间隔 %.1f/%.1f ms", average, maximum))
        }
        parts.append("呈现 \(turn.presentedFrames) 帧")
        if turn.unavailablePresentedIntervals > 0 {
            parts.append("\(turn.unavailablePresentedIntervals) 次时间不可用")
        }
        if let p95 = turn.p95PresentedIntervalMilliseconds {
            parts.append(String(format: "p95 %.1f ms", p95))
        }
        parts.append(String(format: "快照 %.1f ms", turn.snapshotMilliseconds))
        parts.append(String(format: "上传 %.1f ms", turn.textureMilliseconds))
        parts.append("调度器 \(turn.schedulerLateFrames)/\(turn.schedulerFrames) 迟到")
        if !turn.landed { parts.append("回退") }
        return parts.joined(separator: " · ")
    }
}
