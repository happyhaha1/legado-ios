import UIKit
import XCTest
@testable import Legado

/// Consumer-level tests for the offscreen page preparation: a real `UITextView` paginated by
/// `ReaderTextPage`, painted by `ReaderPageImageRenderer`, and a real preparation store handing
/// back the same bitmaps. Nothing here fabricates a presentation timestamp.
@MainActor
final class ReaderPagePreparationTests: XCTestCase {
    private var surface: UIView!
    private var textView: UITextView!

    override func setUp() {
        super.setUp()
        ReaderCurlMetrics.shared.reset()
        surface = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        surface.contentScaleFactor = 1
        textView = UITextView(frame: CGRect(x: 10, y: 40, width: 280, height: 320))
        textView.contentScaleFactor = 1
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6)
        textView.isEditable = false
        textView.isSelectable = true
        textView.attributedText = NSAttributedString(
            string: (0..<160).map { "Line \($0) paints the page offscreen. " }.joined(),
            attributes: [.font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor.red]
        )
        surface.addSubview(textView)
        surface.layoutIfNeeded()
        textView.layoutIfNeeded()
        textView.layoutManager.ensureLayout(for: textView.textContainer)
    }

    private var viewport: CGFloat {
        max(textView.bounds.height - textView.textContainerInset.top
            - textView.textContainerInset.bottom, 1)
    }

    private func pages() -> [ReaderTextPage] {
        ReaderTextPage.layout(in: textView, height: viewport, fitsTrailingLineSpacing: false)
    }

    private func render(_ index: Int, chrome: UIImage? = nil,
                        background: UIImage? = nil) -> UIImage {
        ReaderPageImageRenderer.image(
            pages: pages(), pageIndex: index, textView: textView, surface: surface,
            isSpread: false, spreadGap: 0, paper: .white, backgroundImage: background,
            chrome: chrome
        )
    }

    private func chrome() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: surface.bounds.size, format: format).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 24))
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 376, width: 300, height: 24))
        }
    }

    func testPreparingBothPagesLeavesTheLiveTextViewUntouched() {
        let pages = pages()
        XCTAssertGreaterThan(pages.count, 2, "the fixture must paginate")

        textView.contentOffset = CGPoint(x: 0, y: pages[2].offset)
        textView.selectedRange = NSRange(location: 10, length: 4)
        let offset = textView.contentOffset
        let selection = textView.selectedRange
        let text = textView.textStorage.string
        let glyphs = textView.layoutManager.numberOfGlyphs

        _ = render(0, chrome: chrome())
        _ = render(1, chrome: chrome())

        XCTAssertEqual(textView.contentOffset, offset)
        XCTAssertEqual(textView.selectedRange, selection)
        XCTAssertEqual(textView.textStorage.string, text)
        XCTAssertEqual(textView.layoutManager.numberOfGlyphs, glyphs)
    }

    func testChromeBandsAndBodyGlyphsArePaintedInTheirOwnAreas() throws {
        let image = render(0, chrome: chrome())
        let map = try XCTUnwrap(Bitmap(image))

        let top = map.color(x: 150, y: 10)
        XCTAssertGreaterThan(top.b, 150, "the running head stays in the top band")
        XCTAssertLessThan(top.r, 100)
        let footer = map.color(x: 150, y: 390)
        XCTAssertGreaterThan(footer.g, 150, "the folio stays in the footer band")
        XCTAssertLessThan(footer.r, 100)
        // The bands are painted only in their own strip; the page body stays paper and glyphs.
        XCTAssertFalse(map.contains(in: CGRect(x: 0, y: 24, width: 300, height: 352)) { r, g, b in
            (b > 150 && r < 100) || (g > 150 && b < 100 && r < 100)
        }, "chrome is not smeared over the body")

        let body = CGRect(x: 12, y: 50, width: 276, height: 300)
        XCTAssertTrue(map.contains(in: body) { r, g, b in r > 150 && g < 100 && b < 100 },
                      "real TextKit glyphs reach the body band")
    }

    func testDestinationPageDiffersFromOriginAndKeepsTheBackground() throws {
        let magenta = solidImage(.magenta)
        let origin = render(0, background: magenta)
        let destination = render(1, background: magenta)
        XCTAssertNotEqual(origin.pngData(), destination.pngData())

        let map = try XCTUnwrap(Bitmap(destination))
        let corner = map.color(x: 2, y: 2)
        XCTAssertGreaterThan(corner.r, 150, "the photo background shows around the text")
        XCTAssertLessThan(corner.g, 100)
        XCTAssertGreaterThan(corner.b, 150)
        XCTAssertTrue(map.contains(in: CGRect(x: 12, y: 50, width: 276, height: 300)) { r, g, b in
            r > 150 && g < 100 && b < 100
        })
    }

    func testStoreReusesRenderedPairsAndInvalidatesOnANewGeneration() throws {
        let pages = pages()
        let first = render(0, chrome: nil)
        let second = render(1, chrome: nil)
        let third = render(2, chrome: nil)
        let fourth = render(3, chrome: nil)
        XCTAssertGreaterThan(pages.count, 3)

        let store = ReaderPagePreparationStore(limit: 2)
        let keyA = key(store, lead: 0, generation: 1)
        let keyB = key(store, lead: 1, generation: 1)
        let keyC = key(store, lead: 2, generation: 1)
        store.put(pair(keyA, first, second))
        store.put(pair(keyB, second, third))

        let reused = try XCTUnwrap(store.take(keyB))
        XCTAssertTrue(reused.origin === second, "the store hands back the bitmap it was given")
        XCTAssertTrue(reused.destination === third)

        store.put(pair(keyC, third, fourth))
        XCTAssertEqual(store.count, 2)
        XCTAssertNil(store.take(keyA), "the oldest rendered pair is evicted")
        XCTAssertNotNil(store.take(keyC))

        let reflowed = key(store, lead: 1, generation: 2)
        XCTAssertNil(store.take(reflowed), "a new layout generation is never served old bitmaps")
        store.removeAll()
        XCTAssertNil(store.take(keyB))
    }

    // MARK: - Measurements

    func testMissingPresentationTimeIsCountedAndProducesNoLatency() {
        let metrics = ReaderCurlMetrics.shared
        let token = metrics.begin(ReaderCurlTurnRecording(
            category: .cold, forward: true, cacheHit: false,
            snapshotMilliseconds: 2, textureMilliseconds: 3, inputUptime: 1_000
        ))
        // Simulator drawables report 0; that is "not available", never a latency.
        metrics.recordPresentation(token: token, presentedTime: 0)
        metrics.end(token: token, schedulerFrames: 4, schedulerLateFrames: 1,
                    frameTargetFPS: 120, landed: false)

        let category = metrics.snapshot().categories.first { $0.category == "cold" }
        XCTAssertEqual(category?.turns, 1)
        XCTAssertEqual(category?.cancelled, 1)
        XCTAssertEqual(category?.unavailableFirstPresentations, 1)
        XCTAssertNil(category?.averageFirstPresentMilliseconds)
        XCTAssertEqual(category?.presentedFrames, 0)
        XCTAssertEqual(category?.unavailablePresentedIntervals, 1)
        XCTAssertNil(category?.averagePresentedIntervalMilliseconds)
        XCTAssertNil(category?.p95PresentedIntervalMilliseconds)
        XCTAssertEqual(category?.schedulerFrames, 4)
        XCTAssertEqual(category?.schedulerLateFrames, 1)
        XCTAssertEqual(metrics.snapshot().frameTargetFPS, 120)
    }

    func testPresentationAggregatesFromAdjacentDrawableTimes() throws {
        let metrics = ReaderCurlMetrics.shared
        let token = metrics.begin(ReaderCurlTurnRecording(
            category: .warm, forward: true, cacheHit: true,
            snapshotMilliseconds: 0, textureMilliseconds: 0, inputUptime: 100
        ))
        metrics.recordPresentation(token: token, presentedTime: 100.010) // first: 10 ms
        metrics.recordPresentation(token: token, presentedTime: 100.026) // 16 ms
        metrics.recordPresentation(token: token, presentedTime: 100.042) // 16 ms
        metrics.recordPresentation(token: token, presentedTime: 0)       // unavailable
        metrics.end(token: token, schedulerFrames: 5, schedulerLateFrames: 2,
                    frameTargetFPS: 120, landed: true)

        let category = try XCTUnwrap(metrics.snapshot().categories.first { $0.category == "warm" })
        XCTAssertEqual(category.turns, 1)
        XCTAssertEqual(try XCTUnwrap(category.averageFirstPresentMilliseconds), 10, accuracy: 0.001)
        XCTAssertEqual(category.presentedFrames, 3)
        XCTAssertEqual(try XCTUnwrap(category.averagePresentedIntervalMilliseconds), 16, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(category.maxPresentedIntervalMilliseconds), 16, accuracy: 0.001)
        XCTAssertEqual(category.unavailablePresentedIntervals, 1)
        XCTAssertEqual(category.schedulerFrames, 5)
        XCTAssertEqual(category.schedulerLateFrames, 2)
    }

    func testUnknownTokenNeverCreatesACategory() {
        let metrics = ReaderCurlMetrics.shared
        metrics.end(token: 424_242, schedulerFrames: 3, schedulerLateFrames: 0,
                    frameTargetFPS: 60, landed: true)
        XCTAssertTrue(metrics.snapshot().categories.isEmpty)
    }

    // MARK: - Fixtures

    private func key(_ store: ReaderPagePreparationStore, lead: Int,
                     generation: Int) -> ReaderCurlPageKey {
        ReaderCurlPageKey(renderer: store.renderer, generation: generation, chapter: 7,
                          lead: lead, forward: true, appearance: 3, style: 11,
                          width: 300, height: 400, scale: 1, spreadGap: nil,
                          paper: 1, background: 0)
    }

    private func pair(_ key: ReaderCurlPageKey, _ origin: UIImage,
                      _ destination: UIImage) -> ReaderPageTurnImages {
        ReaderPageTurnImages(key: key, origin: origin, destination: destination,
                             originPage: key.lead + 1, destinationPage: key.lead + 2,
                             cacheHit: false, snapshotMilliseconds: 1, textureMilliseconds: 1)
    }

    private func solidImage(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
    }
}

/// Top-left origin RGBA sampling of a rendered page.
private struct Bitmap {
    let width: Int
    let height: Int
    private let data: [UInt8]

    init?(_ image: UIImage) {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }
        self.width = width
        self.height = height
        self.data = bytes
    }

    func color(x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let px = min(max(x, 0), width - 1)
        // The bitmap rows are top-first, matching the image's own top-left origin.
        let py = min(max(y, 0), height - 1)
        let index = (py * width + px) * 4
        return (data[index], data[index + 1], data[index + 2])
    }

    func contains(in rect: CGRect, where predicate: (UInt8, UInt8, UInt8) -> Bool) -> Bool {
        let minX = max(Int(rect.minX), 0)
        let maxX = min(Int(rect.maxX), width)
        let minY = max(Int(rect.minY), 0)
        let maxY = min(Int(rect.maxY), height)
        guard minX < maxX, minY < maxY else { return false }
        for y in minY..<maxY {
            for x in minX..<maxX {
                let c = color(x: x, y: y)
                if predicate(c.r, c.g, c.b) { return true }
            }
        }
        return false
    }
}
