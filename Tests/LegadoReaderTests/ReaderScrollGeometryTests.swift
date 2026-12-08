import ImageIO
import SwiftUI
import UIKit
import XCTest
@testable import Legado

@MainActor
final class DuoNovelDisplayTests: XCTestCase {
    func testPhysicalDisplayIdentifiesDuoWhenLogicalSizeDoesNotMatch() {
        XCTAssertEqual(DuoNovelDisplay(points: CGSize(width: 860, height: 605),
                                       nativePixels: CGSize(width: 2007, height: 2853)), .inner)
        XCTAssertEqual(DuoNovelDisplay(points: CGSize(width: 420, height: 611),
                                       nativePixels: CGSize(width: 2034, height: 1398)), .cover)
        XCTAssertNil(DuoNovelDisplay(points: CGSize(width: 874, height: 402),
                                     nativePixels: CGSize(width: 1206, height: 2622)))
        XCTAssertEqual(DuoNovelDisplay(points: CGSize(width: 951, height: 669),
                                       nativePixels: CGSize(width: 1398, height: 2034)), .inner)
    }
}

@MainActor
final class ReaderPagingGeometryTests: XCTestCase {
    func testPagesContainWholeLinesAndCoverTheDocumentWithoutGaps() throws {
        for size in [CGSize(width: 430, height: 750), CGSize(width: 844, height: 280)] {
            for fontSize in [28.0, 40.0] {
                let view = UITextView(frame: CGRect(origin: .zero, size: size))
                view.textContainerInset = UIEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 8
                paragraph.paragraphSpacing = 12
                let text = String(repeating: "完整的文字行不能被页脚遮挡，翻页后也不能只剩半行。English words 与表情🙂。\n", count: 40)
                view.attributedText = NSAttributedString(string: text, attributes: [
                    .font: UIFont.systemFont(ofSize: fontSize), .paragraphStyle: paragraph
                ])
                view.layoutIfNeeded()
                let height = size.height - 32
                let pages = ReaderTextPage.layout(in: view, height: height)
                XCTAssertGreaterThan(pages.count, 1)
                var end = 0
                for page in pages {
                    XCTAssertEqual(page.characterRange.location, end)
                    XCTAssertLessThanOrEqual(page.height, height + 0.01)
                    let glyphs = view.layoutManager.glyphRange(forCharacterRange: page.characterRange, actualCharacterRange: nil)
                    view.layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, lineGlyphs, _ in
                        XCTAssertGreaterThanOrEqual(rect.minY, page.offset - 0.01)
                        XCTAssertLessThanOrEqual(rect.maxY, page.offset + page.height + 0.01)
                        XCTAssertEqual(NSIntersectionRange(glyphs, lineGlyphs), lineGlyphs)
                    }
                    end = NSMaxRange(page.characterRange)
                }
                XCTAssertEqual(end, text.utf16.count)
            }
        }
    }

    func testSpreadFitsAWholeLineWhenOnlyItsTrailingGapExtendsPastThePage() throws {
        let view = UITextView(frame: CGRect(x: 0, y: 0, width: 250, height: 300))
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 24
        let text = String(repeating: "完整正文换行后仍可读。", count: 40)
        view.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 28), .paragraphStyle: style
        ])
        let manager = view.layoutManager
        manager.ensureLayout(for: view.textContainer)
        var lines: [(frame: CGRect, glyphs: NSRange)] = []
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) {
            frame, _, _, glyphs, _ in lines.append((frame, glyphs))
        }
        let third = try XCTUnwrap(lines.dropFirst(2).first)
        let height = third.frame.maxY - style.lineSpacing / 2
        let firstPage = try XCTUnwrap(ReaderTextPage.layout(in: view, height: height,
                                                           fitsTrailingLineSpacing: true).first)
        let thirdCharacters = manager.characterRange(forGlyphRange: third.glyphs, actualGlyphRange: nil)
        XCTAssertEqual(NSMaxRange(firstPage.characterRange), NSMaxRange(thirdCharacters))
        XCTAssertLessThanOrEqual(firstPage.height, height)
    }

    func testTurningPagesKeepsMarginsAndReadingRangesInSync() async throws {
        let text = String(repeating: "完整的文字行不能被页脚遮挡，翻页后也不能只剩半行。English words 与表情🙂。\n", count: 35)
        var ranges: [NSRange] = []
        var currentPage = 1
        var totalPages = 1
        let reader = pagedReader(text: text, title: "第一章 分页边界",
                                 ranges: Binding(get: { ranges }, set: { ranges = $0 }),
                                 currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                                 totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 100_000_000)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        XCTAssertGreaterThan(pages.count, 2)
        XCTAssertEqual(totalPages, pages.count)
        XCTAssertEqual(ranges.first?.location, 0)
        XCTAssertEqual(ranges.last.map(NSMaxRange), text.utf16.count)
        for index in pages.indices {
            coordinator.updateInteractionMode(on: view, isScrollMode: false)
            coordinator.updateLoadingFooter(in: view, visible: false)
            coordinator.reportPage(in: view)
            XCTAssertFalse(view.isPagingEnabled)
            XCTAssertLessThanOrEqual(pages.last!.offset, view.contentSize.height - view.bounds.height + view.contentInset.bottom + 0.5)
            XCTAssertEqual(view.contentOffset.y, pages[index].offset, accuracy: 0.5)
            XCTAssertEqual(currentPage, index + 1)
            let mask = try XCTUnwrap((view.layer.mask as? CAShapeLayer)?.path?.boundingBoxOfPath)
            XCTAssertEqual(mask.minY - view.contentOffset.y, 16, accuracy: 0.5)
            XCTAssertLessThanOrEqual(mask.maxY - view.contentOffset.y, view.bounds.height - 16 + 0.5)
            if index + 1 < pages.count {
                XCTAssertEqual(NSMaxRange(ranges[index]), ranges[index + 1].location)
                coordinator.turnPage(1)
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        coordinator.turnPage(-1)
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(currentPage, pages.count - 1)
        XCTAssertEqual(view.contentOffset.y, pages[pages.count - 2].offset, accuracy: 0.5)
    }

    func testViewportRoundTripKeepsPagedReadingPosition() async throws {
        let text = (1...80).map { "第\($0)段，调整窗口宽度后仍应读到这一段。English words 与表情🙂。" }.joined(separator: "\n")
        var position = 0
        var ranges: [NSRange] = []
        var page = 1
        var pageChanges = 0
        let reader = pagedReader(text: text, title: "第一章", ranges: Binding(get: { ranges }, set: { ranges = $0 }),
                                 currentPage: Binding(get: { page }, set: { page = $0 }),
                                 position: Binding(get: { position }, set: { position = $0 }),
                                 onPageChanged: { pageChanges += 1 })
        let host = UIHostingController(rootView: reader)
        let container = UIViewController()
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func resize(to size: CGSize) async throws {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 60_000_000)
        }

        let original = CGSize(width: 370, height: 690)
        try await resize(to: original)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        let originalViewport = view.bounds.size
        coordinator.turnPage(1)
        coordinator.turnPage(1)
        try await Task.sleep(nanoseconds: 60_000_000)
        let anchor = position
        let originalOffset = view.contentOffset.y
        let originalPage = page
        let userPageChanges = pageChanges
        XCTAssertGreaterThan(anchor, 0)
        XCTAssertEqual(originalPage, 3)
        XCTAssertEqual(userPageChanges, 2)

        for size in [CGSize(width: 280, height: 430), CGSize(width: 310, height: 510), original] {
            try await resize(to: size)
            XCTAssertEqual(view.bounds.width, originalViewport.width + size.width - original.width)
            XCTAssertEqual(view.bounds.height, originalViewport.height + size.height - original.height)
            let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
            let visibleIndex = try XCTUnwrap(pages.firstIndex { abs($0.offset - view.contentOffset.y) < 0.5 })
            XCTAssertEqual(page, visibleIndex + 1)
            let visibleRange = try XCTUnwrap(ranges.indices.contains(visibleIndex) ? ranges[visibleIndex] : nil)
            XCTAssertTrue(NSLocationInRange(anchor, visibleRange))
            XCTAssertEqual(position, anchor)
            XCTAssertEqual(pageChanges, userPageChanges)
        }
        XCTAssertEqual(page, originalPage)
        XCTAssertEqual(view.contentOffset.y, originalOffset, accuracy: 0.5)
        coordinator.turnPage(1)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertGreaterThan(position, anchor)
        XCTAssertEqual(pageChanges, userPageChanges + 1)
    }

    func testCoverTurnKeepsNewChapterHeadingVisibleDuringReflow() async throws {
        let text = String(repeating: "这是一段用来测试覆盖翻页的正文。\n", count: 100)
        let first = pagedReader(text: text, title: "第一章 雨夜", animation: 0)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: first)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await Task.yield()
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        let last = try XCTUnwrap(pages.last)
        XCTAssertGreaterThan(last.offset, 0)
        view.setContentOffset(CGPoint(x: 0, y: last.offset), animated: false)

        var next = pagedReader(text: text, title: "第二章 灯塔", animation: 0)
        host.rootView = next
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertTrue(view.text.hasPrefix(next.title))
        // A second layout can arrive in the same run loop as the chapter change.
        next.fontRevision += 1
        host.rootView = next
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 0.5)
        let glyphs = view.layoutManager.glyphRange(forCharacterRange: NSRange(location: 0, length: next.title.utf16.count),
                                                   actualCharacterRange: nil)
        let heading = view.layoutManager.boundingRect(forGlyphRange: glyphs, in: view.textContainer)
            .offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top)
        let mask = try XCTUnwrap((view.layer.mask as? CAShapeLayer)?.path?.boundingBoxOfPath)
        XCTAssertTrue(mask.intersection(view.bounds).contains(heading))
    }

    func testCoverTurnIntoIllustratedChapterKeepsPagesAndReadingPositionWhenImageLoads() async throws {
        let prose = String(repeating: "雨停以后，沿着码头走到灯塔。🌊\n", count: 24)
        let address = "https://illustration.example/lighthouse.png"
        let markup = "<img src=\"\(address)\">"
        let text = prose + markup + "\n" + prose
        let sourceRange = (text as NSString).range(of: markup)
        let loading = AsyncStream<Void>.makeStream()
        defer { loading.continuation.finish() }
        var page = 1, total = 1, position = 0
        var ranges: [NSRange] = []
        var advance = {}
        let first = pagedReader(text: prose, title: "第一章 雨夜", animation: 0, onReachedEnd: { _ in advance() })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let host = UIHostingController(rootView: first)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await Task.yield()
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        var illustrated = pagedReader(text: text, title: "第二章 灯塔", animation: 0, chapterGeneration: 1,
                                      ranges: Binding(get: { ranges }, set: { ranges = $0 }),
                                      currentPage: Binding(get: { page }, set: { page = $0 }),
                                      totalPages: Binding(get: { total }, set: { total = $0 }),
                                      position: Binding(get: { position }, set: { position = $0 }))
        illustrated.chapterTurnDirection = 1
        illustrated.illustrations = [ReaderIllustration(range: sourceRange, address: address)]
        illustrated.loadIllustration = { url in
            XCTAssertEqual(url, address)
            for await _ in loading.stream { break }
            return UIGraphicsImageRenderer(size: CGSize(width: 80, height: 160)).image {
                UIColor.red.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: 80, height: 160))
            }
        }
        advance = { [weak host] in
            guard let host else { return }
            host.rootView = illustrated
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }
        let firstLast = try XCTUnwrap(ReaderTextPage.layout(in: view, height: view.bounds.height - 32).last)
        view.setContentOffset(CGPoint(x: 0, y: firstLast.offset), animated: false)
        coordinator.turnPage(1)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertTrue(view.text.hasPrefix(illustrated.title))
        XCTAssertNil(view.layer.animation(forKey: "reader-cover"))
        XCTAssertEqual(page, 1)
        XCTAssertFalse(view.panGestureRecognizer.isEnabled)
        let attachmentRange = (view.text as NSString).range(of: "\u{FFFC}")
        XCTAssertEqual(attachmentRange.length, 1)
        let imagePageIndex = try XCTUnwrap(ranges.firstIndex { NSLocationInRange(sourceRange.location, $0) })
        XCTAssertGreaterThan(imagePageIndex, 0)
        XCTAssertTrue(NSLocationInRange(NSMaxRange(sourceRange) - 1, ranges[imagePageIndex]))
        XCTAssertGreaterThan(total, imagePageIndex + 1)
        for nextPage in 2...(imagePageIndex + 1) {
            coordinator.turnPage(1)
            try await Task.sleep(nanoseconds: 350_000_000)
            XCTAssertEqual(page, nextPage)
        }
        XCTAssertEqual(position, ranges[imagePageIndex].location)
        let before = (page, total, position, view.contentOffset, ranges)
        loading.continuation.yield()
        loading.continuation.finish()
        let glyph = view.layoutManager.glyphRange(forCharacterRange: attachmentRange, actualCharacterRange: nil)
        let imageRect = view.layoutManager.boundingRect(forGlyphRange: glyph, in: view.textContainer)
            .offsetBy(dx: view.textContainerInset.left, dy: view.textContainerInset.top - view.contentOffset.y)
        let viewport = CGRect(origin: .zero, size: view.bounds.size)
        XCTAssertTrue(viewport.contains(imageRect), "Illustration bounds \(imageRect) at offset \(view.contentOffset)")
        let screenshot = try await captureIllustration(in: view, at: imageRect, viewport: viewport)
        let attachedScreenshot = XCTAttachment(image: screenshot)
        attachedScreenshot.lifetime = .keepAlways
        add(attachedScreenshot)
        XCTAssertEqual(page, before.0)
        XCTAssertEqual(total, before.1)
        XCTAssertEqual(position, before.2)
        XCTAssertEqual(view.contentOffset, before.3)
        XCTAssertEqual(ranges, before.4)
        coordinator.turnPage(1)
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(page, imagePageIndex + 2)
        XCTAssertGreaterThanOrEqual(position, NSMaxRange(sourceRange))
    }

    private func captureIllustration(in view: UITextView, at rect: CGRect, viewport: CGRect) async throws -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: viewport.size, format: format)
        let pixel = CGRect(x: floor(rect.midX), y: floor(rect.midY), width: 1, height: 1)
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 20_000_000)
            let screenshot = renderer.image { _ in view.drawHierarchy(in: viewport, afterScreenUpdates: true) }
            guard let sample = screenshot.cgImage?.cropping(to: pixel) else { continue }
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes { bytes in
                CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.draw(sample, in: CGRect(origin: .zero, size: pixel.size))
            }
            if rgba[0] > 220, rgba[1] < 40, rgba[2] < 40 { return screenshot }
        }
        return try XCTUnwrap(nil as UIImage?, "Illustration did not appear in the visible page")
    }

    func testSpreadDoesNotExposeNextPageInShorterLeftColumn() async throws {
        let paragraph = "风拂过湖面。\n"
        let markup = "<img src=\"https://illustration.example/lake.png\">"
        let text = String(repeating: paragraph, count: 8) + markup + "\n" + String(repeating: paragraph, count: 20)
        var reader = pagedReader(text: text, title: "", animation: 0, spreadGap: 24)
        reader.illustrations = [ReaderIllustration(range: (text as NSString).range(of: markup),
                                                   address: "https://illustration.example/lake.png")]
        reader.loadIllustration = { _ in
            UIGraphicsImageRenderer(size: CGSize(width: 60, height: 60)).image {
                UIColor.red.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
            }
        }
        let host = UIHostingController(rootView: reader.frame(width: 844, height: 580))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 844, height: 619))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await Task.yield()
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }

        let inset = view.textContainerInset
        let viewportHeight = view.bounds.height - inset.top - inset.bottom
        let pages = ReaderTextPage.layout(in: view, height: viewportHeight, fitsTrailingLineSpacing: true)
        let left = try XCTUnwrap(pages.first)
        let right = try XCTUnwrap(pages.dropFirst().first)
        let attachment = (view.text as NSString).range(of: "\u{FFFC}")
        XCTAssertTrue(NSLocationInRange(attachment.location, right.characterRange))
        let glyph = view.layoutManager.glyphRange(forCharacterRange: attachment, actualCharacterRange: nil)
        let rect = view.layoutManager.boundingRect(forGlyphRange: glyph, in: view.textContainer)
        let columnWidth = (view.bounds.width - 24) / 2
        let leftBottom = inset.top + left.height
        let nextInk = CGPoint(x: inset.left + rect.midX, y: rect.minY + inset.top + 8)
        XCTAssertGreaterThan(nextInk.y, leftBottom)
        XCTAssertLessThan(nextInk.y, inset.top + min(right.height, viewportHeight))
        let mask = try XCTUnwrap((view.layer.mask as? CAShapeLayer)?.path)
        XCTAssertTrue(mask.contains(CGPoint(x: nextInk.x, y: leftBottom - 1)))
        XCTAssertFalse(mask.contains(nextInk), "The left page reveals its neighbor below the last line")

        let visibleImage = rect.offsetBy(dx: columnWidth + 24 + inset.left, dy: inset.top - right.offset)
        let screenshot = try await captureIllustration(in: view, at: visibleImage, viewport: view.bounds)
        let attachmentScreenshot = XCTAttachment(image: screenshot)
        attachmentScreenshot.lifetime = .keepAlways
        add(attachmentScreenshot)
    }

    func testSpreadPairsAdjacentPagesAndTurnsBySpreads() async throws {
        let text = String(repeating: "完整的文字行不能被页脚遮挡，翻页后也不能只剩半行。English words 与表情🙂。\n", count: 60)
        var ranges: [NSRange] = []
        var currentPage = 1
        var totalPages = 1
        var position = 0
        let reader = pagedReader(text: text, title: "第一章 分栏", spreadGap: 24,
                                 spreadSecondIdentifier: "reader.spread.trailing",
                                 ranges: Binding(get: { ranges }, set: { ranges = $0 }),
                                 currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                                 totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }),
                                 position: Binding(get: { position }, set: { position = $0 }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 150_000_000)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }

        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32, fitsTrailingLineSpacing: true)
        XCTAssertGreaterThan(pages.count, 5)
        XCTAssertEqual(totalPages, pages.count)
        XCTAssertEqual(currentPage, 1)

        // Each column is half the viewport minus the gap, and the text wraps
        // inside that column so both halves hold a whole page.
        let gap: CGFloat = 24
        let pageWidth = (view.bounds.width - gap) / 2
        XCTAssertEqual(view.textContainer.size.width, pageWidth - 36, accuracy: 0.5)
        XCTAssertFalse(view.textContainer.widthTracksTextView)

        let trailing = try XCTUnwrap(spreadPageView(in: view))
        XCTAssertEqual(trailing.accessibilityIdentifier, "reader.spread.trailing")
        XCTAssertFalse(trailing.isHidden)
        XCTAssertEqual(trailing.frame.minX, pageWidth + gap, accuracy: 0.5)
        XCTAssertEqual(trailing.frame.width, pageWidth, accuracy: 0.5)
        XCTAssertEqual(trailing.frame.minY, pages[0].offset, accuracy: 0.5)
        // Page ranges are rendered-text coordinates (they include the title
        // prefix); the accessibility value must still be page 1's body text.
        let prefix = coordinator.renderedPrefixLength
        let pageOneStart = max(pages[1].characterRange.location - prefix, 0)
        let pageOneEnd = max(NSMaxRange(pages[1].characterRange) - prefix, 0)
        XCTAssertGreaterThan(pageOneEnd, pageOneStart)
        XCTAssertEqual(trailing.accessibilityValue,
                       rangeText(text, NSRange(location: pageOneStart, length: pageOneEnd - pageOneStart)))

        // Page ranges stay one per physical page so bookmarks and read-aloud
        // keep addressing them by page number.
        XCTAssertEqual(ranges.count, pages.count)
        XCTAssertEqual(ranges.first?.location, 0)
        for index in pages.indices.dropLast() {
            XCTAssertEqual(NSMaxRange(ranges[index]), ranges[index + 1].location)
        }

        coordinator.turnPage(1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(currentPage, 3)
        XCTAssertEqual(position, pages[2].characterRange.location - coordinator.renderedPrefixLength)
        XCTAssertEqual(view.contentOffset.y, pages[2].offset, accuracy: 0.5)
        XCTAssertEqual(trailing.frame.minY, pages[2].offset, accuracy: 0.5)
        coordinator.turnPage(1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(currentPage, 5)
        coordinator.turnPage(-1)
        coordinator.turnPage(-1)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(currentPage, 1)
        XCTAssertEqual(view.contentOffset.y, pages[0].offset, accuracy: 0.5)
    }

    func testUnpairedLastPageBlanksRightColumnAndReachingEndFiresOnce() async throws {
        let text = String(repeating: "完整的文字行不能被页脚遮挡，翻页后也不能只剩半行。English words 与表情🙂。\n", count: 24)
        var currentPage = 1
        var totalPages = 1
        var endCalls = 0
        let reader = pagedReader(text: text, title: "第一章 末页", spreadGap: 24,
                                 currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                                 totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }),
                                 onReachedEnd: { _ in endCalls += 1 })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 150_000_000)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }

        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32, fitsTrailingLineSpacing: true)
        XCTAssertGreaterThan(pages.count, 2)
        XCTAssertEqual(totalPages, pages.count)
        let lastLeading = pages.count - 1 - (pages.count - 1) % 2
        var turns = 0
        while view.contentOffset.y < pages[lastLeading].offset - 0.5, turns < 100 {
            coordinator.turnPage(1)
            try await Task.sleep(nanoseconds: 10_000_000)
            turns += 1
        }
        XCTAssertEqual(currentPage, lastLeading + 1)
        XCTAssertEqual(endCalls, 0)
        let settled = view.contentOffset.y

        // An odd physical page count leaves the right column empty on the last
        // spread instead of pulling the next chapter into view.
        let trailing = try XCTUnwrap(spreadPageView(in: view))
        XCTAssertEqual(trailing.isHidden, pages.count % 2 == 1)

        coordinator.turnPage(1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(endCalls, 1)
        XCTAssertEqual(view.contentOffset.y, settled, accuracy: 0.5)
        XCTAssertEqual(currentPage, lastLeading + 1)

        coordinator.turnPage(-1)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(currentPage, max(lastLeading - 1, 1))
        XCTAssertEqual(view.contentOffset.y, pages[lastLeading - 2 < 0 ? 0 : lastLeading - 2].offset, accuracy: 0.5)
    }

    func testJumpIntoVisibleRightPageKeepsAnchorAcrossReflow() async throws {
        let text = String(repeating: "完整的文字行不能被页脚遮挡，翻页后也不能只剩半行。English words 与表情🙂。\n", count: 60)
        var currentPage = 1
        var totalPages = 1
        var reader = pagedReader(text: text, title: "第一章 跳转", spreadGap: 24,
                                 currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                                 totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }))
        let host = UIHostingController(rootView: reader)
        let container = UIViewController()
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func resize(to size: CGSize) async throws {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 80_000_000)
        }

        let original = CGSize(width: 430, height: 850)
        try await resize(to: original)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32, fitsTrailingLineSpacing: true)
        XCTAssertGreaterThan(pages.count, 4)
        XCTAssertEqual(currentPage, 1)

        // Jumping to a character that the visible right column already shows
        // must not flip the spread, but the anchor has to follow the request.
        let target = pages[1].characterRange.location - coordinator.renderedPrefixLength
        coordinator.scroll(to: target, in: view)
        coordinator.restorePendingPage(in: view)
        XCTAssertEqual(view.contentOffset.y, pages[0].offset, accuracy: 0.5)
        XCTAssertEqual(currentPage, 1)

        try await resize(to: CGSize(width: 300, height: 700))
        let repaged = ReaderTextPage.layout(in: view, height: view.bounds.height - 32, fitsTrailingLineSpacing: true)
        let rendered = target + coordinator.renderedPrefixLength
        let resolved = try XCTUnwrap(repaged.firstIndex { NSLocationInRange(rendered, $0.characterRange) })
        let leading = resolved - resolved % 2
        XCTAssertEqual(view.contentOffset.y, repaged[leading].offset, accuracy: 0.5)
        XCTAssertEqual(currentPage, leading + 1)
        XCTAssertTrue(NSLocationInRange(rendered, repaged[leading].characterRange)
            || NSLocationInRange(rendered, repaged[min(leading + 1, repaged.count - 1)].characterRange))

        reader.spreadGap = nil
        host.rootView = reader
        try await resize(to: original)
        let singlePages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        let singleIndex = try XCTUnwrap(singlePages.firstIndex { NSLocationInRange(rendered, $0.characterRange) })
        XCTAssertEqual(currentPage, singleIndex + 1)
        XCTAssertEqual(view.contentOffset.y, singlePages[singleIndex].offset, accuracy: 0.5)

        reader.spreadGap = 24
        host.rootView = reader
        try await resize(to: original)
        XCTAssertEqual(currentPage, 1)
        XCTAssertEqual(view.contentOffset.y, pages[0].offset, accuracy: 0.5)
    }

    private func rangeText(_ text: String, _ range: NSRange) -> String? {
        let start = min(range.location, text.utf16.count)
        let length = max(min(range.length, text.utf16.count - start), 0)
        return Range(NSRange(location: start, length: length), in: text).map { String(text[$0]) }
    }

    private func spreadPageView(in view: UIView) -> UIView? {
        if let identifier = view.accessibilityIdentifier, identifier.hasPrefix("reader."),
           identifier.contains("spread") {
            return view
        }
        return view.subviews.lazy.compactMap(spreadPageView).first
    }

    private func findTextView(_ view: UIView) -> UITextView? {
        (view as? UITextView) ?? view.subviews.lazy.compactMap(findTextView).first
    }

    func testBackwardChapterFlipLandsOnPreviousChapterLastPage() async throws {
        let previousChapter = (1...60).map { "第\($0)段，回退到上一章应当停在最后一页，不是第一页。" }.joined(separator: "\n")
        let currentChapter = (1...140).map { "第\($0)段，新一章刚打开时停在第一页。" }.joined(separator: "\n")
        var currentPage = 1
        var totalPages = 1
        var position = 0
        let opening = pagedReader(text: currentChapter, title: "第二章 灯塔", animation: 0,
                                  currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                                  totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }),
                                  position: Binding(get: { position }, set: { position = $0 }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: opening)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        XCTAssertEqual(currentPage, 1)

        // The previous chapter is still loading when the flip happens, so the
        // reader asks for the end-of-chapter sentinel.
        var flip = pagedReader(text: previousChapter, title: "第一章 雨夜", animation: 0,
                               requestedPosition: Int.max, chapterGeneration: 1,
                               currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                               totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }),
                               position: Binding(get: { position }, set: { position = $0 }))
        host.rootView = flip
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)

        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32)
        let last = try XCTUnwrap(pages.last)
        XCTAssertGreaterThan(pages.count, 1)
        XCTAssertEqual(currentPage, pages.count)
        XCTAssertEqual(view.contentOffset.y, last.offset, accuracy: 0.5)

        // A style-only recomposition must keep the last page instead of
        // falling back to the chapter's first page.
        flip.fontRevision += 1
        host.rootView = flip
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(currentPage, pages.count)
        XCTAssertEqual(view.contentOffset.y, last.offset, accuracy: 0.5)
    }

    func testBackwardChapterFlipLandsOnPreviousChapterLastSpread() async throws {
        let previousChapter = (1...60).map { "第\($0)段，双栏回退到上一章应当停在最后一屏。" }.joined(separator: "\n")
        let currentChapter = (1...140).map { "第\($0)段，新一章刚打开时停在第一屏。" }.joined(separator: "\n")
        var currentPage = 1
        var totalPages = 1
        var position = 0
        var ranges: [NSRange] = []
        let binding = Binding(get: { ranges }, set: { ranges = $0 })
        let opening = pagedReader(text: currentChapter, title: "第二章 灯塔", animation: 0,
                                  spreadGap: 24, spreadSecondIdentifier: "reader.spread.trailing",
                                  ranges: binding,
                                  currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                                  totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }),
                                  position: Binding(get: { position }, set: { position = $0 }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 430, height: 850))
        let host = UIHostingController(rootView: opening)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 150_000_000)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        XCTAssertEqual(currentPage, 1)

        let flip = pagedReader(text: previousChapter, title: "第一章 雨夜", animation: 0,
                               requestedPosition: Int.max, chapterGeneration: 1,
                               spreadGap: 24, spreadSecondIdentifier: "reader.spread.trailing",
                               ranges: binding,
                               currentPage: Binding(get: { currentPage }, set: { currentPage = $0 }),
                               totalPages: Binding(get: { totalPages }, set: { totalPages = $0 }),
                               position: Binding(get: { position }, set: { position = $0 }))
        host.rootView = flip
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 150_000_000)

        let pages = ReaderTextPage.layout(in: view, height: view.bounds.height - 32, fitsTrailingLineSpacing: true)
        let lastIndex = pages.count - 1
        let expectedLeading = lastIndex - lastIndex % 2
        XCTAssertGreaterThan(pages.count, 2)
        XCTAssertEqual(totalPages, pages.count)
        XCTAssertEqual(currentPage, expectedLeading + 1)
        XCTAssertEqual(view.contentOffset.y, pages[expectedLeading].offset, accuracy: 0.5)
    }

    func testPageTurnIncludesTheRunningHeadAndFolio() async throws {
        let surface = ReaderPageTurnSurface()
        var reader = pagedReader(text: String(repeating: "完整书页的标题和页码与正文一起移动。\n", count: 160),
                                 title: "第一章", animation: 1)
        reader.pageTurnSurface = surface
        let page = ReaderPageTurnContainer(surface: surface) {
            VStack(spacing: 0) {
                Text("固定布局的页眉").accessibilityIdentifier("page.heading")
                reader
                Text("1/10").accessibilityIdentifier("page.folio")
            }
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: page)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        let view = try XCTUnwrap(findTextView(host.view))
        let coordinator = try XCTUnwrap(view.delegate as? ReaderTextView.Coordinator)
        defer { coordinator.invalidate() }
        let wholePage = try XCTUnwrap(surface.view)
        XCTAssertTrue(view.isDescendant(of: wholePage))
        XCTAssertGreaterThan(wholePage.bounds.height, view.bounds.height)
        XCTAssertEqual(coordinator.parent.pageAnimation, 1)
        XCTAssertTrue(coordinator.parent.pageTurnSurface?.view === wholePage)
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 0.5)
        coordinator.turnPage(1)
        XCTAssertGreaterThan(view.contentOffset.y, 0)
        // Core Animation stores CATransition under its reserved "transition"
        // key, regardless of the caller's supplied key.
        let transition = try XCTUnwrap(wholePage.layer.animation(forKey: kCATransition) as? CATransition)
        XCTAssertEqual(transition.type, .push)
        XCTAssertEqual(transition.subtype, .fromRight)
        XCTAssertNil(view.layer.animation(forKey: kCATransition))
        try await Task.sleep(nanoseconds: 350_000_000)
    }

    func testSpreadScreenCentreAlwaysOpensMenuWithoutChangingCustomOuterZones() {
        let size = CGSize(width: 951, height: 619)
        let actions = [3, 4, 5, 2, -1, 1, 6, 7, 8]
        func action(_ x: CGFloat, _ y: CGFloat, gap: CGFloat? = 44) -> Int {
            ReaderTextView.Coordinator.tapAction(at: CGPoint(x: x, y: y), viewport: size,
                                                 spreadGap: gap, clickActions: actions)
        }
        // In a spread the fold used to be mapped to the left page's next-page
        // zone. Its entire centre cell, and both per-page centres, open menus.
        for x in [size.width / 3 + 1, size.width / 2, size.width * 2 / 3 - 1,
                  size.width / 4, size.width * 3 / 4] {
            XCTAssertEqual(action(x, size.height / 2), 0)
        }
        XCTAssertEqual(action(20, size.height / 2), 2)
        XCTAssertEqual(action(size.width - 20, size.height / 2), 1)
        XCTAssertEqual(action(20, 20), 3)
        XCTAssertEqual(action(size.width - 20, 20), 5)
        XCTAssertEqual(action(size.width / 2, size.height / 2, gap: nil), 0)
    }

    private func pagedReader(text: String, title: String, animation: Int = 4,
                             requestedPosition: Int = 0, chapterGeneration: Int = 0,
                             spreadGap: CGFloat? = nil,
                             spreadSecondIdentifier: String? = nil,
                             ranges: Binding<[NSRange]> = .constant([]),
                             currentPage: Binding<Int> = .constant(1),
                             totalPages: Binding<Int> = .constant(1),
                             position: Binding<Int> = .constant(0),
                             onReachedEnd: @escaping (Int) -> Void = { _ in },
                             onPageChanged: @escaping () -> Void = {}) -> ReaderTextView {
        ReaderTextView(
            text: text, title: title, previousTitle: nil, previousText: "", isPreviousReady: false,
            continuationTitle: nil, continuationText: "", isContinuationReady: false, isVolume: false,
            fontSize: 32, fontPath: "", letterSpacing: 0, lineSpacing: 8, paragraphSpacing: 12,
            paragraphIndent: "　　", paddingLeft: 18, paddingRight: 18, paddingTop: 16, paddingBottom: 16,
            headerInset: 0, footerInset: 0, fontWeight: 0, titleMode: 0, titleSize: 4,
            titleTopSpacing: 16, titleBottomSpacing: 24, underlineMode: 0, isSelectable: false,
            fullJustify: true, pageAnimation: animation, isEInkMode: false, clickActions: Array(repeating: 0, count: 9),
            backgroundColor: .white, foregroundColor: .black, requestedPosition: requestedPosition, jumpPosition: nil,
            renderRevision: 0, readerPosition: position, pageRanges: ranges,
            currentPage: currentPage,
            totalPages: totalPages, isAutoReading: false,
            isAutoReadPaused: false, isLoadingNextChapter: false, secondsPerScreen: 10,
            onReachedEnd: onReachedEnd, onReachedStart: { _ in }, onEnteredPrevious: { _ in },
            onEnteredContinuation: { _ in }, onDeferredRender: {}, onCancelNextLoading: {},
            onPageChanged: onPageChanged, onTapAction: { _ in }, chapterGeneration: chapterGeneration,
            spreadGap: spreadGap, spreadSecondIdentifier: spreadSecondIdentifier)
    }
}

@MainActor
final class ReaderPanelLayoutTests: XCTestCase {
    func testTabletopSeparatesReadingAndProgressAcrossTheHinge() async throws {
        guard #available(iOS 27.1, *) else { throw XCTSkip("Reserved regions require iOS 27.1") }
        let division = CGRect(x: 0, y: 290, width: 400, height: 20)
        let occlusion = CGRect(x: 380, y: 310, width: 20, height: 290)
        let reading = UIView()
        let progress = UIView()
        let layout = ReaderPanelLayout(division: division, occlusions: [occlusion]) {
            PanelProbe(view: reading)
            PanelProbe(view: progress).frame(height: 60)
        }
        .frame(width: 400, height: 600)
        let host = UIHostingController(rootView: layout)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 720))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await Task.yield()

        let readingFrame = reading.convert(reading.bounds, to: host.view)
        let progressFrame = progress.convert(progress.bounds, to: host.view)
        XCTAssertEqual(readingFrame.width, 400, accuracy: 0.5)
        XCTAssertEqual(readingFrame.height, division.minY, accuracy: 0.5)
        XCTAssertEqual(progressFrame.minX, readingFrame.minX, accuracy: 0.5)
        XCTAssertEqual(progressFrame.minY - readingFrame.minY, 540, accuracy: 0.5)
        XCTAssertEqual(progressFrame.width, occlusion.minX, accuracy: 0.5)
        XCTAssertEqual(progressFrame.height, 60, accuracy: 0.5)
    }

    private struct PanelProbe: UIViewRepresentable {
        let view: UIView

        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ uiView: UIView, context: Context) {}
    }
}

private final class BackgroundPhotoProvider: NSItemProvider, @unchecked Sendable {
    let photoData: Data?
    let photoError: (any Error)?

    init(data: Data?, error: (any Error)? = nil) {
        photoData = data
        photoError = error
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var registeredTypeIdentifiers: [String] { ["public.png"] }

    override func loadDataRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void
    ) -> Progress {
        DispatchQueue.global(qos: .userInitiated).async { [photoData, photoError] in
            dispatchPrecondition(condition: .notOnQueue(.main))
            completionHandler(photoData, photoError)
        }
        return Progress(totalUnitCount: 1)
    }
}

@MainActor
final class ReadingPhotoPickerTests: XCTestCase {
    func testPhotoDataReturnedOnBackgroundQueueReachesMainActor() async throws {
        let expected = Data("photo-provider-data".utf8)
        let provider = BackgroundPhotoProvider(data: expected)
        let received = expectation(description: "Photo data delivered on main actor")
        let coordinator = ReadingPhotoPickerController.Coordinator { result in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(try? result?.get(), expected)
            received.fulfill()
        }

        coordinator.loadImage(from: provider)
        await fulfillment(of: [received], timeout: 5)
        withExtendedLifetime(coordinator) {}
    }

    func testPhotoProviderFailureOnBackgroundQueueReachesMainActor() async throws {
        let errors: [(any Error)?] = [CocoaError(.fileReadNoPermission), nil]
        for error in errors {
            let provider = BackgroundPhotoProvider(data: nil, error: error)
            let received = expectation(description: "Photo error delivered on main actor")
            let coordinator = ReadingPhotoPickerController.Coordinator { result in
                XCTAssertTrue(Thread.isMainThread)
                guard case .failure(let failure)? = result else {
                    XCTFail("Expected an import error")
                    received.fulfill()
                    return
                }
                XCTAssertEqual((failure as NSError).domain, NSCocoaErrorDomain)
                XCTAssertEqual((failure as NSError).code, (error as NSError?)?.code ?? NSFileReadCorruptFileError)
                received.fulfill()
            }

            coordinator.loadImage(from: provider)
            await fulfillment(of: [received], timeout: 5)
            withExtendedLifetime(coordinator) {}
        }
    }
}

@MainActor
final class ReaderBackgroundStoreTests: XCTestCase {
    func testLargeBackgroundIsDownsampledOnImportAndLegacyReload() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("background.jpg")
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 4096, height: 3072), format: format).jpegData(withCompressionQuality: 0.9) { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4096, height: 3072))
        }

        for _ in 0..<3 {
            let imported = try ReaderBackgroundStore.save(data, to: target)
            XCTAssertEqual(imported.size.width, CGFloat(ReaderBackgroundStore.maximumPixelSize))
            XCTAssertEqual(imported.size.height / imported.size.width, 0.75, accuracy: 0.001)
            let restored = try XCTUnwrap(ReaderBackgroundStore.load(from: target))
            XCTAssertEqual(restored.size, imported.size)
        }
        try data.write(to: target)
        let legacy = try XCTUnwrap(ReaderBackgroundStore.load(from: target))
        XCTAssertEqual(legacy.size.width, CGFloat(ReaderBackgroundStore.maximumPixelSize))
    }

    func testCorruptReplacementPreservesExistingBackground() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("background.jpg")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        _ = try ReaderBackgroundStore.save(try XCTUnwrap(image.pngData()), to: target)
        let saved = try Data(contentsOf: target)

        XCTAssertThrowsError(try ReaderBackgroundStore.save(Data("not an image".utf8), to: target))
        XCTAssertEqual(try Data(contentsOf: target), saved)
        XCTAssertNotNil(ReaderBackgroundStore.load(from: target))
    }

    func testBackgroundPreservesPhotoOrientation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 60)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 60))
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let saved = try ReaderBackgroundStore.save(data as Data, to: directory.appendingPathComponent("background.jpg"))
        XCTAssertEqual(saved.imageOrientation, .up)
        XCTAssertEqual(saved.size.height / saved.size.width, 2, accuracy: 0.001)
    }
}

@MainActor
final class ReaderBookmarkPersistenceTests: XCTestCase {
    func testBookmarkSurvivesNewActivityAndReaderInstances() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = FileReadingActivityRepository(
            bookmarksURL: directory.appendingPathComponent("bookmarks.json"),
            recordsURL: directory.appendingPathComponent("records.json")
        )
        let book = Book(bookUrl: "demo://saved-bookmark", name: "书", author: "作者")
        let chapters = [BookChapter(url: "demo://chapter", title: "第一章", bookUrl: book.bookUrl, index: 0)]
        let original = ReadingActivityModel(repository: repository, deviceID: "test")
        await original.load()
        await original.addBookmark(book: book, chapter: chapters[0], position: 40, content: String(repeating: "正文", count: 100))
        XCTAssertNil(original.errorMessage)

        let restored = ReadingActivityModel(repository: repository, deviceID: "test")
        await restored.load()
        let reader = ReaderViewModel(demoBook: book, chapters: chapters, initialIndex: 0, content: "正文")
        XCTAssertEqual(reader.bookmarks(at: 40, in: restored.bookmarks).count, 1)
        XCTAssertTrue(reader.bookmarks(at: 80, in: restored.bookmarks).isEmpty)
        await restored.removeBookmark(try XCTUnwrap(restored.bookmarks.first))
        XCTAssertTrue(reader.bookmarks(at: 40, in: restored.bookmarks).isEmpty)
    }
}

@MainActor
final class ReaderScrollGeometryTests: XCTestCase {
    func testChapterCommentButtonAddsSpaceOnlyAfterTheLastTextBlock() throws {
        var text = chapter(3)
        let plain = ReaderScrollChapterLayout(chapter: text, configuration: configuration(), width: 390)
        text.hasComments = true
        let withComments = ReaderScrollChapterLayout(chapter: text, configuration: configuration(), width: 390)
        XCTAssertGreaterThan(plain.blocks.count, 1)
        XCTAssertEqual(plain.blocks.map(\.glyphRange), withComments.blocks.map(\.glyphRange))
        XCTAssertEqual(plain.blocks.map(\.top), withComments.blocks.map(\.top))
        XCTAssertEqual(plain.blocks.dropLast().map(\.height), withComments.blocks.dropLast().map(\.height))
        XCTAssertFalse(plain.blocks.contains(where: \.endsWithComments))
        XCTAssertFalse(withComments.blocks.dropLast().contains(where: \.endsWithComments))
        let last = try XCTUnwrap(withComments.blocks.last)
        XCTAssertTrue(last.endsWithComments)
        let plainLast = try XCTUnwrap(plain.blocks.last)
        XCTAssertEqual(last.height - plainLast.height, ReaderScrollChapterLayout.commentsHeight, accuracy: 0.01)
    }

    func testVisibleNeighborCommentButtonUsesItsOwnChapterAfterReload() throws {
        var chapters = [0, 1].map { ReaderScrollChapter(id: $0, title: "第\($0)章", content: "相同正文") }
        let fixture = host(chapters: chapters, active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        var selected: [Int] = []
        let cellPath = IndexPath(item: 1, section: 0)
        func update(available: Bool) {
            chapters[1].hasComments = available
            fixture.coordinator.parent = surface(chapters: chapters, active: 0, onOpenComments: { selected.append($0) })
            fixture.coordinator.update(fixture.view)
            fixture.view.layoutIfNeeded()
        }

        update(available: true)
        let cell = try XCTUnwrap(fixture.view.cellForItem(at: cellPath))
        let button = try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? UIButton }.first)
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.accessibilityValue, chapters[1].title)
        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(selected, [1])
        update(available: false)
        XCTAssertTrue(button.isHidden)
        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(selected, [1])
    }

    func testPrependingAndRecyclingStayWithinOnePhysicalPixel() async throws {
        let chapters = (4...6).map { chapter($0) }
        let fixture = host(chapters: chapters, active: 5)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let layout = view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(coordinator.blocks.firstIndex { $0.chapter.chapter.id == 5 })
        let id = coordinator.blocks[row].id
        view.setContentOffset(CGPoint(x: 0, y: layout.frames[row].minY + 71.25), animated: false)
        let screenY = layout.frames[row].minY - view.contentOffset.y
        let chapterLayout = coordinator.blocks[row].chapter

        coordinator.parent = surface(chapters: [chapter(2), chapter(3)] + chapters, active: 5)
        coordinator.update(view)
        let insertedRow = try XCTUnwrap(coordinator.blocks.firstIndex { $0.id == id })
        XCTAssertEqual(layout.frames[insertedRow].minY - view.contentOffset.y, screenY, accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(coordinator.blocks[insertedRow].chapter === chapterLayout)

        coordinator.parent = surface(chapters: [chapter(5), chapter(6), chapter(7)], active: 5)
        coordinator.update(view)
        let recycledRow = try XCTUnwrap(coordinator.blocks.firstIndex { $0.id == id })
        XCTAssertEqual(layout.frames[recycledRow].minY - view.contentOffset.y, screenY, accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(coordinator.blocks[recycledRow].chapter === chapterLayout)
    }

    func testAppendingAndNaturalChapterChangesDoNotRebuildVisibleText() async throws {
        let chapters = (0...2).map { chapter($0) }
        let fixture = host(chapters: chapters, active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let original = try XCTUnwrap(coordinator.blocks.first?.chapter)
        view.setContentOffset(CGPoint(x: 0, y: 123.75), animated: false)
        let offset = view.contentOffset
        coordinator.parent = surface(chapters: chapters + [chapter(3), chapter(4)], active: 1)
        coordinator.update(view)
        XCTAssertEqual(view.contentOffset.y, offset.y, accuracy: 0.01)
        XCTAssertTrue(coordinator.blocks[0].chapter === original)
        XCTAssertEqual(Set(coordinator.blocks.map { $0.chapter.chapter.id }), Set(0...4))
    }

    func testReflowKeepsTheSameTextLineAtTheSameScreenPosition() async throws {
        let fixture = host(chapters: [chapter(0), chapter(1)], active: 0)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let coordinator = fixture.coordinator, view = fixture.view
        let old = try XCTUnwrap(coordinator.blocks.first?.chapter)
        let glyph = old.manager.glyphIndexForCharacter(at: old.bodyStart + 200)
        let lineY = old.manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
        let startOfLine = old.manager.characterIndexForGlyph(at: old.manager.glyphIndex(
            for: CGPoint(x: 0, y: lineY + 0.5), in: old.container))
        let layout = view.collectionViewLayout as! ReaderContinuousLayout
        let chapterY = layout.frames[0].minY
        view.setContentOffset(CGPoint(x: 0, y: chapterY + lineY + 3.25), animated: false)
        let previousScreenY = chapterY + lineY - view.contentOffset.y
        coordinator.parent = surface(chapters: [chapter(0), chapter(1)], active: 0, fontSize: 25)
        coordinator.update(view)
        let new = try XCTUnwrap(coordinator.blocks.first?.chapter)
        let newGlyph = new.manager.glyphIndexForCharacter(at: startOfLine)
        let newLineY = new.manager.lineFragmentRect(forGlyphAt: newGlyph, effectiveRange: nil).minY
        XCTAssertEqual(layout.frames[0].minY + newLineY - view.contentOffset.y, previousScreenY, accuracy: 1 / fixture.window.screen.scale)
    }

    func testChunksCoverAllGlyphsAndDoNotRetainTheirChapter() async {
        weak var released: ReaderScrollChapterLayout?
        autoreleasepool {
            let layout = ReaderScrollChapterLayout(chapter: chapter(0), configuration: configuration(), width: 390)
            released = layout
            XCTAssertGreaterThan(layout.blocks.count, 2)
            var nextGlyph = 0
            for block in layout.blocks {
                XCTAssertEqual(block.glyphRange.location, nextGlyph)
                XCTAssertGreaterThan(block.height, 0)
                nextGlyph = NSMaxRange(block.glyphRange)
            }
            XCTAssertEqual(nextGlyph, layout.manager.numberOfGlyphs)
            XCTAssertTrue(layout.storage.string.contains("👨‍👩‍👧‍👦"))
        }
        XCTAssertNil(released, "Recycled TextKit chapter layouts must be released")
    }

    func testShortLastChapterCanReachTheTopWithoutChangingTheRequestedChapter() async throws {
        let short = ReaderScrollChapter(id: 8, title: "短章", content: "仅一行正文")
        let fixture = host(chapters: [chapter(7), short], active: 8)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        let layout = fixture.view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(fixture.coordinator.blocks.firstIndex { $0.chapter.chapter.id == 8 })
        XCTAssertEqual(fixture.view.contentOffset.y, layout.frames[row].minY, accuracy: 1 / fixture.window.screen.scale)
    }

    func testRepeatedShortChapterPrependingDoesNotAccumulateOffsetDrift() async throws {
        func short(_ index: Int) -> ReaderScrollChapter {
            .init(id: index, title: "第\(index + 1)章 · 连续阅读", content: "短章正文，继续向下可以自然读到下一章。")
        }
        let fixture = host(chapters: (20...22).map(short), active: 20)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        for first in stride(from: 19, through: 0, by: -1) {
            fixture.coordinator.parent = surface(chapters: (first...22).map(short), active: 20)
            fixture.coordinator.update(fixture.view)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let layout = fixture.view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(fixture.coordinator.blocks.firstIndex { $0.chapter.chapter.id == 20 })
        XCTAssertEqual(fixture.view.contentOffset.y, layout.frames[row].minY,
                       accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(fixture.view.accessibilityValue?.contains("chapter=20 ") == true,
                      fixture.view.accessibilityValue ?? "Missing viewport report")
    }

    func testFractionalPixelBoundariesBelongToTheFollowingRow() {
        let layout = ReaderContinuousLayout()
        let frames = (0..<100).map { CGRect(x: 0, y: CGFloat($0 * 5) / 3, width: 390, height: 5.0 / 3) }
        layout.install(frames: frames, size: CGSize(width: 390, height: 500.0 / 3), correction: 0)
        for index in frames.indices {
            XCTAssertEqual(layout.row(at: frames[index].minY), index)
        }
    }

    func testPrependingPreservesTheChapterBelowTopPadding() async throws {
        func short(_ index: Int) -> ReaderScrollChapter {
            .init(id: index, title: "短章\(index)", content: "短章正文")
        }
        let fixture = host(chapters: [short(20)], active: 20)
        defer { fixture.coordinator.displayLink?.invalidate(); fixture.window.isHidden = true }
        // A short initial chapter can settle at offset zero with its heading
        // still below the reading area's top padding.
        fixture.view.setContentOffset(.zero, animated: false)
        fixture.coordinator.parent = surface(chapters: (19...21).map(short), active: 20)
        fixture.coordinator.update(fixture.view)
        try await Task.sleep(nanoseconds: 10_000_000)
        let layout = fixture.view.collectionViewLayout as! ReaderContinuousLayout
        let row = try XCTUnwrap(fixture.coordinator.blocks.firstIndex { $0.chapter.chapter.id == 20 })
        XCTAssertEqual(layout.frames[row].minY - fixture.view.contentOffset.y, 16,
                       accuracy: 1 / fixture.window.screen.scale)
        XCTAssertTrue(fixture.view.accessibilityValue?.contains("chapter=20 ") == true,
                      fixture.view.accessibilityValue ?? "Missing viewport report")
    }

    private func chapter(_ index: Int) -> ReaderScrollChapter {
        .init(id: index, title: "第\(index)章", content: String(repeating: "正文包含中文、英文 words 与家庭表情👨‍👩‍👧‍👦，用于验证连续阅读的排版和位置。\n", count: 100))
    }

    private func host(chapters: [ReaderScrollChapter], active: Int) -> (window: UIWindow, view: ReaderScrollCollectionView, coordinator: ReaderScrollView.Coordinator) {
        let parent = surface(chapters: chapters, active: active)
        let coordinator = parent.makeCoordinator()
        let view = coordinator.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        controller.view.addSubview(view)
        view.frame = window.bounds
        window.rootViewController = controller
        window.makeKeyAndVisible()
        coordinator.update(view)
        view.layoutIfNeeded()
        return (window, view, coordinator)
    }

    private func surface(chapters: [ReaderScrollChapter], active: Int, fontSize: Double = 20,
                         onOpenComments: @escaping (Int) -> Void = { _ in }) -> ReaderScrollView {
        .init(configuration: configuration(fontSize: fontSize), chapters: chapters,
              resetID: 0, activeIndex: active, loadingAhead: false, loadingBehind: false,
              onNeedChapters: { _ in }, onPositionChanged: { _, _ in },
              onRetainChapters: { _ in }, onOpenComments: onOpenComments)
    }

    private func configuration(fontSize: Double = 20) -> ReaderTextView {
        .init(text: "", title: "", previousTitle: nil, previousText: "", isPreviousReady: false,
              continuationTitle: nil, continuationText: "", isContinuationReady: false, isVolume: false,
              fontSize: fontSize, fontPath: "", letterSpacing: 0, lineSpacing: 8, paragraphSpacing: 12,
              paragraphIndent: "　　", paddingLeft: 20, paddingRight: 20, paddingTop: 16, paddingBottom: 16,
              headerInset: 0, footerInset: 0, fontWeight: 0, titleMode: 0, titleSize: 4,
              titleTopSpacing: 16, titleBottomSpacing: 24, underlineMode: 0, isSelectable: false,
              fullJustify: true, pageAnimation: 3, isEInkMode: false, clickActions: Array(repeating: 0, count: 9),
              backgroundColor: .white, foregroundColor: .black, requestedPosition: 0, jumpPosition: nil,
              renderRevision: 0, readerPosition: .constant(0), pageRanges: .constant([]),
              currentPage: .constant(1), totalPages: .constant(1), isAutoReading: false,
              isAutoReadPaused: false, isLoadingNextChapter: false, secondsPerScreen: 10,
              onReachedEnd: { _ in }, onReachedStart: { _ in }, onEnteredPrevious: { _ in },
              onEnteredContinuation: { _ in }, onDeferredRender: {}, onCancelNextLoading: {},
              onPageChanged: {}, onTapAction: { _ in })
    }
}

@MainActor
final class ReaderComicGeometryTests: XCTestCase {
    func testRestoresImageOffsetAndKeepsAspectRatioAfterWidthChange() async throws {
        let data = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 240)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 240))
        }.pngData()!
        let address = "data:image/png;base64," + data.base64EncodedString()
        let content = Array(repeating: "<img src=\"\(address)\">", count: 4).joined(separator: "\n")
        let blocks = ChapterImageParser().blocks(in: content, baseURL: nil)
        let requested = blocks[1].range.location + blocks[1].range.length / 2
        var lastPosition = 0
        var lastPage = 0
        let book = Book(bookUrl: "comic", name: "漫画", origin: "https://comic.invalid")
        let chapter = BookChapter(url: "https://comic.invalid/chapter", title: "第一话", bookUrl: book.bookUrl, index: 0)
        let reader = ReaderComicView(blocks: blocks,
            source: BookSource(bookSourceUrl: book.origin, bookSourceName: "测试源"), book: book, chapter: chapter,
            background: .white, foreground: .black, fontSize: 20, requestedPosition: requested, jumpPosition: nil,
            onPosition: { position, page, count in lastPosition = position; lastPage = page; XCTAssertEqual(count, 4) }, onTap: {})
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        let host = UIHostingController(rootView: reader)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        func table(in view: UIView) -> UITableView? {
            if let table = view as? UITableView { return table }
            return view.subviews.compactMap { table(in: $0) }.first
        }
        let view = try XCTUnwrap(table(in: host.view))
        for _ in 0..<60 {
            if abs(view.rectForRow(at: IndexPath(row: 1, section: 0)).height - view.bounds.width * 2) < 1 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(view.rectForRow(at: IndexPath(row: 1, section: 0)).height, view.bounds.width * 2, accuracy: 1)
        XCTAssertEqual(lastPage, 2)
        XCTAssertEqual(lastPosition, requested, accuracy: 2)
        host.view.frame.size.width = 600
        host.view.layoutIfNeeded()
        for _ in 0..<30 {
            if abs(view.rectForRow(at: IndexPath(row: 1, section: 0)).height - view.bounds.width * 2) < 1 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(view.rectForRow(at: IndexPath(row: 1, section: 0)).height, view.bounds.width * 2, accuracy: 1)
        XCTAssertEqual(lastPosition, requested, accuracy: 2)
        view.delegate?.scrollViewWillBeginDragging?(view)
        view.setContentOffset(CGPoint(x: 0, y: view.rectForRow(at: IndexPath(row: 2, section: 0)).minY + 40), animated: false)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(lastPage, 3)
        XCTAssertGreaterThan(lastPosition, blocks[2].range.location)
    }
}

final class ReaderTurnAnimationTests: XCTestCase {
    /// Appearance values: 0 覆盖, 1 滑动, 2 仿真, 3 滚动, 4 无动画.
    func testTurnAnimationMappingKeepsDirectionAndEInkOverride() {
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 0, isEInkMode: false, direction: 1), .cover(reversed: false))
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 0, isEInkMode: false, direction: -1), .cover(reversed: true))
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 1, isEInkMode: false, direction: 1), .push(reversed: false))
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 1, isEInkMode: false, direction: -1), .push(reversed: true))
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 2, isEInkMode: false, direction: 1), .curl(reversed: false))
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 2, isEInkMode: false, direction: -1), .curl(reversed: true))
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 3, isEInkMode: false, direction: 1), .scroll)
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 4, isEInkMode: false, direction: 1), .none)
        XCTAssertEqual(ReaderPageTurnAnimation.style(pageAnimation: 0, isEInkMode: true, direction: -1), .none)
    }

    func testOnlySteadyScrollAnimatesTheContentOffset() {
        XCTAssertTrue(ReaderPageTurnAnimation.scroll.animatesOffset)
        XCTAssertFalse(ReaderPageTurnAnimation.none.animatesOffset)
        XCTAssertFalse(ReaderPageTurnAnimation.cover(reversed: false).animatesOffset)
        XCTAssertFalse(ReaderPageTurnAnimation.push(reversed: true).animatesOffset)
        XCTAssertFalse(ReaderPageTurnAnimation.curl(reversed: false).animatesOffset)
    }
}

final class DuoPageModeLatchTests: XCTestCase {
    func testAutomaticModeNeedsExtraWidthBeforeItSplitsAndExtraShrinkBeforeItJoins() {
        var latch = DuoPageModeLatch()
        let minimum: CGFloat = 300
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: 300, minimumPageWidth: minimum), .single)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: 317, minimumPageWidth: minimum), .single)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: 318, minimumPageWidth: minimum), .double)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: 290, minimumPageWidth: minimum), .double)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: 281, minimumPageWidth: minimum), .single)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: 280, minimumPageWidth: minimum), .single)
    }

    func testExplicitModesAndUnavailableSpreadsBypassTheLatch() {
        var latch = DuoPageModeLatch()
        XCTAssertEqual(latch.update(mode: .single, allowsSpread: true, pageWidth: 900, minimumPageWidth: 300), .single)
        XCTAssertEqual(latch.update(mode: .double, allowsSpread: true, pageWidth: 10, minimumPageWidth: 300), .double)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: false, pageWidth: 900, minimumPageWidth: 300), .single)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: nil, minimumPageWidth: 300), .single)
        XCTAssertEqual(latch.update(mode: .automatic, allowsSpread: true, pageWidth: 900, minimumPageWidth: 300), .double)
    }
}

/// The paper model of the page turn: the leaf keeps its length while it bends, the bend follows
/// continuously from one end of the turn to the other, and the release settles the same way at any
/// frame rate.
final class ReaderCurlGeometryTests: XCTestCase {
    private let width = 320.0

    func testCurlEndpointsMatchTheFlatSheet() {
        let atRest = ReaderCurlShape.solve(amount: 0, width: width)
        XCTAssertEqual(atRest.flat, width, accuracy: 1e-9)
        XCTAssertEqual(atRest.edge, width, accuracy: 1e-5)
        let turnedOver = ReaderCurlShape.solve(amount: 1, width: width)
        XCTAssertEqual(turnedOver.flat, 0, accuracy: 1e-9)
        XCTAssertEqual(turnedOver.radius, 0, accuracy: 1e-9)
        XCTAssertEqual(turnedOver.edge, -width, accuracy: 1e-5)
    }

    func testHingedEdgeStaysBoundAndFreeEdgeTravelsSteadily() {
        // Paper does not stretch and the bound edge cannot lift, so the free edge walks from one
        // side of the spine to the other at a steady pace and the hinge never moves.
        for step in 0 ... 200 {
            let amount = Double(step) / 200
            let shape = ReaderCurlShape.solve(amount: amount, width: width)
            XCTAssertTrue(shape.flat.isFinite, "amount \(amount)")
            XCTAssertTrue(shape.radius.isFinite, "amount \(amount)")
            XCTAssertGreaterThanOrEqual(shape.flat, 0, "amount \(amount)")
            XCTAssertGreaterThanOrEqual(shape.radius, 0, "amount \(amount)")
            XCTAssertEqual(shape.edge, width - 2 * width * amount, accuracy: 0.5, "amount \(amount)")
            let hinge = shape.point(at: 0)
            XCTAssertEqual(hinge.x, 0, accuracy: 1e-9, "amount \(amount)")
            XCTAssertEqual(hinge.z, 0, accuracy: 1e-9, "amount \(amount)")
        }
    }

    func testTheSheetMovesContinuouslyThroughTheWholeTurn() {
        // The turn joins two phases (the bend travelling to the spine, then the fall) and a jump at
        // the join or anywhere else would pop the paper, so every point of the sheet is followed
        // across a fine sweep: none of them may leap between two frames.
        let steps = 1000
        let samples = 64
        var previous = sheetPoints(amount: 0, samples: samples)
        for step in 1 ... steps {
            let amount = Double(step) / Double(steps)
            let current = sheetPoints(amount: amount, samples: samples)
            for index in 0 ..< samples {
                let dx = current[index].x - previous[index].x
                let dz = current[index].z - previous[index].z
                XCTAssertLessThan(hypot(dx, dz), width * 0.02, "amount \(amount), sample \(index)")
            }
            previous = current
        }
        XCTAssertEqual(previous[samples - 1].x, -width, accuracy: 0.5)
    }

    /// The sheet's points at an even spread of material positions from the hinge to the free edge.
    private func sheetPoints(amount: Double, samples: Int) -> [(x: Double, z: Double)] {
        let shape = ReaderCurlShape.solve(amount: amount, width: width)
        return (0 ..< samples).map { index in
            shape.point(at: width * Double(index) / Double(samples - 1))
        }
    }

    func testGrabMirrorsTheTiltAndFadesToNothing() {
        // Held by the top corner the leaf leads with the top, held by the bottom with the bottom.
        let top = ReaderCurlShape.solve(amount: 0.2, width: width)
        let shapeTop = ReaderCurlShape.tilt(amount: 0.2, grab: 0.2, flat: top.flat, height: 640)
        let shapeBottom = ReaderCurlShape.tilt(amount: 0.2, grab: 0.8, flat: top.flat, height: 640)
        XCTAssertEqual(shapeTop, -shapeBottom, accuracy: 1e-9)
        XCTAssertGreaterThan(abs(shapeTop), 0.01)
        XCTAssertEqual(ReaderCurlShape.tilt(amount: 0.2, grab: 0.5, flat: top.flat, height: 640), 0, accuracy: 1e-12)
        XCTAssertEqual(ReaderCurlShape.tilt(amount: 1, grab: 0.2, flat: 0, height: 640), 0, accuracy: 1e-12)
        // The axis may not cross the hinge within the page: a bound edge cannot lift.
        for step in 0 ... 100 {
            let amount = Double(step) / 100
            let shape = ReaderCurlShape.solve(amount: amount, width: width)
            let tilt = ReaderCurlShape.tilt(amount: amount, grab: 0.8, flat: shape.flat, height: 640)
            XCTAssertLessThanOrEqual(abs(tilt), atan(shape.flat / (0.8 * 640)) + 1e-9, "amount \(amount)")
        }
    }

    func testReleaseSettlesIdenticallyAtAnyFrameRate() {
        // The step is the closed-form solution, so 60 Hz, 120 Hz, one long step and a dropped frame
        // all describe the same fall: same value at the same time, and never past the landing.
        func value(after time: Double, step dt: Double) -> Double {
            var spring = ReaderCurlSpring(value: 0, velocity: 2, target: 1)
            var elapsed = 0.0
            while elapsed < time {
                spring.step(min(dt, time - elapsed))
                elapsed += dt
            }
            return spring.value
        }
        let reference = value(after: 0.1, step: 1.0 / 120)
        XCTAssertEqual(value(after: 0.1, step: 1.0 / 60), reference, accuracy: 1e-6)
        XCTAssertEqual(value(after: 0.1, step: 0.1), reference, accuracy: 1e-6)
        XCTAssertEqual(value(after: 0.1, step: 1.0 / 30), reference, accuracy: 1e-6)
        for step in 0 ... 240 {
            XCTAssertLessThanOrEqual(value(after: Double(step) / 240, step: 1.0 / 120), 1 + 1e-9)
        }
        var spring = ReaderCurlSpring(value: 0, velocity: 2, target: 1)
        for _ in 0 ..< 60 {
            spring.step(1.0 / 30)
        }
        XCTAssertTrue(spring.isSettled)
        XCTAssertEqual(spring.value, 1, accuracy: 0.001)
    }

    func testSpringIgnoresAnUnusableStep() {
        var spring = ReaderCurlSpring(value: 0.4, velocity: 0, target: 1)
        let before = spring
        spring.step(0)
        spring.step(-1)
        spring.step(.nan)
        spring.step(.infinity)
        XCTAssertEqual(spring.value, before.value)
        XCTAssertEqual(spring.velocity, before.velocity)
    }
}

/// The finger-to-leaf mapping follows Sheafs' driver: the leaf edge tracks
/// the finger one-to-one, and release projects the current speed 0.22 s ahead
/// to decide between landing and falling back.
final class ReaderCurlGestureTests: XCTestCase {
    func testForwardDragTracksTheFingerAcrossThePage() {
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: 0, width: 400, flip: 1), 0, accuracy: 0.001)
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: -200, width: 400, flip: 1), 0.25, accuracy: 0.001)
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: -800, width: 400, flip: 1), 1, accuracy: 0.001)
        // Dragging backwards rewinds the same leaf.
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: -100, width: 400, flip: 1), 0.125, accuracy: 0.001)
    }

    func testReverseSinglePageStartsTurnedAndRewinds() {
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: 0, width: 400, flip: 1, reversed: true), 1, accuracy: 0.001)
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: 400, width: 400, flip: 1, reversed: true), 0.5, accuracy: 0.001)
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: 2000, width: 400, flip: 1, reversed: true), 0, accuracy: 0.001)
    }

    func testReverseSpreadFlipsTheLeafInsteadOfStartingTurned() {
        // The left leaf's free edge is on the left: dragging right turns it.
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: 0, width: 400, flip: -1), 0, accuracy: 0.001)
        XCTAssertEqual(ReaderCurlGesture.amount(fingerTravel: 200, width: 400, flip: -1), 0.25, accuracy: 0.001)
    }

    func testReleaseProjectsSpeedAndDecidesTheTarget() {
        let rate = ReaderCurlGesture.rate(velocityX: -800, width: 400, flip: 1)
        XCTAssertEqual(rate, 1, accuracy: 0.001)
        XCTAssertTrue(ReaderCurlGesture.lands(amount: 0.2, rate: 0.5, reversed: false))
        XCTAssertFalse(ReaderCurlGesture.lands(amount: 0.2, rate: 0, reversed: false))
        XCTAssertTrue(ReaderCurlGesture.lands(amount: 0.8, rate: -0.5, reversed: true))
        // A reversed leaf starts at 1, so 0.72 is the same 28% of travel.
        XCTAssertFalse(ReaderCurlGesture.lands(amount: 0.8, rate: 0, reversed: true))
    }

    func testOnlyHorizontalDragsStartATurn() {
        XCTAssertFalse(ReaderCurlGesture.accepts(translation: .zero))
        XCTAssertTrue(ReaderCurlGesture.accepts(translation: CGSize(width: -30, height: -8)))
        XCTAssertFalse(ReaderCurlGesture.accepts(translation: CGSize(width: -8, height: -30)))
    }
}
