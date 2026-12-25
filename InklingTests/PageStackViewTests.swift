//
//  PageStackViewTests.swift
//  InklingTests
//
//  MILESTONE 0 GATE — docs/per-page-container-editor-plan.md §8.
//
//  The per-page-container rearchitecture only pays off if an *editable* stack of
//  N NSTextViews sharing one NSLayoutManager behaves like one document: text
//  flows page to page, there is a single insertion point, and selection crosses
//  page boundaries. Pagination itself is not in doubt (the printer already does
//  it); selection is. These tests are the go/no-go evidence.
//

import AppKit
import Testing
@testable import Inkling

@MainActor
struct PageStackViewTests {

    // MARK: - Fixtures

    /// Body text long enough to spill across several pages. Deterministic font
    /// so line heights — and therefore page breaks — don't drift with system
    /// settings.
    private static func filler(paragraphs: Int) -> NSAttributedString {
        let body = (1...paragraphs)
            .map { "Paragraph \($0). The quick brown fox jumps over the lazy dog." }
            .joined(separator: "\n")
        return NSAttributedString(
            string: body,
            attributes: [.font: NSFont.systemFont(ofSize: 12)]
        )
    }

    private static func makeStack(paragraphs: Int) -> PageStackView {
        let stack = PageStackView()
        stack.setAttributedString(filler(paragraphs: paragraphs))
        return stack
    }

    /// The character range the layout manager assigned to `page`.
    private static func characterRange(ofPage page: Int, in stack: PageStackView) -> NSRange {
        let container = stack.pageViews[page].textContainer!
        let glyphs = stack.sharedLayoutManager.glyphRange(for: container)
        return stack.sharedLayoutManager.characterRange(
            forGlyphRange: glyphs, actualGlyphRange: nil
        )
    }

    // MARK: - Pagination

    @Test func emptyDocumentIsExactlyOnePage() {
        let stack = PageStackView()

        #expect(stack.pageCount == 1)
        #expect(stack.sharedLayoutManager.textContainers.count == 1)
    }

    @Test func longTextFlowsAcrossMultiplePages() {
        let stack = Self.makeStack(paragraphs: 200)

        #expect(stack.pageCount > 1)
        // One text view per container, always.
        #expect(stack.pageViews.count == stack.sharedLayoutManager.textContainers.count)
    }

    @Test func pagesPartitionTheGlyphsWithNoGapsOrOverlap() {
        let stack = Self.makeStack(paragraphs: 200)
        let manager = stack.sharedLayoutManager

        var expectedNext = 0
        for view in stack.pageViews {
            let range = manager.glyphRange(for: view.textContainer!)
            #expect(range.location == expectedNext)
            expectedNext = NSMaxRange(range)
        }
        // Every glyph landed on exactly one page.
        #expect(expectedNext == manager.numberOfGlyphs)
    }

    @Test func pageCountShrinksWhenTextIsDeleted() {
        let stack = Self.makeStack(paragraphs: 200)
        let grown = stack.pageCount
        #expect(grown > 1)

        stack.setAttributedString(Self.filler(paragraphs: 2))

        #expect(stack.pageCount == 1)
        #expect(stack.sharedLayoutManager.textContainers.count == 1)
    }

    @Test func documentHeightMatchesThePageCount() {
        let stack = Self.makeStack(paragraphs: 200)
        let layout = PagedEditorLayout.letter

        let expectedHeight = PageStackView.canvasPadding + layout.documentHeight(forPageCount: stack.pageCount)
        #expect(abs(stack.frame.height - expectedHeight) < 0.5)
    }

    // MARK: - Selection: the actual gate

    @Test func allPageViewsShareOneSelection() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        let target = NSRange(location: 5, length: 10)
        stack.pageViews[0].setSelectedRange(target)

        // A shared layout manager is supposed to mean a shared selection: the
        // page-1 view must report the same range, not its own independent one.
        for view in stack.pageViews {
            #expect(view.selectedRange() == target)
        }
    }

    @Test func layoutManagerReportsThePageViewHoldingTheSelection() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        let secondPage = Self.characterRange(ofPage: 1, in: stack)
        stack.pageViews[0].setSelectedRange(NSRange(location: secondPage.location + 5, length: 0))

        #expect(stack.focusedPageView === stack.pageViews[1])
    }

    @Test func aCharacterIndexResolvesToThePageDisplayingIt() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        for page in 0..<stack.pageCount {
            let range = Self.characterRange(ofPage: page, in: stack)
            guard range.length > 0 else { continue }
            #expect(stack.pageView(forCharacterIndex: range.location) === stack.pageViews[page])
        }
    }

    @Test func selectionCanSpanAPageBoundary() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        let firstPage = Self.characterRange(ofPage: 0, in: stack)
        let boundary = NSMaxRange(firstPage)
        // Straddle the break: last 20 chars of page 0 through first 20 of page 1.
        let spanning = NSRange(location: boundary - 20, length: 40)
        stack.pageViews[0].setSelectedRange(spanning)

        #expect(stack.pageViews[0].selectedRange() == spanning)
        // The selection's glyphs must be reported on both pages' containers.
        let manager = stack.sharedLayoutManager
        let glyphs = manager.glyphRange(forCharacterRange: spanning, actualCharacterRange: nil)
        let page0 = manager.glyphRange(for: stack.pageViews[0].textContainer!)
        let page1 = manager.glyphRange(for: stack.pageViews[1].textContainer!)
        #expect(NSIntersectionRange(glyphs, page0).length > 0)
        #expect(NSIntersectionRange(glyphs, page1).length > 0)
    }

    @Test func caretMovingDownOffTheLastLineOfAPageLandsOnTheNextPage() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        let firstPage = Self.characterRange(ofPage: 0, in: stack)
        // Put the caret on the final line of page 0.
        let caret = NSMaxRange(firstPage) - 2
        let view = stack.pageViews[0]
        view.setSelectedRange(NSRange(location: caret, length: 0))

        view.moveDown(nil)

        let moved = view.selectedRange().location
        #expect(moved >= NSMaxRange(firstPage))
        #expect(stack.focusedPageView === stack.pageViews[1])
    }

    @Test func typingOnALaterPageInsertsAtThatPointInTheSharedStorage() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        let secondPage = Self.characterRange(ofPage: 1, in: stack)
        let insertAt = secondPage.location + 3
        let view = stack.pageViews[1]
        view.setSelectedRange(NSRange(location: insertAt, length: 0))

        view.insertText("ZZZ", replacementRange: NSRange(location: insertAt, length: 0))

        let inserted = (stack.storage.string as NSString)
            .substring(with: NSRange(location: insertAt, length: 3))
        #expect(inserted == "ZZZ")
    }

    // MARK: - First-responder handoff (plan §6 item 2)
    //
    // The tests above drive the views directly; these put the stack in a real
    // window so focus actually moves between page views, which is how a user
    // clicking from page 1 to page 2 exercises it.

    /// Hosts `stack` in an off-screen window so `makeFirstResponder` behaves.
    private static func inWindow(_ stack: PageStackView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 900),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: window.contentLayoutRect)
        scrollView.documentView = stack
        window.contentView = scrollView
        return window
    }

    @Test func focusMovesBetweenPageViewsAndKeepsOneSharedSelection() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)
        let window = Self.inWindow(stack)

        #expect(window.makeFirstResponder(stack.pageViews[0]))
        #expect(window.firstResponder === stack.pageViews[0])

        // Focus page 1, as a click on the second sheet of paper would.
        #expect(window.makeFirstResponder(stack.pageViews[1]))
        #expect(window.firstResponder === stack.pageViews[1])

        // Handing focus over must not fork the selection into two independent
        // insertion points — the whole stack is still one document.
        let secondPage = Self.characterRange(ofPage: 1, in: stack)
        let caret = NSRange(location: secondPage.location + 4, length: 0)
        stack.pageViews[1].setSelectedRange(caret)
        #expect(stack.pageViews[0].selectedRange() == caret)
    }

    @Test func typingGoesToTheFocusedPageAfterAFocusChange() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)
        let window = Self.inWindow(stack)

        #expect(window.makeFirstResponder(stack.pageViews[1]))
        let secondPage = Self.characterRange(ofPage: 1, in: stack)
        let insertAt = secondPage.location + 6
        stack.pageViews[1].setSelectedRange(NSRange(location: insertAt, length: 0))

        guard let responder = window.firstResponder as? PageTextView else {
            Issue.record("focused view was not a PageTextView")
            return
        }
        responder.insertText("QQ", replacementRange: responder.selectedRange())

        let written = (stack.storage.string as NSString)
            .substring(with: NSRange(location: insertAt, length: 2))
        #expect(written == "QQ")
    }

    // MARK: - Milestone 1: canvas, chrome, and edit-driven repagination

    /// Yields the main actor so `schedulePagination`'s deferred rebuild runs,
    /// the way it would between user keystrokes. Suspending (rather than
    /// blocking the run loop) is what actually lets the queued block execute.
    private static func settle() async {
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    @Test func typingEnoughTextAddsAPageWithoutAnExplicitRebuild() async {
        let stack = Self.makeStack(paragraphs: 2)
        #expect(stack.pageCount == 1)

        stack.pageViews[0].insertText(
            String(repeating: "Filler sentence for pagination. ", count: 400),
            replacementRange: NSRange(location: 0, length: 0)
        )
        await Self.settle()

        #expect(stack.pageCount > 1)
    }

    @Test func deletingTextRemovesPagesWithoutAnExplicitRebuild() async {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        stack.storage.replaceCharacters(
            in: NSRange(location: 0, length: stack.storage.length),
            with: "Short."
        )
        await Self.settle()

        #expect(stack.pageCount == 1)
    }

    @Test func pageCountChangesAreReported() {
        let stack = PageStackView()
        var reported: [Int] = []
        stack.pageCountDidChange = { reported.append($0) }

        stack.setAttributedString(Self.filler(paragraphs: 200))

        #expect(reported.last == stack.pageCount)
        #expect(stack.pageCount > 1)
    }

    @Test func paperFramesStackVerticallyWithThePageGap() {
        let stack = Self.makeStack(paragraphs: 200)
        let layout = PagedEditorLayout.letter

        let first = stack.paperFrame(forPage: 0)
        let second = stack.paperFrame(forPage: 1)

        #expect(abs(second.minY - first.maxY - layout.pageGap) < 0.5)
        #expect(first.size == layout.paperSize)
    }

    @Test func bothPaperSizesHaveCanvasAboveTheFirstPage() {
        for layout in [PagedEditorLayout.letter, .pictureBook] {
            let stack = PageStackView(pageLayout: layout)
            stack.setAttributedString(Self.filler(paragraphs: 200))
            let first = stack.paperFrame(forPage: 0)
            let second = stack.paperFrame(forPage: 1)

            #expect(first.minY == PageStackView.canvasPadding)
            #expect(stack.pageViews.first?.frame == first)
            #expect(stack.targetPage(forStackY: second.minY - 1) == 0)
            #expect(stack.targetPage(forStackY: second.minY) == 1)
        }
    }

    @Test func pictureBookTextLivesInBoxesAndLayerOrderSurvivesEncoding() throws {
        let stack = PageStackView(pageLayout: .pictureBook)
        let page = try #require(stack.pageViews.first)
        let image = NSImage(size: NSSize(width: 275, height: 275), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let controller = RichTextController()
        controller.textView = page
        controller.insertImage(image)
        stack.prepareFloatingImages()
        stack.insertSidebar()

        let box = try #require(stack.enteredSidebarTextView)
        let id = try #require(stack.sidebarViews.first?.key)
        box.textStorage?.setAttributedString(NSAttributedString(string: "Picture book text"))
        box.didChangeText()
        stack.rebuildFloatingImageLayout()

        #expect(!page.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "Free text"))
        #expect(page.textContainer?.exclusionPaths.isEmpty == true)
        let rect = try #require(stack.sidebarViewRect(id)?.rect)
        let overlap = NSPoint(x: rect.midX, y: rect.midY)
        #expect(page.floatingImage(at: overlap) != nil)
        #expect(stack.sidebarID(at: overlap, in: page) == id)

        stack.moveCanvasLayer(forward: false)
        #expect(stack.sidebarID(at: overlap, in: page) == nil)
        let decoded = try #require(RichTextCodec.decode(RichTextCodec.encode(stack.storage)))
        let sidebar = try #require(decoded.attribute(.attachment, at: 0, effectiveRange: nil) as? SidebarAttachment)
        #expect(RichTextCodec.decode(sidebar.contentData)?.string == "Picture book text")
        #expect(decoded.attribute(.attachment, at: 1, effectiveRange: nil) is NSTextAttachment)
    }

    @Test func pictureBookFontControlsPreserveTraitsAndSavePointSize() throws {
        let stack = PageStackView(pageLayout: .pictureBook)
        let controller = RichTextController()
        controller.textView = stack.pageViews.first
        stack.insertSidebar()

        let box = try #require(stack.enteredSidebarTextView)
        let content = NSAttributedString(
            string: "Story",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]
        )
        box.textStorage?.setAttributedString(content)
        box.setSelectedRange(NSRange(location: 0, length: content.length))

        controller.setCanvasFontFamily("Helvetica")
        controller.setCanvasFontSize(28.5)
        controller.setCanvasTextColor(.white)

        let anchor = try #require(stack.storage.attribute(.attachment, at: 0, effectiveRange: nil) as? SidebarAttachment)
        let decoded = try #require(RichTextCodec.decode(anchor.contentData))
        let font = try #require(decoded.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(font.familyName == "Helvetica")
        #expect(font.pointSize == 28.5)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        let color = try #require(decoded.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let rgb = try #require(color.usingColorSpace(.sRGB))
        #expect(rgb.redComponent > 0.99 && rgb.greenComponent > 0.99 && rgb.blueComponent > 0.99)

        box.setSelectedRange(NSRange(location: content.length, length: 0))
        controller.setCanvasFontSize(32)
        controller.setCanvasTextColor(.black)
        #expect((box.typingAttributes[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)?.redComponent == 0)
        #expect((box.typingAttributes[.font] as? NSFont)?.pointSize == 32)
        #expect((box.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 28.5)
    }

    @Test func paperIsInsetFromTheCanvasEdgeOnBothSides() {
        let stack = Self.makeStack(paragraphs: 2)
        let paper = stack.paperFrame(forPage: 0)

        #expect(abs(paper.minX - PageStackView.canvasPadding) < 0.5)
        #expect(abs(stack.canvasWidth - paper.maxX - PageStackView.canvasPadding) < 0.5)
    }

    @Test func scrollViewFactoryHostsAMagnifiablePageStack() throws {
        let scrollView = PageStackView.makeScrollView()

        let stack = try #require(scrollView.documentView as? PageStackView)
        #expect(scrollView.allowsMagnification)
        #expect(abs(scrollView.canvasWidth - stack.canvasWidth) < 0.5)
    }

    // MARK: - Cross-page drag selection (plan §6 item 1)

    /// Hosts the stack in a key window and runs a real drag through NSTextView's
    /// modal mouse-tracking loop, by pre-posting the drag and mouse-up events so
    /// the loop consumes them. Returns the resulting selection.
    private static func performDrag(
        in stack: PageStackView,
        fromStackPoint start: NSPoint,
        toStackPoint end: NSPoint
    ) -> NSRange {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 1000),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 1000))
        scrollView.documentView = stack
        window.contentView = scrollView
        window.makeKeyAndOrderFront(nil)

        let startView = stack.pageViews.first { $0.frame.contains(start) } ?? stack.pageViews[0]
        _ = window.makeFirstResponder(startView)

        func mouse(_ type: NSEvent.EventType, _ stackPoint: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type,
                location: stack.convert(stackPoint, to: nil),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            )!
        }

        window.postEvent(mouse(.leftMouseDragged, end), atStart: false)
        window.postEvent(mouse(.leftMouseUp, end), atStart: false)
        startView.mouseDown(with: mouse(.leftMouseDown, start))

        return startView.selectedRange()
    }

    /// The interaction the whole per-page model hinges on: sweeping the mouse
    /// from one sheet of paper onto the next must select straight through the
    /// page break, not stop at the bottom of the first page.
    ///
    /// This works without any custom tracking code. Note that
    /// `characterIndexForInsertion(at:)` on a single page view *does* clamp to
    /// its own container — but NSTextView's drag tracking does not go through
    /// that method, so the clamping is not what governs drag selection.
    @Test func draggingOntoTheNextPageSelectsThroughThePageBreak() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)
        let firstPage = Self.characterRange(ofPage: 0, in: stack)

        let selection = Self.performDrag(
            in: stack,
            fromStackPoint: NSPoint(x: 200, y: stack.paperFrame(forPage: 0).midY),
            toStackPoint: NSPoint(x: 200, y: stack.paperFrame(forPage: 1).midY)
        )

        // Started mid-page-0...
        #expect(selection.location > firstPage.location)
        #expect(selection.location < NSMaxRange(firstPage))
        // ...and ran past the page break into page 1's text.
        #expect(NSMaxRange(selection) > NSMaxRange(firstPage))
    }

    @Test func draggingBackwardsFromALaterPageAlsoSpansThePageBreak() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)
        let firstPage = Self.characterRange(ofPage: 0, in: stack)

        // Drag upward: start on page 1, finish on page 0.
        let selection = Self.performDrag(
            in: stack,
            fromStackPoint: NSPoint(x: 200, y: stack.paperFrame(forPage: 1).midY),
            toStackPoint: NSPoint(x: 200, y: stack.paperFrame(forPage: 0).midY)
        )

        #expect(selection.location < NSMaxRange(firstPage))
        #expect(NSMaxRange(selection) > NSMaxRange(firstPage))
    }

    // MARK: - Milestone 2: floating images
    //
    // The reason the rearchitecture exists. In the single-container editor an
    // image anchored to a page's *first line* produced an exclusion rect whose
    // edges were expressed in two different coordinate spaces, which made
    // TextKit either drop the remaining text or stop wrapping it. Per-page
    // containers remove the translation entirely, so that case should be
    // unremarkable.

    /// Mirrors `PageStackView.imageGutter`.
    private static let imageGutter: CGFloat = 8

    /// A blank image of an exact size. Built from a bitmap representation rather
    /// than `lockFocus()` on purpose: lockFocus mutates the process-wide
    /// graphics context stack, and Swift Testing runs suites concurrently, so it
    /// intermittently broke unrelated font tests running at the same time. These
    /// tests only care about the image's geometry, never its pixels.
    private static func image(_ size: NSSize) -> NSImage {
        let image = NSImage(size: size)
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(size.width)),
            pixelsHigh: max(1, Int(size.height)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) {
            rep.size = size
            image.addRepresentation(rep)
        }
        return image
    }

    /// Body text with an image attachment anchored at `location`, optionally
    /// pinned to an explicit page + paper origin.
    private static func stackWithImage(
        paragraphs: Int,
        at location: Int,
        size: NSSize = NSSize(width: 200, height: 150),
        position: FloatingImagePosition? = nil
    ) -> PageStackView {
        let text = NSMutableAttributedString(attributedString: filler(paragraphs: paragraphs))
        let attachment = NSTextAttachment()
        attachment.image = image(size)
        attachment.bounds = NSRect(origin: .zero, size: size)
        let piece = NSMutableAttributedString(attachment: attachment)
        if let position {
            piece.addAttribute(
                .inklingFloatingImagePosition,
                value: position,
                range: NSRange(location: 0, length: piece.length)
            )
        }
        text.insert(piece, at: min(location, text.length))

        let stack = PageStackView()
        stack.setAttributedString(text)
        stack.prepareFloatingImages()
        return stack
    }

    /// Total exclusion paths installed across every page.
    private static func exclusionCount(in stack: PageStackView) -> Int {
        stack.pageViews.reduce(0) { $0 + ($1.textContainer?.exclusionPaths.count ?? 0) }
    }

    @Test func aFloatingImageInstallsAnExclusionOnItsOwnPageOnly() {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)

        #expect(Self.exclusionCount(in: stack) == 1)
        let pagesWithExclusions = stack.pageViews.filter {
            !($0.textContainer?.exclusionPaths.isEmpty ?? true)
        }
        #expect(pagesWithExclusions.count == 1)
        // The image draws on the same page that excludes for it.
        let excludingPage = pagesWithExclusions.first
        #expect(excludingPage?.floatingImages.count == 1)
    }

    @Test func everyExclusionStaysInsideItsOwnPagesCoordinateSpace() {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let layout = PagedEditorLayout.letter

        // An exclusion may poke one gutter outside the content box (the rect is
        // grown by the gutter so text keeps its gap); TextKit clips it to the
        // container. Anything beyond that would mean two coordinate spaces in
        // one rect — the bug being fixed, which produced rects tall enough to
        // bridge a page break.
        let slack = Self.imageGutter + 0.5

        for view in stack.pageViews {
            for path in view.textContainer?.exclusionPaths ?? [] {
                #expect(path.bounds.minY >= -slack)
                #expect(path.bounds.maxY <= layout.contentHeight + slack)
                #expect(path.bounds.height <= layout.contentHeight + 2 * slack)
                // The decisive one: never as tall as a whole page stride, which
                // is what a cross-page rect looked like.
                #expect(path.bounds.height < layout.pageStride)
            }
        }
    }

    /// The original reported failure: an image at the very top of a *later*
    /// page. Text must neither vanish nor ride under the image.
    @Test func anImagePinnedToTheTopOfALaterPageKeepsAllTextAndStillWraps() {
        let layout = PagedEditorLayout.letter
        // Pin to page 2's top-left content corner — the exact fragile case.
        let position = FloatingImagePosition(
            page: 2,
            origin: CGPoint(x: layout.leftMargin, y: layout.topMargin)
        )
        let stack = Self.stackWithImage(
            paragraphs: 200, at: 40, position: position
        )

        // 1. No text was lost: every glyph is still laid out on some page.
        let manager = stack.sharedLayoutManager
        var laidOut = 0
        for view in stack.pageViews {
            laidOut += manager.glyphRange(for: view.textContainer!).length
        }
        #expect(laidOut == manager.numberOfGlyphs)
        #expect(manager.numberOfGlyphs > 0)

        // 2. No degenerate collapsed final line (the vanishing signature).
        let lastLine = manager.lineFragmentRect(
            forGlyphAt: manager.numberOfGlyphs - 1, effectiveRange: nil
        )
        #expect(lastLine.height > 3)

        // 3. The exclusion really is on page 2, at that page's top.
        let page2 = stack.pageViews[2]
        let paths = page2.textContainer?.exclusionPaths ?? []
        #expect(paths.count == 1)
        #expect((paths.first?.bounds.minY ?? .infinity) < 10)
    }

    @Test func textOnThatPageWrapsBesideTheImageRatherThanUnderIt() {
        let layout = PagedEditorLayout.letter
        let imageWidth: CGFloat = 200
        let position = FloatingImagePosition(
            page: 2,
            origin: CGPoint(x: layout.leftMargin, y: layout.topMargin)
        )
        let stack = Self.stackWithImage(
            paragraphs: 200,
            at: 40,
            size: NSSize(width: imageWidth, height: 150),
            position: position
        )

        let manager = stack.sharedLayoutManager
        let container = stack.pageViews[2].textContainer!
        let glyphs = manager.glyphRange(for: container)
        #expect(glyphs.length > 0)

        // Lines level with the image must start to its right, not under it.
        var checkedAny = false
        manager.enumerateLineFragments(forGlyphRange: glyphs) { _, usedRect, _, _, _ in
            guard usedRect.midY < 150 else { return }   // beside the image
            guard usedRect.width > 1 else { return }    // skip empty lines
            checkedAny = true
            #expect(usedRect.minX >= imageWidth - 0.5)
        }
        #expect(checkedAny)
    }

    @Test func anImageParkedBeyondTheTextKeepsItsPageAlive() {
        let layout = PagedEditorLayout.letter
        // Two paragraphs of text (one page), image pinned to page 3.
        let position = FloatingImagePosition(
            page: 3,
            origin: CGPoint(x: layout.leftMargin, y: layout.topMargin)
        )
        let stack = Self.stackWithImage(paragraphs: 2, at: 5, position: position)

        #expect(stack.pageCount >= 4)
        #expect(stack.pageViews[3].floatingImages.count == 1)
    }

    // MARK: - Image dragging, including across pages

    /// Drives a real image drag: press on the image, move to a point in stack
    /// coordinates, release. Returns the image's committed position.
    @discardableResult
    private static func dragImage(
        in stack: PageStackView,
        grabbingOnPage page: Int,
        to stackPoint: NSPoint
    ) -> FloatingImagePosition? {
        // Hosted directly in the window, with no clip view on purpose: the drag
        // path calls `autoscroll(with:)` before converting the event point (as
        // the shipping editor does), so inside a scroll view a synthetic drag to
        // an off-screen page scrolls the document and shifts the coordinates out
        // from under the very conversion being tested. Without a clip view
        // autoscroll is a no-op, which isolates page targeting.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 1100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = stack

        let pageView = stack.pageViews[page]
        guard let hit = pageView.floatingImages.first else { return nil }
        // Press in the middle of the image.
        let grabPoint = NSPoint(
            x: pageView.viewRect(forFloating: hit.rect).midX,
            y: pageView.viewRect(forFloating: hit.rect).midY
        )
        #expect(stack.beginImageDrag(at: grabPoint, in: pageView))

        let event = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: stack.convert(stackPoint, to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
        #expect(stack.continueImageDrag(with: event))
        #expect(stack.endImageDrag())

        return stack.floatingAttachment(at: hit.location)?.position
    }

    @Test func draggingAnImageOntoALaterPageMovesItToThatPage() throws {
        let layout = PagedEditorLayout.letter
        let stack = Self.stackWithImage(
            paragraphs: 200,
            at: 40,
            position: FloatingImagePosition(
                page: 0, origin: CGPoint(x: layout.leftMargin, y: layout.topMargin)
            )
        )
        #expect(stack.pageCount > 2)

        // Drop it in the middle of page 2's paper.
        let target = stack.paperFrame(forPage: 2)
        let position = try #require(Self.dragImage(
            in: stack,
            grabbingOnPage: 0,
            to: NSPoint(x: target.midX, y: target.midY)
        ))

        #expect(position.page == 2)
        // ...and the exclusion followed it: page 0 no longer excludes, page 2 does.
        #expect(stack.pageViews[0].textContainer?.exclusionPaths.isEmpty == true)
        #expect(stack.pageViews[2].textContainer?.exclusionPaths.count == 1)
        #expect(stack.pageViews[2].floatingImages.count == 1)
        #expect(stack.pageViews[0].floatingImages.isEmpty)
    }

    @Test func draggingAnImageBackToAnEarlierPageMovesItBack() throws {
        let layout = PagedEditorLayout.letter
        let stack = Self.stackWithImage(
            paragraphs: 200,
            at: 40,
            position: FloatingImagePosition(
                page: 2, origin: CGPoint(x: layout.leftMargin, y: layout.topMargin)
            )
        )

        let target = stack.paperFrame(forPage: 0)
        let position = try #require(Self.dragImage(
            in: stack,
            grabbingOnPage: 2,
            to: NSPoint(x: target.midX, y: target.midY)
        ))

        #expect(position.page == 0)
        #expect(stack.pageViews[0].floatingImages.count == 1)
    }

    @Test func aDraggedImageIsClampedInsideThePaper() throws {
        let layout = PagedEditorLayout.letter
        let size = NSSize(width: 200, height: 150)
        let stack = Self.stackWithImage(
            paragraphs: 200,
            at: 40,
            size: size,
            position: FloatingImagePosition(
                page: 0, origin: CGPoint(x: layout.leftMargin, y: layout.topMargin)
            )
        )

        // Aim well past the bottom-right corner of page 1's paper.
        let paper = stack.paperFrame(forPage: 1)
        let position = try #require(Self.dragImage(
            in: stack,
            grabbingOnPage: 0,
            to: NSPoint(x: paper.maxX + 500, y: paper.maxY - 5)
        ))

        #expect(position.origin.x <= layout.paperSize.width - size.width + 0.5)
        #expect(position.origin.y <= layout.paperSize.height - size.height + 0.5)
        #expect(position.origin.x >= -0.5)
        #expect(position.origin.y >= -0.5)
    }

    @Test func draggingAnImageNearTheColumnEdgeSnapsToIt() throws {
        let layout = PagedEditorLayout.letter
        let stack = Self.stackWithImage(
            paragraphs: 200,
            at: 40,
            position: FloatingImagePosition(
                page: 0, origin: CGPoint(x: 300, y: layout.topMargin)
            )
        )

        // Aim a few points off the left content edge — inside the snap threshold.
        let paper = stack.paperFrame(forPage: 0)
        let imageWidth: CGFloat = 200
        let position = try #require(Self.dragImage(
            in: stack,
            grabbingOnPage: 0,
            to: NSPoint(
                x: paper.minX + layout.leftMargin + 4 + imageWidth / 2,
                y: paper.minY + 300
            )
        ))

        #expect(abs(position.origin.x - layout.leftMargin) < 0.5)
    }

    @Test func aClickOnAnImageWithoutMovingDoesNotChangeItsPosition() {
        let layout = PagedEditorLayout.letter
        let start = FloatingImagePosition(
            page: 0, origin: CGPoint(x: layout.leftMargin, y: layout.topMargin)
        )
        let stack = Self.stackWithImage(paragraphs: 200, at: 40, position: start)

        let pageView = stack.pageViews[0]
        let hit = pageView.floatingImages.first!
        let rect = pageView.viewRect(forFloating: hit.rect)
        #expect(stack.beginImageDrag(at: NSPoint(x: rect.midX, y: rect.midY), in: pageView))
        #expect(stack.endImageDrag())

        #expect(stack.floatingAttachment(at: hit.location)?.position == start)
    }

    @Test func pressingOffAnyImageDoesNotStartADrag() {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let pageView = stack.pageViews[0]

        // Bottom-right of the page, well away from a left-anchored image.
        let corner = NSPoint(
            x: pageView.bounds.maxX - 20,
            y: pageView.bounds.maxY - 20
        )
        #expect(stack.beginImageDrag(at: corner, in: pageView) == false)
        #expect(stack.moveSession == nil)
    }

    // MARK: - Image resizing

    /// Selects the image on `page` and returns its page view plus image rect.
    private static func selectImage(
        in stack: PageStackView, onPage page: Int
    ) -> (view: PageTextView, rect: NSRect, location: Int)? {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 1100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = stack

        let pageView = stack.pageViews[page]
        guard let hit = pageView.floatingImages.first else { return nil }
        let rect = pageView.viewRect(forFloating: hit.rect)
        _ = stack.beginImageDrag(at: NSPoint(x: rect.midX, y: rect.midY), in: pageView)
        _ = stack.endImageDrag()
        return (pageView, rect, hit.location)
    }

    private static func dragEvent(_ point: NSPoint, in view: NSView) -> NSEvent {
        NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: view.convert(point, to: nil),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window?.windowNumber ?? 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
    }

    @Test func pressingAnImageSelectsItSoHandlesAppear() throws {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))

        #expect(stack.selectedImageLocation == selected.location)
        #expect(stack.selectedImageRect(in: selected.view) != nil)
        #expect(stack.handleRects(for: selected.rect).count == 4)
    }

    @Test func pressingAnImageSelectsItsAnchorInTheSharedTextStorage() throws {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))

        #expect(selected.view.selectedRange() == NSRange(location: selected.location, length: 1))
    }

    @Test func ordinaryTextDeletionCannotSilentlyConsumeAFloatingImageAnchor() throws {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))
        let spanningRange = NSRange(location: selected.location - 1, length: 2)

        #expect(selected.view.shouldChangeText(in: spanningRange, replacementString: "") == false)
        #expect(
            selected.view.shouldChangeText(
                in: NSRange(location: selected.location, length: 1),
                replacementString: ""
            )
        )
    }

    @Test func typingOverASelectionCannotSilentlyConsumeAFloatingImageAnchor() throws {
        // Regression: the protection used to key off an empty replacement
        // string, so typing (or pasting) over a selection that spanned an image
        // slipped past it and deleted the image. Any non-nil replacement that
        // covers an unselected image anchor must be blocked, just like Delete.
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))
        let spanningRange = NSRange(location: selected.location - 1, length: 2)

        #expect(selected.view.shouldChangeText(in: spanningRange, replacementString: "x") == false)
        // The explicitly selected image itself can still be typed over.
        #expect(
            selected.view.shouldChangeText(
                in: NSRange(location: selected.location, length: 1),
                replacementString: "x"
            )
        )
        // A nil replacement is an attributes-only change (e.g. bold) and must
        // stay allowed even across the image anchor.
        #expect(selected.view.shouldChangeText(in: spanningRange, replacementString: nil))
    }

    // MARK: - Dropping in an image bigger than the page

    /// Inserts `size` the way a drop or paste does: a plain attachment typed into
    /// a page view, then the editor's text-change pass converting it to floating.
    private static func dropImage(
        _ size: NSSize,
        into stack: PageStackView,
        at location: Int
    ) -> FloatingImageAttachment? {
        let attachment = NSTextAttachment()
        attachment.image = image(size)
        let page = stack.pageViews[0]
        page.setSelectedRange(NSRange(location: location, length: 0))
        page.insertText(
            NSAttributedString(attachment: attachment),
            replacementRange: NSRange(location: location, length: 0)
        )
        stack.prepareFloatingImages()
        return stack.floatingAttachment(at: location)
    }

    @Test func aDroppedImageLargerThanThePageIsScaledToFitItsTextArea() throws {
        // Regression: a 1448×1086 screenshot kept its full size, so it was drawn
        // 1086pt tall on a page with 648pt of text area, with its resize handles
        // off the paper and no way to move or shrink it.
        let stack = Self.makeStack(paragraphs: 200)
        let layout = stack.pageLayout
        let floating = try #require(
            Self.dropImage(NSSize(width: 1448, height: 1086), into: stack, at: 100)
        )

        let size = floating.displaySize
        #expect(size.width <= layout.contentWidth + 0.5)
        #expect(size.height <= layout.contentHeight + 0.5)
        #expect(abs(size.width / size.height - 1448.0 / 1086.0) < 0.01, "aspect ratio kept")
        #expect(abs(size.width - layout.contentWidth) < 0.5, "wide image fills the column")

        let placed = stack.pageViews.flatMap(\.floatingImages)
        let rect = try #require(placed.first { $0.location == 100 }?.rect)
        #expect(rect.maxY <= layout.contentHeight + 0.5)
        #expect(abs(rect.width - size.width) < 0.5 && abs(rect.height - size.height) < 0.5)
    }

    @Test func aDroppedTallImageIsScaledToFitThePageHeight() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let layout = stack.pageLayout
        let floating = try #require(
            Self.dropImage(NSSize(width: 400, height: 2000), into: stack, at: 100)
        )
        #expect(abs(floating.displaySize.height - layout.contentHeight) < 0.5)
        #expect(abs(floating.displaySize.width - 400 * layout.contentHeight / 2000) < 0.5)
    }

    @Test func aDroppedImageThatAlreadyFitsKeepsItsSize() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let floating = try #require(
            Self.dropImage(NSSize(width: 200, height: 150), into: stack, at: 100)
        )
        #expect(floating.displaySize == NSSize(width: 200, height: 150))
    }

    /// A paste from Word (and from older Inkling files) arrives as a *cell*-backed
    /// attachment with zero `bounds`, so the display size has to come off the cell.
    /// Ported from the retired single-container editor's suite, which was the only
    /// place this path was covered.
    @Test func aCellBackedPastedImageBecomesAMovableFloatingImage() throws {
        let stack = PageStackView()
        let image = NSImage(size: NSSize(width: 180, height: 120), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let attachment = NSTextAttachment()
        attachment.attachmentCell = NSTextAttachmentCell(imageCell: image)
        attachment.bounds = .zero

        let body = NSMutableAttributedString(string: "Words before the pasted image ")
        let imageLocation = body.length
        body.append(NSAttributedString(attachment: attachment))
        body.append(NSAttributedString(string: " words after the pasted image."))
        stack.setAttributedString(body)

        stack.prepareFloatingImages()

        let floating = try #require(stack.floatingAttachment(at: imageLocation))
        #expect(floating.displaySize == NSSize(width: 180, height: 120))

        // It draws as a floating overlay on its page, and hit-tests there — which
        // is what makes it selectable and draggable rather than an inline glyph.
        let page = try #require(stack.pageView(forCharacterIndex: imageLocation))
        let item = try #require(page.floatingImages.first { $0.location == imageLocation })
        let rect = page.viewRect(forFloating: item.rect)
        #expect(page.floatingImage(at: NSPoint(x: rect.midX, y: rect.midY))?.location == imageLocation)
    }

    /// Regression: only `.editedCharacters` scheduled a repagination, so bold, the
    /// Style menu, and the Callout menu — all attribute-only — grew the text without
    /// growing the page stack. The overflow glyphs then had no container and simply
    /// stopped being drawn until the next keystroke. Measured before the fix: 1112 of
    /// 2586 glyphs laid out.
    @Test func restylingTextToALargerFontRepaginates() async {
        let stack = PageStackView()
        let body = (1...44)
            .map { "Paragraph \($0). The quick brown fox jumps over the lazy dog." }
            .joined(separator: "\n")
        stack.setAttributedString(
            NSAttributedString(string: body, attributes: [.font: NSFont.systemFont(ofSize: 12)])
        )
        await Self.settle()
        let pagesBefore = stack.pageCount

        stack.storage.beginEditing()
        stack.storage.addAttribute(
            .font,
            value: NSFont.boldSystemFont(ofSize: 28),
            range: NSRange(location: 0, length: stack.storage.length)
        )
        stack.storage.endEditing()
        await Self.settle()

        #expect(stack.pageCount > pagesBefore)
        let last = try! #require(stack.pageViews.last?.textContainer)
        stack.sharedLayoutManager.ensureLayout(for: last)
        let laidOut = NSMaxRange(stack.sharedLayoutManager.glyphRange(for: last))
        #expect(laidOut == stack.sharedLayoutManager.numberOfGlyphs,
                "only \(laidOut) of \(stack.sharedLayoutManager.numberOfGlyphs) glyphs have a page")
    }

    /// Regression: `insertSidebar` wrote straight into the storage, skipping the
    /// `shouldChangeText` call that registers the undo — so ⌘Z afterwards undid
    /// whatever had been typed *before* the sidebar and left the box in place.
    @Test func insertingASidebarIsUndoable() async {
        let stack = PageStackView()
        stack.setAttributedString(
            NSAttributedString(string: "One two three.", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        )
        stack.pageViews[0].setSelectedRange(NSRange(location: 4, length: 0))
        let lengthBefore = stack.storage.length

        stack.insertSidebar()
        #expect(stack.storage.length == lengthBefore + 1)
        #expect(stack.sidebarViews.count == 1)

        #expect(stack.sharedUndoManager.canUndo)
        stack.sharedUndoManager.undo()
        #expect(stack.storage.length == lengthBefore)

        // The box's child editor has to go with its anchor, which only the floating
        // pass tears down — so the undo must reach that pass, not just repaginate.
        await Self.settle()
        #expect(stack.sidebarViews.isEmpty)
    }

    /// Word puts a drawing on a line of its own, so a paste from Word arrives as
    /// "text\n<image>\ntext". Every image here draws as an overlay and leaves only
    /// a 0.1pt anchor behind, so that line is an *empty* one — the image floats
    /// beside nothing. The anchor joins the paragraph that introduced it; the
    /// paragraph after it stays its own paragraph. (Both newlines used to
    /// become spaces, which merged the two paragraphs around the image.)
    @Test func animageOnItsOwnLineFromAWordPasteJoinsTheParagraphBeforeIt() {
        let stack = PageStackView()
        let body = NSMutableAttributedString(string: "and\n")
        body.append(NSAttributedString(attachment: Self.cellBackedAttachment()))
        body.append(NSAttributedString(string: "\nmissing"))
        stack.setAttributedString(body)

        stack.prepareFloatingImages()

        #expect(stack.storage.string == "and \u{fffc}\nmissing")
    }

    /// The collapse is deliberately narrow: an image that is merely at the start
    /// of a line, with text running on after it, keeps the paragraph break before
    /// it. Only a line holding nothing but the image is rejoined.
    @Test func animageThatStartsALineOfTextKeepsItsParagraphBreak() {
        let stack = PageStackView()
        let body = NSMutableAttributedString(string: "and\n")
        body.append(NSAttributedString(attachment: Self.cellBackedAttachment()))
        body.append(NSAttributedString(string: " still here"))
        stack.setAttributedString(body)

        stack.prepareFloatingImages()

        #expect(stack.storage.string == "and\n\u{fffc} still here")
    }

    /// A deliberately placed sidebar is not an image and must never be pulled
    /// out of the line the author put it on.
    @Test func aSidebarAloneOnItsLineIsNotCollapsed() {
        let stack = PageStackView()
        let sidebar = SidebarAttachment(
            contentData: nil,
            width: SidebarStyle.defaultWidth,
            position: FloatingImagePosition(page: 0, origin: CGPoint(x: 100, y: 100)),
            contentHeight: SidebarStyle.minContentHeight
        )
        let body = NSMutableAttributedString(string: "and\n")
        body.append(NSAttributedString(attachment: sidebar))
        body.append(NSAttributedString(string: "\nmissing"))
        stack.setAttributedString(body)

        stack.prepareFloatingImages()

        #expect(stack.storage.string == "and\n\u{fffc}\nmissing")
    }

    /// The join has to happen before the chapter is encoded, or the rejoined
    /// line would be a display-only illusion that reverts on the next open.
    @Test func theRejoinedLineIsWhatGetsSaved() throws {
        let stack = PageStackView()
        let body = NSMutableAttributedString(string: "and\n")
        body.append(NSAttributedString(attachment: Self.cellBackedAttachment()))
        body.append(NSAttributedString(string: "\nmissing"))
        stack.setAttributedString(body)

        stack.prepareFloatingImages()

        let encoded = try #require(RichTextCodec.encode(stack.storage))
        let reopened = try #require(RichTextCodec.decode(encoded))
        #expect(reopened.string == "and \u{fffc}\nmissing")
    }

    /// Opening a chapter must not rewrite it. The join used to run over every
    /// stored image on every open, so an image the author had put between two
    /// paragraphs was pulled out of place each time — unreported, and saved
    /// with their next keystroke.
    @Test func openingAChapterLeavesAnImageOnItsOwnLineAlone() {
        let stack = PageStackView()
        let spy = DelegateSpy()
        stack.pageDelegate = spy
        let body = NSMutableAttributedString(string: "and\n")
        body.append(NSAttributedString(attachment: Self.cellBackedAttachment()))
        body.append(NSAttributedString(string: "\nmissing"))
        stack.setAttributedString(body)

        stack.prepareFloatingImages(joiningImageOnlyLines: false)

        #expect(stack.storage.string == "and\n\u{fffc}\nmissing")
        #expect(stack.floatingAttachment(at: 4) != nil, "still converted to a floating image")
        #expect(spy.changes == 0)
    }

    /// "Chapter One / image / first paragraph" used to become one paragraph
    /// with the heading at its front, which also put the whole paragraph in
    /// the sidebar outline as the heading's text.
    @Test func animageUnderAHeadingIsNotJoinedToIt() {
        let stack = PageStackView()
        let body = NSMutableAttributedString(
            string: "Chapter One\n", attributes: [.font: TextStyle.title.font]
        )
        body.append(NSAttributedString(attachment: Self.cellBackedAttachment()))
        body.append(NSAttributedString(
            string: "\nIt was a dark and stormy night.", attributes: [.font: TextStyle.body.font]
        ))
        stack.setAttributedString(body)

        stack.prepareFloatingImages()

        #expect(stack.storage.string == "Chapter One\n\u{fffc}\nIt was a dark and stormy night.")
    }

    /// A cell-backed attachment with zero bounds — what a Word paste and older
    /// Inkling files both produce.
    private static func cellBackedAttachment(
        size: NSSize = NSSize(width: 120, height: 80)
    ) -> NSTextAttachment {
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let attachment = NSTextAttachment()
        attachment.attachmentCell = NSTextAttachmentCell(imageCell: image)
        attachment.bounds = .zero
        return attachment
    }

    private final class DelegateSpy: NSObject, NSTextViewDelegate {
        var changes = 0
        func textDidChange(_ notification: Notification) { changes += 1 }
    }

    @Test func pagesKeepTheirDelegateAndSettingsAfterTrailingPagesAreRemoved() throws {
        // Regression: removing a text container from the shared layout manager
        // resets the text views' shared state, delegate included. A paste or
        // drop right after a chapter shrank by a page then never reached the
        // editor's textDidChange, so the image was neither floated nor saved.
        let stack = PageStackView()
        let spy = DelegateSpy()
        stack.configurePage = PageStackView.standardPageConfiguration()
        stack.pageDelegate = spy
        stack.setAttributedString(Self.filler(paragraphs: 200))
        #expect(stack.pageCount > 2)

        stack.setAttributedString(Self.filler(paragraphs: 5))
        #expect(stack.pageCount == 1)

        let page = try #require(stack.pageViews.first)
        #expect(page.delegate === spy)
        #expect(page.isEditable)
        #expect(page.importsGraphics)
        #expect(page.allowsUndo)

        page.setSelectedRange(NSRange(location: 0, length: 0))
        page.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(spy.changes == 1)
    }

    @Test func eachEditNotifiesTheDelegateExactlyOnceAsPagesComeAndGo() throws {
        let stack = PageStackView()
        let spy = DelegateSpy()
        stack.pageDelegate = spy
        var expected = 0
        for paragraphs in [200, 5, 200, 5, 60] {
            stack.setAttributedString(Self.filler(paragraphs: paragraphs))
            for page in [stack.pageViews.first, stack.pageViews.last] {
                let view = try #require(page)
                let end = stack.characterRange(ofPage: view.pageIndex).location
                view.insertText("x", replacementRange: NSRange(location: end, length: 0))
                expected += 1
                #expect(spy.changes == expected, "\(paragraphs) paragraphs, page \(view.pageIndex)")
                expected = spy.changes
            }
        }
    }

    @Test func undoRemovesAJustDroppedImage() throws {
        // Regression: the guard that stops typing from eating an image anchor
        // also refused Undo's own edit, so Undo after a drop did nothing.
        let stack = Self.makeStack(paragraphs: 200)
        let originalLength = stack.storage.length
        _ = try #require(Self.dropImage(NSSize(width: 200, height: 150), into: stack, at: 100))
        #expect(stack.storage.length == originalLength + 1)

        let undo = stack.sharedUndoManager
        if undo.groupingLevel > 0 { undo.endUndoGrouping() }
        #expect(undo.canUndo)
        undo.undo()

        #expect(stack.storage.length == originalLength)
        #expect(stack.floatingAttachment(at: 100) == nil)
    }

    @Test func handlesSitOnTheImageCorners() throws {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))

        let handles = Dictionary(uniqueKeysWithValues: stack.handleRects(for: selected.rect))
        #expect(abs(handles[.topLeft]!.midX - selected.rect.minX) < 0.5)
        #expect(abs(handles[.topLeft]!.midY - selected.rect.minY) < 0.5)
        #expect(abs(handles[.bottomRight]!.midX - selected.rect.maxX) < 0.5)
        #expect(abs(handles[.bottomRight]!.midY - selected.rect.maxY) < 0.5)
    }

    @Test func aPictureBookImageRotationRoundTripsAndMatchesPrintGeometry() throws {
        let layout = PagedEditorLayout.pictureBook
        let stack = PageStackView(pageLayout: layout)
        let page = try #require(stack.pageViews.first)
        let image = NSImage(size: NSSize(width: 240, height: 120), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let controller = RichTextController()
        controller.textView = page
        controller.insertImage(image)
        stack.prepareFloatingImages()
        stack.selectImage(at: 0, in: page)

        let undo = stack.sharedUndoManager
        if undo.groupingLevel > 0 { undo.endUndoGrouping() }
        undo.beginUndoGrouping()
        stack.rotateImage(at: 0, to: 36)
        undo.endUndoGrouping()
        let rotated = try #require(stack.selectedImageRect(in: page))
        #expect(rotated.height > 120)
        #expect(page.floatingImage(at: NSPoint(x: rotated.minX + 1, y: rotated.minY + 1)) == nil)
        #expect(page.floatingImage(at: NSPoint(x: rotated.midX, y: rotated.midY))?.location == 0)

        let data = RichTextCodec.encode(stack.storage)
        let decoded = try #require(RichTextCodec.decode(data))
        #expect(decoded.attribute(.inklingImageRotation, at: 0, effectiveRange: nil) as? Double == 36)
        let printJob = try ManuscriptPrinter.pictureBookPrintOperation(
            pages: [PrintableChapter(title: nil, bodyData: data)],
            jobTitle: "Rotation", printInfo: NSPrintInfo.shared
        )
        let printView = try #require(printJob.view as? ManuscriptPrintView)
        let footprint = try #require(printView.floatingImageFootprints(onPage: 1).first)
        #expect(abs(footprint.width - rotated.width) < 0.5)
        #expect(abs(footprint.height - rotated.height) < 0.5)
        #expect(abs(footprint.minX + layout.leftMargin - rotated.minX) < 0.5)
        #expect(abs(footprint.minY + layout.topMargin - rotated.minY) < 0.5)

        undo.undo()
        #expect(stack.floatingAttachment(at: 0)?.rotationDegrees == 0)
        undo.redo()
        #expect(stack.floatingAttachment(at: 0)?.rotationDegrees == 36)
    }

    @Test func pictureBookZoomToFitAccountsForViewportHeight() {
        #expect(PagedEditorScrollView.pictureBookFit(widthFit: 1, availableHeight: 320, sheetHeight: 640) == 0.5)
        #expect(PagedEditorScrollView.pictureBookFit(widthFit: 0.4, availableHeight: 320, sheetHeight: 640) == 0.4)
    }

    @Test func aPictureBookImageAtThePaperEdgesCanBeResizedInward() throws {
        let layout = PagedEditorLayout.pictureBook
        let stack = PageStackView(pageLayout: layout)
        let page = try #require(stack.pageViews.first)
        let image = NSImage(size: NSSize(width: 600, height: 450), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let controller = RichTextController()
        controller.textView = page
        controller.insertImage(image)
        stack.prepareFloatingImages()
        let attachment = try #require(stack.floatingAttachment(at: 0))
        stack.setImageSize(NSSize(width: layout.paperSize.width, height: layout.paperSize.width * 3 / 4), at: 0)
        stack.selectImage(at: 0, in: page)

        let rect = try #require(stack.selectedImageRect(in: page))
        #expect(rect.minX == page.bounds.minX)
        #expect(rect.maxX == page.bounds.maxX)
        let handles = stack.handleRects(for: rect)
        #expect(handles.allSatisfy { page.bounds.contains($0.1) })
        #expect(handles.count == 8)
        let handle = try #require(handles.first { $0.0 == .right }?.1)
        let press = NSPoint(x: handle.midX, y: handle.midY)
        let down = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: page.convert(press, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        page.mouseDown(with: down)
        let drag = NSPoint(x: press.x - 72, y: press.y + 100)
        page.mouseDragged(with: Self.dragEvent(drag, in: page))
        #expect(stack.endImageResize())
        #expect(abs(attachment.displaySize.width - (rect.width - 72)) < 0.01)

        stack.applyImageSettings(caption: "", followsText: false, width: 288, to: attachment)
        #expect(abs(attachment.displaySize.width - 288) < 0.01)
        #expect(abs(attachment.displaySize.height - 216) < 0.01)
        stack.halveSelectedImage(nil)
        #expect(abs(attachment.displaySize.width - 144) < 0.01)
    }

    @Test func draggingTheBottomRightHandleOutwardGrowsTheImage() throws {
        let size = NSSize(width: 200, height: 150)
        let stack = Self.stackWithImage(paragraphs: 200, at: 40, size: size)
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))

        let corner = NSPoint(x: selected.rect.maxX, y: selected.rect.maxY)
        #expect(stack.beginImageResize(
            at: corner,
            windowPoint: selected.view.convert(corner, to: nil),
            in: selected.view
        ))
        #expect(stack.continueImageResize(
            with: Self.dragEvent(NSPoint(x: corner.x + 60, y: corner.y + 45), in: selected.view),
            in: selected.view
        ))
        #expect(stack.endImageResize())

        let resized = try #require(stack.floatingAttachment(at: selected.location))
        #expect(resized.displaySize.width > size.width)
        // Aspect ratio is preserved.
        let ratio = resized.displaySize.width / resized.displaySize.height
        #expect(abs(ratio - size.width / size.height) < 0.05)
    }

    @Test func draggingTheTopLeftHandleInwardShrinksTheImage() throws {
        let size = NSSize(width: 200, height: 150)
        let stack = Self.stackWithImage(paragraphs: 200, at: 40, size: size)
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))

        let corner = NSPoint(x: selected.rect.minX, y: selected.rect.minY)
        #expect(stack.beginImageResize(
            at: corner,
            windowPoint: selected.view.convert(corner, to: nil),
            in: selected.view
        ))
        #expect(stack.continueImageResize(
            with: Self.dragEvent(NSPoint(x: corner.x + 50, y: corner.y + 38), in: selected.view),
            in: selected.view
        ))
        #expect(stack.endImageResize())

        let resized = try #require(stack.floatingAttachment(at: selected.location))
        #expect(resized.displaySize.width < size.width)
        let resizedRect = try #require(stack.selectedImageRect(in: selected.view))
        #expect(abs(resizedRect.maxX - selected.rect.maxX) < 0.5)
        #expect(abs(resizedRect.maxY - selected.rect.maxY) < 0.5)
    }

    @Test func preparingAnAlreadyFloatingImageDoesNotRelayoutTheChapter() {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let before = stack.floatingLayoutRebuildCount

        stack.prepareFloatingImages()

        #expect(stack.floatingLayoutRebuildCount == before)
    }

    @Test func resizingNeverExceedsTheColumnOrCollapsesTheImage() throws {
        let layout = PagedEditorLayout.letter
        let stack = Self.stackWithImage(
            paragraphs: 200, at: 40, size: NSSize(width: 200, height: 150)
        )
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))
        let corner = NSPoint(x: selected.rect.maxX, y: selected.rect.maxY)

        // Way too big.
        #expect(stack.beginImageResize(
            at: corner,
            windowPoint: selected.view.convert(corner, to: nil),
            in: selected.view
        ))
        _ = stack.continueImageResize(
            with: Self.dragEvent(NSPoint(x: corner.x + 5_000, y: corner.y + 5_000), in: selected.view),
            in: selected.view
        )
        _ = stack.endImageResize()
        var size = try #require(stack.floatingAttachment(at: selected.location)).displaySize
        #expect(size.width <= layout.contentWidth + 0.5)

        // Way too small.
        let now = try #require(stack.selectedImageRect(in: selected.view))
        let corner2 = NSPoint(x: now.maxX, y: now.maxY)
        #expect(stack.beginImageResize(
            at: corner2,
            windowPoint: selected.view.convert(corner2, to: nil),
            in: selected.view
        ))
        _ = stack.continueImageResize(
            with: Self.dragEvent(NSPoint(x: corner2.x - 5_000, y: corner2.y - 5_000), in: selected.view),
            in: selected.view
        )
        _ = stack.endImageResize()
        size = try #require(stack.floatingAttachment(at: selected.location)).displaySize
        #expect(size.width >= 32 - 0.5)
    }

    @Test func resizingUpdatesTheExclusionSoTextRewraps() throws {
        let stack = Self.stackWithImage(
            paragraphs: 200, at: 40, size: NSSize(width: 120, height: 90)
        )
        let selected = try #require(Self.selectImage(in: stack, onPage: 0))
        let before = try #require(
            selected.view.textContainer?.exclusionPaths.first?.bounds.width
        )

        let corner = NSPoint(x: selected.rect.maxX, y: selected.rect.maxY)
        #expect(stack.beginImageResize(
            at: corner,
            windowPoint: selected.view.convert(corner, to: nil),
            in: selected.view
        ))
        _ = stack.continueImageResize(
            with: Self.dragEvent(NSPoint(x: corner.x + 120, y: corner.y + 90), in: selected.view),
            in: selected.view
        )
        _ = stack.endImageResize()

        let after = try #require(
            selected.view.textContainer?.exclusionPaths.first?.bounds.width
        )
        #expect(after > before)
    }

    @Test func pressingAwayFromAnImageClearsTheSelection() throws {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        _ = try #require(Self.selectImage(in: stack, onPage: 0))
        #expect(stack.selectedImageLocation != nil)

        stack.clearImageSelection()

        #expect(stack.selectedImageLocation == nil)
        #expect(stack.selectedImageRect(in: stack.pageViews[0]) == nil)
    }

    @Test func pressingAHandleWithNothingSelectedDoesNotResize() {
        let stack = Self.stackWithImage(paragraphs: 200, at: 40)
        let pageView = stack.pageViews[0]
        let rect = pageView.viewRect(forFloating: pageView.floatingImages[0].rect)

        // No selection yet, so the corner is not a handle.
        let corner = NSPoint(x: rect.maxX, y: rect.maxY)
        #expect(stack.beginImageResize(
            at: corner,
            windowPoint: pageView.convert(corner, to: nil),
            in: pageView
        ) == false)
        #expect(stack.resizeSession == nil)
    }

    // MARK: - Milestone 3: sidebars

    /// `alignedRight: false` places the box against the left content edge, which
    /// leaves room to widen it — a right-aligned box is already at its maximum
    /// width, since the box may not extend past the column.
    private static func stackWithSidebar(
        paragraphs: Int,
        page: Int,
        at location: Int = 40,
        alignedRight: Bool = true
    ) -> PageStackView {
        let stack = PageStackView()
        stack.setAttributedString(filler(paragraphs: paragraphs))

        let layout = PagedEditorLayout.letter
        let x = alignedRight
            ? layout.leftMargin + layout.contentWidth - SidebarStyle.defaultWidth
            : layout.leftMargin
        let sidebar = SidebarAttachment(
            contentData: nil,
            width: SidebarStyle.defaultWidth,
            position: FloatingImagePosition(
                page: page,
                origin: CGPoint(x: x, y: layout.topMargin)
            ),
            contentHeight: SidebarStyle.minContentHeight
        )
        stack.storage.insert(
            NSAttributedString(attachment: sidebar),
            at: min(location, stack.storage.length)
        )
        stack.prepareSidebars()

        // Host in a window so the child editors have somewhere to live.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 1100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = stack
        stack.rebuildFloatingImageLayout()
        return stack
    }

    @Test func aSidebarIsHostedByThePageItSitsOn() throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 2)

        let id = try #require(stack.sidebarAttachments.keys.first)
        let view = try #require(stack.sidebarViews[id])
        // The child editor is a subview of page 2, not of the stack, so it
        // scrolls and clips with its page.
        #expect(view.superview === stack.pageViews[2])
        #expect(stack.sidebarPlacements[id]?.page == 2)
    }

    @Test func aSidebarExcludesOnItsOwnPageOnly() throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 2)
        let layout = PagedEditorLayout.letter

        #expect(stack.pageViews[2].textContainer?.exclusionPaths.count == 1)
        for (index, view) in stack.pageViews.enumerated() where index != 2 {
            #expect(view.textContainer?.exclusionPaths.isEmpty == true)
        }
        // And the exclusion is page-local, like an image's.
        let path = try #require(stack.pageViews[2].textContainer?.exclusionPaths.first)
        #expect(path.bounds.height < layout.pageStride)
    }

    @Test func textWrapsToTheLeftOfARightHandSidebar() throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 2)
        let manager = stack.sharedLayoutManager
        let container = try #require(stack.pageViews[2].textContainer)
        let id = try #require(stack.sidebarAttachments.keys.first)
        // Use the box's real rect — it's only as tall as its content, so a
        // fixed Y cutoff would sample lines below it that are free to run full
        // width.
        let box = try #require(stack.sidebarPlacements[id]).rect

        var checked = false
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) {
            _, usedRect, _, _, _ in
            guard usedRect.midY > box.minY, usedRect.midY < box.maxY else { return }
            guard usedRect.width > 1 else { return }
            checked = true
            #expect(usedRect.maxX <= box.minX + 0.5)
        }
        #expect(checked)
    }

    @Test func draggingASidebarOntoAnotherPageRehomesItsChildView() throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 1)
        let id = try #require(stack.sidebarAttachments.keys.first)
        let located = try #require(stack.sidebarViewRect(id))

        // Press inside the box, then drag to page 3.
        let press = NSPoint(x: located.rect.midX, y: located.rect.midY)
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: located.view.convert(press, to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: stack.window?.windowNumber ?? 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
        #expect(stack.handleSidebarMouseDown(at: press, in: located.view, event: event))

        let target = stack.paperFrame(forPage: 3)
        #expect(stack.continueSidebarDrag(
            with: Self.dragEvent(NSPoint(x: target.midX, y: target.midY), in: stack)
        ))
        #expect(stack.endSidebarDrag())

        #expect(stack.sidebarAttachments[id]?.position?.page == 3)
        #expect(stack.sidebarPlacements[id]?.page == 3)
        #expect(stack.sidebarViews[id]?.superview === stack.pageViews[3])
        #expect(stack.pageViews[1].textContainer?.exclusionPaths.isEmpty == true)
        #expect(stack.pageViews[3].textContainer?.exclusionPaths.count == 1)
    }

    @Test func resizingASidebarWidensItsExclusion() throws {
        // Left-aligned, so there is column room to grow into.
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 1, alignedRight: false)
        let id = try #require(stack.sidebarAttachments.keys.first)
        let located = try #require(stack.sidebarViewRect(id))
        let startWidth = try #require(stack.sidebarAttachments[id]).width
        let startExclusion = try #require(
            stack.pageViews[1].textContainer?.exclusionPaths.first?.bounds.width
        )

        // Select it, then grab the bottom-right handle and drag outward.
        stack.selectedSidebar = id
        let handle = stack.sidebarResizeHandleRect(located.rect)
        let press = NSPoint(x: handle.midX, y: handle.midY)
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: located.view.convert(press, to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: stack.window?.windowNumber ?? 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
        #expect(stack.handleSidebarMouseDown(at: press, in: located.view, event: event))
        #expect(stack.continueSidebarDrag(
            with: Self.dragEvent(NSPoint(x: press.x + 60, y: press.y), in: located.view)
        ))
        #expect(stack.endSidebarDrag())

        #expect(try #require(stack.sidebarAttachments[id]).width > startWidth)
        let endExclusion = try #require(
            stack.pageViews[1].textContainer?.exclusionPaths.first?.bounds.width
        )
        #expect(endExclusion > startExclusion)
    }

    @Test func aRightAlignedSidebarCannotBeWidenedPastTheColumn() throws {
        let layout = PagedEditorLayout.letter
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 1)
        let id = try #require(stack.sidebarAttachments.keys.first)
        let located = try #require(stack.sidebarViewRect(id))
        stack.selectedSidebar = id

        let handle = stack.sidebarResizeHandleRect(located.rect)
        let press = NSPoint(x: handle.midX, y: handle.midY)
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: located.view.convert(press, to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: stack.window?.windowNumber ?? 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!
        #expect(stack.handleSidebarMouseDown(at: press, in: located.view, event: event))
        _ = stack.continueSidebarDrag(
            with: Self.dragEvent(NSPoint(x: press.x + 400, y: press.y), in: located.view)
        )
        _ = stack.endSidebarDrag()

        // Its left edge is fixed, so it can never extend past the right margin.
        let sidebar = try #require(stack.sidebarAttachments[id])
        let leftInColumn = (sidebar.position?.origin.x ?? 0) - layout.leftMargin
        #expect(leftInColumn + sidebar.width <= layout.contentWidth + 0.5)
    }

    @Test func removingASidebarsAnchorDropsItsChildView() throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 1)
        let id = try #require(stack.sidebarAttachments.keys.first)
        #expect(stack.sidebarViews[id] != nil)

        // Delete the whole text, anchor included.
        stack.storage.replaceCharacters(
            in: NSRange(location: 0, length: stack.storage.length), with: "Nothing left."
        )
        stack.rebuildFloatingImageLayout()

        #expect(stack.sidebarViews[id] == nil)
        #expect(stack.sidebarAttachments.isEmpty)
        #expect(stack.pageViews.allSatisfy { $0.textContainer?.exclusionPaths.isEmpty == true })
    }

    // MARK: - Milestone 3: callouts
    //
    // Callout chrome is drawn by the shared CalloutLayoutManager. Each
    // container is exactly one page, in the editor as in the printer, so a
    // callout is bounded to its page with no page-grouping logic.

    /// A callout crossing a page break draws one box per page, labelled only
    /// on the page where it starts — and a redraw of part of a page draws the
    /// same box as a redraw of the whole page.
    @Test func aCalloutCrossingAPageBreakIsLabelledOnlyWhereItStarts() throws {
        let stack = PageStackView()
        stack.setAttributedString(Self.filler(paragraphs: 200))
        let boundary = NSMaxRange(Self.characterRange(ofPage: 0, in: stack))
        let calloutRange = NSRange(location: max(0, boundary - 150), length: 300)
        stack.storage.addAttribute(.inklingCallout, value: CalloutKind.note.rawValue, range: calloutRange)
        stack.rebuildPages()

        // Asks for the boxes rather than drawing them: drawing into a
        // graphics context here, while other suites draw in parallel, stalled
        // the whole test run.
        let manager = stack.sharedLayoutManager
        let page0 = manager.glyphRange(for: try #require(stack.pageViews[0].textContainer))
        let page1 = manager.glyphRange(for: try #require(stack.pageViews[1].textContainer))

        let first = manager.calloutBoxes(forGlyphRange: page0)
        let second = manager.calloutBoxes(forGlyphRange: page1)
        #expect(first.map(\.showsLabel) == [true])
        #expect(second.map(\.showsLabel) == [false])

        // Redraw only the last few lines of page 1's share of the callout.
        let calloutGlyphs = manager.glyphRange(forCharacterRange: calloutRange, actualCharacterRange: nil)
        let tail = NSRange(location: NSMaxRange(calloutGlyphs) - 20, length: 20)
        #expect(manager.calloutBoxes(forGlyphRange: tail) == second)
    }

    /// Where a callout breaks across pages, each page's share of the box stays
    /// inside that page's text area. The continuation used to reserve room for
    /// the label it doesn't draw, plus padding, starting 26pt up in the top
    /// margin — on screen and on paper, which draws with the same manager.
    @Test func aCalloutCrossingAPageBreakStaysInsideEachPagesTextArea() throws {
        let stack = PageStackView()
        stack.setAttributedString(Self.filler(paragraphs: 200))
        let boundary = NSMaxRange(Self.characterRange(ofPage: 0, in: stack))
        let calloutRange = NSRange(location: max(0, boundary - 150), length: 300)
        stack.storage.addAttribute(.inklingCallout, value: CalloutKind.note.rawValue, range: calloutRange)
        stack.rebuildPages()

        let manager = stack.sharedLayoutManager
        let container0 = try #require(stack.pageViews[0].textContainer)
        let container1 = try #require(stack.pageViews[1].textContainer)
        let first = try #require(manager.calloutBoxes(forGlyphRange: manager.glyphRange(for: container0)).first)
        let second = try #require(manager.calloutBoxes(forGlyphRange: manager.glyphRange(for: container1)).first)

        #expect(first.rect.maxY <= container0.size.height, "\(first.rect) in \(container0.size)")
        #expect(second.rect.minY >= 0, "\(second.rect)")
        // ...while the start of the box keeps the room above for its label.
        let firstLine = manager.lineFragmentUsedRect(
            forGlyphAt: manager.glyphIndexForCharacter(at: calloutRange.location), effectiveRange: nil
        )
        #expect(first.rect.minY == firstLine.minY - CalloutStyling.innerVerticalPad - CalloutStyling.labelHeight)
    }

    /// A callout that begins at the top of a page still keeps its box, label
    /// included, inside that page's text area.
    @Test func aCalloutStartingAtTheTopOfAPageStaysInsideIt() throws {
        let stack = PageStackView()
        stack.setAttributedString(Self.filler(paragraphs: 200))
        let pageStart = Self.characterRange(ofPage: 1, in: stack).location
        let paragraph = (stack.storage.string as NSString).paragraphRange(for: NSRange(location: pageStart, length: 0))
        CalloutStyling.apply(.note, to: stack.storage, range: paragraph)
        stack.rebuildPages()

        let manager = stack.sharedLayoutManager
        let calloutGlyph = manager.glyphIndexForCharacter(at: paragraph.location)
        let container = try #require(manager.textContainer(forGlyphAt: calloutGlyph, effectiveRange: nil))
        let box = try #require(manager.calloutBoxes(forGlyphRange: manager.glyphRange(for: container)).first {
            $0.showsLabel
        })
        #expect(box.rect.minY >= 0, "\(box.rect)")
    }

    @Test func aCalloutSpanningAPageBreakStaysLaidOutOnBothPages() throws {
        let stack = PageStackView()
        let text = NSMutableAttributedString(attributedString: Self.filler(paragraphs: 200))
        stack.setAttributedString(text)

        // Find a paragraph range straddling the first page break and mark it.
        let firstPage = Self.characterRange(ofPage: 0, in: stack)
        let boundary = NSMaxRange(firstPage)
        let calloutRange = NSRange(location: max(0, boundary - 150), length: 300)
        stack.storage.addAttribute(
            .inklingCallout, value: CalloutKind.note.rawValue, range: calloutRange
        )
        stack.rebuildPages()

        // The callout's glyphs must still be distributed across both pages —
        // marking a callout must not disturb pagination or drop text.
        let manager = stack.sharedLayoutManager
        let glyphs = manager.glyphRange(forCharacterRange: calloutRange, actualCharacterRange: nil)
        let page0 = manager.glyphRange(for: try #require(stack.pageViews[0].textContainer))
        let page1 = manager.glyphRange(for: try #require(stack.pageViews[1].textContainer))
        #expect(NSIntersectionRange(glyphs, page0).length > 0)
        #expect(NSIntersectionRange(glyphs, page1).length > 0)

        var laidOut = 0
        for view in stack.pageViews {
            laidOut += manager.glyphRange(for: view.textContainer!).length
        }
        #expect(laidOut == manager.numberOfGlyphs)
    }

    // MARK: - Milestone 4: parity polish

    /// Hosts the stack in a scrolling canvas, as the real editor does.
    ///
    /// `width` matters: PagedEditorScrollView fits the paper to the viewport, so
    /// a viewport wider than the canvas runs at magnification 1 while a narrower
    /// one — the normal case in the app, where the editor pane is narrower than
    /// a page — runs magnified. Scrolling maths differs between the two.
    private static func inCanvas(
        _ stack: PageStackView, width: CGFloat = 800
    ) -> PagedEditorScrollView {
        let scrollView = PagedEditorScrollView(canvasWidth: stack.canvasWidth)
        scrollView.frame = NSRect(x: 0, y: 0, width: width, height: 600)
        scrollView.documentView = stack
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        return scrollView
    }

    /// Same, under the magnification the real editor runs at — magnification was
    /// the other candidate explanation for the find bug, and is also ruled out.
    @Test func findRevealsAMatchOnALaterPageEvenWhenMagnified() throws {
        let stack = Self.makeStack(paragraphs: 200)
        // Narrower than the canvas, so the page is scaled down to fit — what
        // happens whenever the editor pane is narrower than a sheet of paper.
        let scrollView = Self.inCanvas(stack, width: 400)
        #expect(scrollView.magnification < 1)
        #expect(stack.pageCount > 3)

        let target = Self.characterRange(ofPage: 3, in: stack)
        let match = NSRange(location: target.location + 20, length: 6)
        stack.pageViews[0].scrollRangeToVisible(match)

        let rect = try #require(stack.rect(forCharacterRange: match))
        let visible = scrollView.contentView.bounds
        #expect(rect.midY >= visible.minY, "match above viewport")
        #expect(rect.midY <= visible.maxY, "match below viewport")
    }

    @Test func allPageViewsShareOneUndoStack() {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 1)

        // Each NSTextView would otherwise resolve its own through the responder
        // chain, so an edit on page 3 could land on a different stack than one
        // on page 1 — and the image/sidebar gestures on a third.
        for view in stack.pageViews {
            #expect(view.undoManager === stack.sharedUndoManager)
        }
    }

    @Test func replacingTheDocumentClearsTypingUndoActionsFromThePreviousContent() {
        let stack = PageStackView()
        stack.setAttributedString(NSAttributedString(string: "A"))
        let page = stack.pageViews[0]
        page.setSelectedRange(NSRange(location: 1, length: 0))
        page.insertText(" much longer first chapter", replacementRange: page.selectedRange())
        #expect(stack.sharedUndoManager.canUndo)

        stack.setAttributedString(NSAttributedString(string: "B"))

        // Retaining NSTextView's range-based typing action here makes the next
        // Undo target the replacement storage and can raise NSRangeException.
        #expect(!stack.sharedUndoManager.canUndo)
    }

    @Test func continuousEditorClearsTypingUndoActionsWhenReplacingItsDocument() throws {
        let scrollView = ContinuousTextView.makeScrollView()
        let textView = try #require(scrollView.documentView as? ContinuousTextView)
        textView.replaceDocument(with: NSAttributedString(string: "A"))
        textView.setSelectedRange(NSRange(location: 1, length: 0))
        textView.insertText(" much longer first note", replacementRange: textView.selectedRange())
        #expect(textView.undoManager?.canUndo == true)

        textView.replaceDocument(with: NSAttributedString(string: "B"))

        #expect(textView.undoManager?.canUndo == false)
    }

    @Test func everyPageGetsTheEditorConfigurationIncludingNewOnes() {
        let stack = PageStackView()
        stack.configurePage = { $0.isContinuousSpellCheckingEnabled = true }
        stack.setAttributedString(Self.filler(paragraphs: 2))
        #expect(stack.pageCount == 1)

        // Grow to several pages; the pages created by repagination must be
        // configured too, not just the ones present when the closure was set.
        stack.setAttributedString(Self.filler(paragraphs: 200))
        #expect(stack.pageCount > 1)
        let allConfigured = stack.pageViews.allSatisfy { $0.isContinuousSpellCheckingEnabled }
        #expect(allConfigured)
    }

    @Test func scrollingToARangeOnALaterPageSelectsItThere() throws {
        let stack = Self.makeStack(paragraphs: 200)
        _ = Self.inCanvas(stack)
        #expect(stack.pageCount > 2)

        let thirdPage = Self.characterRange(ofPage: 2, in: stack)
        let target = NSRange(location: thirdPage.location + 10, length: 5)
        stack.scroll(toCharacterRange: target)

        #expect(stack.pageViews[0].selectedRange() == target)
        #expect(stack.focusedPageView === stack.pageViews[2])
    }

    @Test func scrollingToARangeBringsItIntoTheViewport() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let scrollView = Self.inCanvas(stack)
        #expect(stack.pageCount > 2)

        let thirdPage = Self.characterRange(ofPage: 2, in: stack)
        stack.scroll(toCharacterRange: NSRange(location: thirdPage.location + 10, length: 5))

        let caret = try #require(stack.caretRectInStack())
        let visible = scrollView.contentView.bounds
        #expect(caret.midY >= visible.minY - 0.5)
        #expect(caret.midY <= visible.maxY + 0.5)
    }

    @Test func typewriterScrollingPinsTheCaretAtTheAnchorFraction() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let scrollView = Self.inCanvas(stack)
        stack.isTypewriterScrollingEnabled = true

        // Put the caret well down the document so there is room to scroll.
        let page = Self.characterRange(ofPage: 3, in: stack)
        stack.pageViews[0].setSelectedRange(NSRange(location: page.location + 20, length: 0))
        stack.scrollCaretToTypewriterPosition()

        let caret = try #require(stack.caretRectInStack())
        let visible = scrollView.contentView.bounds
        let fraction = (caret.midY - visible.minY) / visible.height
        #expect(abs(fraction - PageStackView.typewriterAnchorFraction) < 0.02)
    }

    /// Re-centering on a click slid the text under the pointer between the two
    /// halves of a double-click, so the second click landed on a different line
    /// and selected the wrong word — the page "bounced" and a word could only be
    /// selected by dragging. A click leaves the view where it is; the caret's
    /// line is pinned again once the author types.
    @Test func clickingWithTypewriterScrollingOnDoesNotScroll() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let scrollView = Self.inCanvas(stack)
        stack.isTypewriterScrollingEnabled = true
        let window = try #require(scrollView.window)
        window.makeKeyAndOrderFront(nil)

        // Scroll to a page well down the document, then click near the top of
        // the viewport — far from the anchor line, so a re-center would move.
        let page = Self.characterRange(ofPage: 3, in: stack)
        stack.revealCharacterRange(NSRange(location: page.location, length: 1))
        let before = scrollView.contentView.bounds.origin.y
        let target = try #require(stack.rect(forCharacterRange: NSRange(location: page.location + 2, length: 1)))
        let point = NSPoint(x: target.midX, y: target.midY)
        let view = try #require(stack.pageViews.first { $0.frame.contains(point) })
        _ = window.makeFirstResponder(view)

        func mouse(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(
                with: type,
                location: stack.convert(point, to: nil),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            )!
        }
        window.postEvent(mouse(.leftMouseUp), atStart: false)
        view.mouseDown(with: mouse(.leftMouseDown))

        #expect(abs(view.selectedRange().location - (page.location + 2)) <= 1, "the click placed the caret")
        #expect(abs(scrollView.contentView.bounds.origin.y - before) < 0.5)
    }

    /// Typing still pins the caret: only the click is exempt.
    @Test func typingWithTypewriterScrollingOnStillPinsTheCaret() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let scrollView = Self.inCanvas(stack)
        stack.isTypewriterScrollingEnabled = true

        let page = Self.characterRange(ofPage: 3, in: stack)
        stack.pageViews[0].setSelectedRange(NSRange(location: page.location + 20, length: 0))
        stack.pageViews[0].insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))

        let caret = try #require(stack.caretRectInStack())
        let visible = scrollView.contentView.bounds
        let fraction = (caret.midY - visible.minY) / visible.height
        #expect(abs(fraction - PageStackView.typewriterAnchorFraction) < 0.02)
    }

    @Test func typewriterScrollingDoesNothingWhenDisabled() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let scrollView = Self.inCanvas(stack)
        stack.isTypewriterScrollingEnabled = false
        let before = scrollView.contentView.bounds.origin.y

        let page = Self.characterRange(ofPage: 3, in: stack)
        stack.pageViews[0].setSelectedRange(NSRange(location: page.location + 20, length: 0))
        stack.scrollCaretToTypewriterPosition()

        #expect(abs(scrollView.contentView.bounds.origin.y - before) < 0.5)
    }

    @Test func theCaretRectIsResolvedEvenForAnEmptyDocument() throws {
        let stack = PageStackView()
        _ = Self.inCanvas(stack)

        let caret = try #require(stack.caretRectInStack())
        // Inside page 1's text column, not at the very top of the paper.
        #expect(caret.minY >= PagedEditorLayout.letter.topMargin - 0.5)
    }

    /// Plan §4: the printer already lays one container per page, and the editor
    /// now does the same, so their page counts should agree — this is the
    /// property that used to require two independent implementations to match.
    @Test func pageStackAndPrinterAgreeOnPageCount() throws {
        // Letter minus 1" margins — what ManuscriptPrinter hands the print view,
        // and the content band the page stack lays into.
        let printPageSize = NSSize(width: 612 - 144, height: 792 - 144)
        let body = NSAttributedString(
            string: String(
                repeating: "A comfortably long manuscript line that wraps across the printable page. ",
                count: 300
            ),
            attributes: [.font: NSFont.systemFont(ofSize: 14)]
        )
        let data = try #require(
            body.rtf(from: NSRange(location: 0, length: body.length), documentAttributes: [:])
        )

        let stack = PageStackView()
        stack.setAttributedString(body)

        let printView = ManuscriptPrintView(
            chapters: [PrintableChapter(title: "Ch 0", bodyData: data)],
            pageSize: printPageSize
        )

        // The printer adds chrome the editor doesn't (a chapter title block), so
        // allow a page of slack — the same tolerance the existing editor/print
        // agreement test uses per chapter.
        #expect(
            abs(stack.pageCount - printView.pageCount) <= 1,
            "stack=\(stack.pageCount) print=\(printView.pageCount)"
        )
    }

    /// The find bar searches its client text view's `string`. Because every page
    /// view shares one storage, that string is the whole chapter rather than the
    /// page's slice — which is what lets a find started on page 1 match text on
    /// page 5 and select it there.
    @Test func eachPageViewSeesTheWholeDocumentNotJustItsOwnPage() throws {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 2)

        let whole = stack.storage.string
        for view in stack.pageViews {
            #expect(view.string == whole)
        }

        // A match found late in the document resolves onto its real page.
        let needle = "Paragraph 180."
        let found = (whole as NSString).range(of: needle)
        #expect(found.location != NSNotFound)
        let host = try #require(stack.pageView(forCharacterIndex: found.location))
        #expect(host !== stack.pageViews[0])
        stack.scroll(toCharacterRange: found)
        #expect(stack.focusedPageView === host)
    }

    // MARK: - Regressions

    /// `NSTextView.font` restyles the whole storage, and `configurePage` runs
    /// for every page appended by repagination — long after the chapter loads.
    /// Setting the body font there reset every Title/Heading run to body each
    /// time the document grew a page.
    @Test func headingStylesSurviveThePagesAddedByRepagination() throws {
        let heading = NSFont.boldSystemFont(ofSize: 24)
        let text = NSMutableAttributedString(
            string: "Chapter One\n", attributes: [.font: heading]
        )
        text.append(Self.filler(paragraphs: 200))

        let stack = PageStackView()
        // The real configuration the editor installs, not a stand-in — the bug
        // lived inside that closure, so a hand-rolled one would not catch it.
        stack.configurePage = PageStackView.standardPageConfiguration()
        stack.setAttributedString(text)
        #expect(stack.pageCount > 1)

        let font = try #require(
            stack.storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )
        #expect(font.pointSize == 24)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
    }

    @Test func aMixOfStylesSurvivesRepeatedRepagination() throws {
        let title = NSFont.boldSystemFont(ofSize: 28)
        let body = NSFont.systemFont(ofSize: 12)
        let text = NSMutableAttributedString(string: "Title\n", attributes: [.font: title])
        text.append(NSAttributedString(string: "Body text.\n", attributes: [.font: body]))
        text.append(Self.filler(paragraphs: 50))

        let stack = PageStackView()
        stack.configurePage = PageStackView.standardPageConfiguration()
        stack.setAttributedString(text)

        // Grow and shrink repeatedly; styling must be untouched throughout.
        for count in [200, 20, 300] {
            let more = NSMutableAttributedString(attributedString: text)
            more.append(Self.filler(paragraphs: count))
            stack.setAttributedString(more)

            let titleFont = try #require(
                stack.storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            )
            #expect(titleFont.pointSize == 28)
        }
    }

    /// Typing in a sidebar used to relayout the whole chapter twice per
    /// keystroke. Only a change to the box's height affects how body text wraps.
    @Test func typingInASidebarWithoutResizingItDoesNotRelayoutTheChapter() throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 1)
        let id = try #require(stack.sidebarAttachments.keys.first)
        let view = try #require(stack.sidebarViews[id])
        let sidebar = try #require(stack.sidebarAttachments[id])

        // Match the attachment's recorded height to the view's, as a settled
        // layout would.
        sidebar.contentHeight = view.fittingTextHeight()
        let before = stack.floatingLayoutRebuildCount

        // A few characters that fit on the box's existing line.
        view.onEdited?()
        view.onEdited?()
        view.onEdited?()

        #expect(stack.floatingLayoutRebuildCount == before)
    }

    @Test func typingThatGrowsASidebarDoesRelayoutTheChapter() async throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 1)
        let id = try #require(stack.sidebarAttachments.keys.first)
        let view = try #require(stack.sidebarViews[id])
        let sidebar = try #require(stack.sidebarAttachments[id])
        let before = stack.floatingLayoutRebuildCount

        // Pretend the box got taller than its recorded height.
        sidebar.contentHeight = view.fittingTextHeight() - 40
        view.onEdited?()
        await Self.settle()

        #expect(stack.floatingLayoutRebuildCount > before)
    }

    @Test func aBurstOfSidebarGrowthCoalescesIntoOneRelayout() async throws {
        let stack = Self.stackWithSidebar(paragraphs: 200, page: 1)
        let id = try #require(stack.sidebarAttachments.keys.first)
        let view = try #require(stack.sidebarViews[id])
        let sidebar = try #require(stack.sidebarAttachments[id])
        let before = stack.floatingLayoutRebuildCount

        // Five height-changing edits in one run-loop pass.
        for _ in 0..<5 {
            sidebar.contentHeight = view.fittingTextHeight() - 40
            view.onEdited?()
        }
        await Self.settle()

        #expect(stack.floatingLayoutRebuildCount - before == 1)
    }

    // MARK: - Word-import-shaped images
    //
    // WordDocumentImporter creates plain attachments with no fixed Inkling
    // position. Inline images use the anchor-relative float path; anchored Word
    // images add a relative placement hint until the user moves or resizes them.

    /// Inserts un-placed attachments (what an import produces) at several
    /// mid-paragraph anchors spread through a long chapter.
    private static func stackWithImportedImages(
        size: NSSize = NSSize(width: 200, height: 150),
        anchors: [Int]
    ) -> PageStackView {
        let text = NSMutableAttributedString(attributedString: filler(paragraphs: 200))
        for location in anchors.sorted(by: >) {
            let attachment = NSTextAttachment()
            attachment.image = image(size)
            attachment.bounds = NSRect(origin: .zero, size: size)
            text.insert(
                NSAttributedString(attachment: attachment),
                at: min(location, text.length)
            )
        }
        let stack = PageStackView()
        stack.setAttributedString(text)
        stack.prepareFloatingImages()
        return stack
    }

    /// Inserts un-placed attachments carrying a Word-style paragraph-relative
    /// anchor at the *start* of the given filler paragraphs — the shape a real
    /// `.docx` import produces.
    private static func stackWithAnchoredWordImages(
        size: NSSize,
        atParagraphs paragraphIndices: [Int],
        paragraphs: Int = 200
    ) -> PageStackView {
        let text = NSMutableAttributedString(attributedString: filler(paragraphs: paragraphs))
        let hint = ImportedImagePlacementHint(
            horizontalReference: .column,
            horizontalAlignment: nil,
            horizontalOffset: 0,
            verticalReference: .paragraph,
            verticalAlignment: nil,
            verticalOffset: 0
        )

        var starts: [Int] = []
        (text.string as NSString).enumerateSubstrings(
            in: NSRange(location: 0, length: text.length), options: .byParagraphs
        ) { _, _, enclosing, _ in starts.append(enclosing.location) }

        // Descending, so an insertion never shifts a start we haven't used yet.
        for index in paragraphIndices.sorted(by: >) where index < starts.count {
            let attachment = NSTextAttachment()
            attachment.image = image(size)
            attachment.bounds = NSRect(origin: .zero, size: size)
            let piece = NSMutableAttributedString(attachment: attachment)
            piece.addAttribute(
                .inklingImportedImagePlacementHint,
                value: hint,
                range: NSRange(location: 0, length: piece.length)
            )
            text.insert(piece, at: starts[index])
        }

        let stack = PageStackView()
        stack.setAttributedString(text)
        stack.prepareFloatingImages()
        return stack
    }

    /// Each image's exclusion pushes the following text down, so measuring
    /// every image against one unwrapped baseline strands the later ones pages
    /// before the paragraph that introduces them. A real eight-image chapter
    /// drifted two full pages by the end.
    @Test func importedImagesDoNotDriftPagesAheadOfTheirParagraph() throws {
        let stack = Self.stackWithAnchoredWordImages(
            size: NSSize(width: 460, height: 200),
            atParagraphs: [20, 50, 80, 110, 140]
        )
        let manager = stack.sharedLayoutManager

        var pagesEarly: [Int] = []
        stack.storage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: stack.storage.length)
        ) { value, range, _ in
            guard value is FloatingImageAttachment,
                  let imagePage = stack.pageViews.firstIndex(where: { view in
                      view.floatingImages.contains { $0.location == range.location }
                  })
            else { return }

            let glyph = manager.glyphRange(
                forCharacterRange: NSRange(location: range.location, length: 1),
                actualCharacterRange: nil
            ).location
            guard let container = manager.textContainer(forGlyphAt: glyph, effectiveRange: nil),
                  let textPage = stack.pageViews.firstIndex(where: { $0.textContainer === container })
            else { return }
            pagesEarly.append(textPage - imagePage)
        }

        #expect(pagesEarly.count == 5)
        // A full-width image legitimately pushes its own paragraph onto the next
        // page, so one is fine. Two or more means the drift is back.
        #expect(pagesEarly.allSatisfy { $0 <= 1 })
    }

    /// The imported-hint path used to skip the fits-on-its-page rule that
    /// un-hinted images already had, so a tall image anchored low on a page
    /// hung off the bottom edge *and* shoved its own paragraph forward.
    @Test func noImportedImageIsDrawnPastItsPagesBottomEdge() throws {
        let stack = Self.stackWithAnchoredWordImages(
            size: NSSize(width: 300, height: 260),
            atParagraphs: [17, 34, 51, 68, 85, 102, 119]
        )
        let contentHeight = PagedEditorLayout.letter.contentHeight

        var drawn = 0
        for view in stack.pageViews {
            for item in view.floatingImages {
                drawn += 1
                #expect(item.rect.maxY <= contentHeight + 0.5)
            }
        }
        #expect(drawn == 7)
    }

    /// The sidebar's off-screen page count and the on-screen editor must agree.
    /// They used to be computed by two different editors with independent
    /// floating-image placement, and once the placement sweep was fixed in only
    /// one of them a real chapter measured 22 pages in the sidebar and 23 in the
    /// editor.
    ///
    /// Note this is a weaker guard than it looks: the real guarantee is
    /// structural — both now run the same code, so they cannot disagree. I could
    /// not build a synthetic chapter that reproduced the original 22/23 split,
    /// so this would not have caught it. It does catch the counter being
    /// re-pointed at a differently-behaving implementation.
    @Test func offScreenPageCountMatchesTheLiveEditor() throws {
        let text = NSMutableAttributedString(attributedString: Self.filler(paragraphs: 260))
        // Word-imported images specifically: it is the imported-anchor path that
        // the two editors resolve differently.
        let hint = ImportedImagePlacementHint(
            horizontalReference: .column,
            horizontalAlignment: nil,
            horizontalOffset: 0,
            verticalReference: .paragraph,
            verticalAlignment: nil,
            verticalOffset: 0
        )
        for location in [15_000, 13_000, 11_000, 9_000, 7_000, 5_000, 3_000, 900] {
            let size = NSSize(width: 300, height: 320)
            let attachment = NSTextAttachment()
            attachment.image = Self.image(size)
            attachment.bounds = NSRect(origin: .zero, size: size)
            let piece = NSMutableAttributedString(attachment: attachment)
            piece.addAttribute(
                .inklingImportedImagePlacementHint, value: hint,
                range: NSRange(location: 0, length: piece.length)
            )
            text.insert(piece, at: min(location, text.length))
        }
        let data = try #require(RichTextCodec.encode(text))

        let live = PageStackView()
        live.setAttributedString(
            NSMutableAttributedString(attributedString: try #require(RichTextCodec.decode(data)))
        )
        live.prepareFloatingImages()

        #expect(PageStackView.pageCount(forRTF: data) == live.pageCount)
        #expect(live.pageCount > 1)
    }

    @Test func offScreenPageCountIncludesAPageHeldOpenOnlyByASidebar() throws {
        let text = NSMutableAttributedString(attributedString: Self.filler(paragraphs: 1))
        let sidebar = SidebarAttachment(
            contentData: nil,
            width: SidebarStyle.defaultWidth,
            position: FloatingImagePosition(
                page: 3,
                origin: CGPoint(
                    x: PagedEditorLayout.letter.leftMargin,
                    y: PagedEditorLayout.letter.topMargin
                )
            ),
            contentHeight: SidebarStyle.minContentHeight
        )
        text.append(NSAttributedString(attachment: sidebar))
        let data = RichTextCodec.encode(text)

        let live = PageStackView()
        live.setAttributedString(
            NSMutableAttributedString(attributedString: try #require(RichTextCodec.decode(data)))
        )
        live.prepareSidebars()

        #expect(live.pageCount == 4)
        #expect(PageStackView.pageCount(forRTF: data) == live.pageCount)
    }

    @Test func importedWordAnchorAlignmentControlsInitialPageLocalPlacement() throws {
        let stack = Self.stackWithImportedImages(
            size: NSSize(width: 144, height: 72),
            anchors: [500]
        )
        let attachment = try #require(
            stack.storage.attribute(.attachment, at: 500, effectiveRange: nil)
                as? FloatingImageAttachment
        )
        attachment.importedPlacementHint = ImportedImagePlacementHint(
            horizontalReference: .margin,
            horizontalAlignment: .end,
            horizontalOffset: nil,
            verticalReference: .paragraph,
            verticalAlignment: nil,
            verticalOffset: 36
        )
        stack.rebuildFloatingImageLayout()

        let host = try #require(stack.pageViews.first { !$0.floatingImages.isEmpty })
        let rect = try #require(host.floatingImages.first?.rect)

        // Right-aligned within 468pt margins: 468 - 144 = 324 content points.
        #expect(abs(rect.minX - 324) < 0.5)
        #expect(rect.minY > 36)
    }

    @Test func importedImagesLandPageLocallyWithNoTextLost() throws {
        let stack = Self.stackWithImportedImages(
            anchors: [500, 4_000, 9_000, 14_000]
        )
        let layout = PagedEditorLayout.letter
        let manager = stack.sharedLayoutManager

        // No text lost, no degenerate collapsed tail — the two original failures.
        var laidOut = 0
        for view in stack.pageViews {
            laidOut += manager.glyphRange(for: view.textContainer!).length
        }
        #expect(laidOut == manager.numberOfGlyphs)
        #expect(
            manager.lineFragmentRect(
                forGlyphAt: manager.numberOfGlyphs - 1, effectiveRange: nil
            ).height > 3
        )

        // Every exclusion is page-local, and each image draws on the page that
        // excludes for it.
        var totalExclusions = 0
        for view in stack.pageViews {
            let paths = view.textContainer?.exclusionPaths ?? []
            totalExclusions += paths.count
            for path in paths {
                #expect(path.bounds.height < layout.pageStride)
            }
            if !paths.isEmpty { #expect(!view.floatingImages.isEmpty) }
        }
        #expect(totalExclusions == 4)
    }

    /// The original reported failure, reached the way an import reaches it: an
    /// image anchored so late on its page that it cannot fit, and is therefore
    /// pushed to the top of the next page — a first-line image.
    @Test func anImportedImageBumpedToTheNextPageTopStillWrapsText() throws {
        let layout = PagedEditorLayout.letter
        let size = NSSize(width: 200, height: 150)

        // Lay out plain text first, then find a character whose line sits too
        // low on its page for the image to fit beneath it.
        let probe = PageStackView()
        probe.setAttributedString(Self.filler(paragraphs: 200))
        let manager = probe.sharedLayoutManager
        let container = try #require(probe.pageViews[1].textContainer)
        let pageGlyphs = manager.glyphRange(for: container)

        var anchorGlyph: Int?
        manager.enumerateLineFragments(forGlyphRange: pageGlyphs) { rect, _, _, range, stop in
            if rect.minY + size.height > layout.contentHeight {
                anchorGlyph = range.location
                stop.pointee = true
            }
        }
        let glyph = try #require(anchorGlyph)
        let anchor = manager.characterIndexForGlyph(at: glyph)

        let stack = Self.stackWithImportedImages(size: size, anchors: [anchor])

        // It moved to a later page and sits at that page's top.
        let hosting = try #require(
            stack.pageViews.first { !$0.floatingImages.isEmpty }
        )
        let placed = try #require(hosting.floatingImages.first)
        #expect(placed.rect.minY < 1)
        #expect(hosting.pageIndex >= 2)

        // Text beside it wraps to its right rather than running underneath —
        // the exact symptom that was reported.
        let hostContainer = try #require(hosting.textContainer)
        var checkedAny = false
        stack.sharedLayoutManager.enumerateLineFragments(
            forGlyphRange: stack.sharedLayoutManager.glyphRange(for: hostContainer)
        ) { _, usedRect, _, _, _ in
            guard usedRect.midY < placed.rect.maxY, usedRect.width > 1 else { return }
            checkedAny = true
            #expect(usedRect.minX >= size.width - 0.5)
        }
        #expect(checkedAny)

        // And nothing was lost getting there.
        var laidOut = 0
        for view in stack.pageViews {
            laidOut += stack.sharedLayoutManager.glyphRange(for: view.textContainer!).length
        }
        #expect(laidOut == stack.sharedLayoutManager.numberOfGlyphs)
    }

    /// Pins that NSTextView's own scrollRangeToVisible already resolves a range
    /// on any page through the shared layout manager. This does NOT reproduce
    /// the reported find bug — it is the evidence that ruled that theory out,
    /// kept so the same wrong fix isn't attempted again.
    @Test func scrollRangeToVisibleFromOnePageRevealsAMatchOnAnother() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let scrollView = Self.inCanvas(stack)
        #expect(stack.pageCount > 3)

        let target = Self.characterRange(ofPage: 3, in: stack)
        let match = NSRange(location: target.location + 20, length: 6)

        // Exactly what the find bar does: ask page 0's view to reveal it.
        stack.pageViews[0].scrollRangeToVisible(match)

        let rect = try #require(stack.rect(forCharacterRange: match))
        let visible = scrollView.contentView.bounds
        #expect(rect.midY >= visible.minY)
        #expect(rect.midY <= visible.maxY)
    }

    @Test func aRangesRectResolvesOntoThePageThatHoldsIt() throws {
        let stack = Self.makeStack(paragraphs: 200)
        #expect(stack.pageCount > 2)

        for page in 0..<min(3, stack.pageCount) {
            let range = Self.characterRange(ofPage: page, in: stack)
            guard range.length > 20 else { continue }
            let rect = try #require(
                stack.rect(forCharacterRange: NSRange(location: range.location + 5, length: 4))
            )
            // The rect must fall inside that page's paper, not another's.
            let paper = stack.paperFrame(forPage: page)
            #expect(rect.midY >= paper.minY)
            #expect(rect.midY <= paper.maxY)
        }
    }

    @Test func revealingARangeLeavesTheSelectionAlone() throws {
        let stack = Self.makeStack(paragraphs: 200)
        _ = Self.inCanvas(stack)

        let chosen = NSRange(location: 12, length: 4)
        stack.pageViews[0].setSelectedRange(chosen)

        let later = Self.characterRange(ofPage: 2, in: stack)
        stack.revealCharacterRange(NSRange(location: later.location + 5, length: 3))

        // Find has already set its own selection; revealing must not move it.
        #expect(stack.pageViews[0].selectedRange() == chosen)
    }

    // MARK: - NSTextFinderClient across pages
    //
    // NSTextView answers the find client protocol as a single-view client: all
    // of its text is in itself. That is false here, and is the leading
    // explanation for a match being highlighted on the right page while the
    // scroll goes somewhere meaningless. These test the answers directly —
    // driving NSTextFinder end-to-end could not be made to run headless.

    @Test func theFindClientReportsThePageViewThatDisplaysAnIndex() throws {
        let stack = Self.makeStack(paragraphs: 200)
        _ = Self.inCanvas(stack)
        #expect(stack.pageCount > 2)

        for page in 0..<min(3, stack.pageCount) {
            let range = stack.characterRange(ofPage: page)
            guard range.length > 0 else { continue }
            var effective = NSRange(location: 0, length: 0)
            let view = stack.pageViews[0].contentView(
                at: range.location + 1, effectiveCharacterRange: &effective
            )
            // Asked from page 0's view, it must still name the page that shows
            // the character — that is the whole point of the protocol method.
            #expect(view === stack.pageViews[page])
            #expect(effective == range)
        }
    }

    @Test func theFindClientReturnsRectsInTheDisplayingPagesCoordinates() throws {
        let stack = Self.makeStack(paragraphs: 200)
        _ = Self.inCanvas(stack)
        #expect(stack.pageCount > 2)

        let page2 = stack.characterRange(ofPage: 2)
        let match = NSRange(location: page2.location + 10, length: 6)
        let rects = try #require(stack.pageViews[0].rects(forCharacterRange: match))
        #expect(!rects.isEmpty)

        // Page-local: within one page's bounds, not offset by two page strides.
        let host = stack.pageViews[2]
        for value in rects {
            #expect(host.bounds.contains(value.rectValue.origin))
        }
    }

    @Test func theFindClientReportsEveryVisiblePagesRange() throws {
        let stack = Self.makeStack(paragraphs: 200)
        let scrollView = Self.inCanvas(stack)
        #expect(stack.pageCount > 2)

        let visible = stack.pageViews[0].visibleCharacterRanges
        #expect(!visible.isEmpty)

        // Every reported range belongs to a page actually on screen.
        let onScreen = Set(stack.visiblePageViews().map(\.pageIndex))
        #expect(!onScreen.isEmpty)
        for value in visible {
            let page = try #require(stack.pageView(forCharacterIndex: value.rangeValue.location))
            #expect(onScreen.contains(page.pageIndex))
        }
        _ = scrollView
    }

    // MARK: - Heading styles are one-line styles

    /// Return at the end of a Title/Heading/Subheading must start the next
    /// paragraph in plain body, the way word processors treat heading styles.
    /// `PagedTextView` has always done this; the per-page editor that replaced
    /// it as the chapter body never did, so a Title at the top of a chapter
    /// carried on into every paragraph after it.
    @Test func returnAfterATitleStartsTheNextParagraphInBody() throws {
        let stack = PageStackView()
        stack.setAttributedString(NSAttributedString(
            string: "Coming Home",
            attributes: [.font: TextStyle.title.font(familyName: nil)]
        ))
        let page = stack.pageViews[0]
        page.setSelectedRange(NSRange(location: page.string.count, length: 0))

        page.insertNewline(nil)
        page.insertText("Body text.", replacementRange: page.selectedRange())

        let bodyRange = (page.string as NSString).range(of: "Body text.")
        let font = try #require(
            stack.storage.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? NSFont
        )
        #expect(font.pointSize == TextStyle.body.pointSize)
        #expect(!font.fontDescriptor.symbolicTraits.contains(.bold))
    }

    /// The demoted paragraph is body, so it gets the body first-line indent
    /// back — a Title sits flush, and inheriting that leaves the first real
    /// paragraph of a chapter un-indented while every later one is indented.
    @Test func returnAfterATitleRestoresTheBodyFirstLineIndent() throws {
        let stack = PageStackView()
        let flush = NSMutableParagraphStyle()
        flush.paragraphSpacing = RichTextCodec.defaultParagraphSpacing
        flush.firstLineHeadIndent = 0
        stack.setAttributedString(NSAttributedString(
            string: "Coming Home",
            attributes: [.font: TextStyle.title.font(familyName: nil), .paragraphStyle: flush]
        ))
        let page = stack.pageViews[0]
        page.setSelectedRange(NSRange(location: page.string.count, length: 0))

        page.insertNewline(nil)
        page.insertText("Body text.", replacementRange: page.selectedRange())

        let bodyRange = (page.string as NSString).range(of: "Body text.")
        let style = try #require(
            stack.storage.attribute(.paragraphStyle, at: bodyRange.location, effectiveRange: nil) as? NSParagraphStyle
        )
        #expect(style.firstLineHeadIndent == RichTextCodec.defaultFirstLineIndent)
    }

    /// Return inside a *body* paragraph must not be touched — only headings
    /// are one-line styles.
    @Test func returnAfterBodyTextKeepsTheBodyFont() throws {
        let stack = PageStackView()
        stack.setAttributedString(NSAttributedString(
            string: "First line.",
            attributes: [.font: TextStyle.body.font(familyName: "Georgia")]
        ))
        let page = stack.pageViews[0]
        page.setSelectedRange(NSRange(location: page.string.count, length: 0))

        page.insertNewline(nil)
        page.insertText("Second line.", replacementRange: page.selectedRange())

        let range = (page.string as NSString).range(of: "Second line.")
        let font = try #require(
            stack.storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
        )
        #expect(font.familyName == "Georgia")
        #expect(font.pointSize == TextStyle.body.pointSize)
    }

    /// Demotion keeps the project's typeface: only weight and size change.
    @Test func returnAfterATitleKeepsTheProjectTypeface() throws {
        let stack = PageStackView()
        stack.setAttributedString(NSAttributedString(
            string: "Coming Home",
            attributes: [.font: TextStyle.title.font(familyName: "Georgia")]
        ))
        let page = stack.pageViews[0]
        page.setSelectedRange(NSRange(location: page.string.count, length: 0))

        page.insertNewline(nil)
        page.insertText("Body text.", replacementRange: page.selectedRange())

        let bodyRange = (page.string as NSString).range(of: "Body text.")
        let font = try #require(
            stack.storage.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? NSFont
        )
        #expect(font.familyName == "Georgia")
        #expect(!font.fontDescriptor.symbolicTraits.contains(.bold))
    }

    /// The Style menu must also work from the caret on the empty paragraph a
    /// Return leaves behind — there is no text there to restyle, so the fix
    /// has to land on the typing attributes.
    @Test func choosingBodyOnAnEmptyTrailingParagraphTypesInBody() throws {
        let stack = PageStackView()
        stack.setAttributedString(NSAttributedString(
            string: "Coming Home\n",
            attributes: [.font: TextStyle.title.font(familyName: nil)]
        ))
        let page = stack.pageViews[0]
        page.setSelectedRange(NSRange(location: page.string.count, length: 0))
        page.typingAttributes[.font] = TextStyle.title.font(familyName: nil)

        let controller = RichTextController()
        controller.textView = page
        controller.applyStyle(.body)
        page.insertText("Body text.", replacementRange: page.selectedRange())

        let bodyRange = (page.string as NSString).range(of: "Body text.")
        let font = try #require(
            stack.storage.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? NSFont
        )
        #expect(font.pointSize == TextStyle.body.pointSize)
        #expect(!font.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(controller.currentStyle == .body)
    }

    @Test func editingOnAnEarlyPageRepaginatesLaterPages() {
        let stack = Self.makeStack(paragraphs: 200)
        let before = Self.characterRange(ofPage: 1, in: stack)

        // Insert a large block on page 0; page 1's text must shift forward.
        stack.pageViews[0].insertText(
            String(repeating: "Filler sentence. ", count: 200),
            replacementRange: NSRange(location: 0, length: 0)
        )
        stack.rebuildPages()

        let after = Self.characterRange(ofPage: 1, in: stack)
        #expect(after.location != before.location)
    }
}
