//
//  PictureBookReviewFixTests.swift
//  InklingTests
//
//  Fixes from the review of the picture book branch: page-number sides,
//  text typed or pasted onto the bare canvas, when a canvas text box stops
//  editing, printing on other paper, and the macOS 26-only window style.
//

import AppKit
import Testing
@testable import Inkling

@MainActor
struct PictureBookReviewFixTests {

    // MARK: Page numbers

    @Test func outsideCornerPageNumbersShareTheRunningHeadsSide() {
        for page in 1...6 {
            #expect(
                ManuscriptRunningHead.folioAlignment(position: .bottomOutside, page: page)
                    == ManuscriptRunningHead.headAlignment(page: page)
            )
        }
        // Page 1 is a recto: number on the right, whatever came before it.
        #expect(ManuscriptRunningHead.folioAlignment(position: .bottomOutside, page: 1) == .right)
        #expect(ManuscriptRunningHead.folioAlignment(position: .bottomOutside, page: 2) == .left)
    }

    @Test func fixedPageNumberPositionsIgnoreThePage() {
        for page in 1...3 {
            #expect(ManuscriptRunningHead.folioAlignment(position: .bottomLeft, page: page) == .left)
            #expect(ManuscriptRunningHead.folioAlignment(position: .bottomRight, page: page) == .right)
            #expect(ManuscriptRunningHead.folioAlignment(position: .bottomCenter, page: page) == .center)
        }
    }

    // MARK: Typing on the bare canvas

    @Test func typingOnTheBareCanvasStartsATextBoxHoldingTheText() throws {
        let stack = PageStackView(pageLayout: .pictureBook)
        let page = try #require(stack.pageViews.first)

        page.insertText("Once upon a time", replacementRange: NSRange(location: NSNotFound, length: 0))

        let box = try #require(stack.enteredSidebarTextView)
        #expect(stack.sidebarViews.count == 1)
        #expect(box.string == "Once upon a time")
        // The page's own text is still nothing but the box's anchor.
        #expect(stack.storage.string == "\u{fffc}")
    }

    @Test func whitespaceOnTheBareCanvasStartsNoTextBox() throws {
        let stack = PageStackView(pageLayout: .pictureBook)
        let page = try #require(stack.pageViews.first)

        page.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))

        #expect(stack.sidebarViews.isEmpty)
        #expect(stack.storage.length == 0)
    }

    @Test func typingInAManuscriptStillGoesIntoTheText() throws {
        let stack = PageStackView(pageLayout: .letter)
        let page = try #require(stack.pageViews.first)

        page.insertText("Chapter text", replacementRange: NSRange(location: NSNotFound, length: 0))

        #expect(stack.sidebarViews.isEmpty)
        #expect(stack.storage.string == "Chapter text")
    }

    @Test func onlyTextOnThePasteboardStartsATextBox() {
        let pboard = NSPasteboard(name: NSPasteboard.Name("InklingTests.canvasPaste.\(UUID().uuidString)"))
        defer { pboard.releaseGlobally() }

        pboard.clearContents()
        pboard.setString("A line to paste", forType: .string)
        #expect(PageTextView.pasteboardCarriesText(pboard))

        pboard.clearContents()
        pboard.setString("  \n", forType: .string)
        #expect(!PageTextView.pasteboardCarriesText(pboard))

        pboard.clearContents()
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        pboard.writeObjects([image])
        #expect(!PageTextView.pasteboardCarriesText(pboard))
    }

    // MARK: Leaving a canvas text box

    @Test func focusMovingToOtherContentEndsCanvasEditing() {
        #expect(SidebarTextView.endsCanvasEditing(NSTextView()))
        #expect(SidebarTextView.endsCanvasEditing(NSTableView()))
    }

    @Test func focusMovingToAFormatControlKeepsCanvasEditing() {
        let fieldEditor = NSTextView()
        fieldEditor.isFieldEditor = true
        #expect(!SidebarTextView.endsCanvasEditing(fieldEditor))
        #expect(!SidebarTextView.endsCanvasEditing(NSButton()))
        #expect(!SidebarTextView.endsCanvasEditing(nil))
    }

    // MARK: Printing on other paper

    @Test func aPictureBookPrintsCentredAndLetsThePaperBeChosen() throws {
        let operation = try ManuscriptPrinter.pictureBookPrintOperation(
            pages: [PrintableChapter(title: nil, bodyData: nil)],
            jobTitle: "Book",
            printInfo: NSPrintInfo()
        )
        #expect(operation.printInfo.paperSize == PagedEditorLayout.pictureBook.paperSize)
        #expect(operation.printInfo.isHorizontallyCentered)
        #expect(operation.printInfo.isVerticallyCentered)
        #expect(operation.printPanel.options.contains(.showsPaperSize))
        #expect(operation.printPanel.options.contains(.showsScaling))
    }

    // MARK: Presses in the page margins

    /// A real window holding a paged editor, so hit-testing is AppKit's own.
    private static func windowed(_ layout: PagedEditorLayout) -> (NSWindow, PageStackView) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 1100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let scrollView = PageStackView.makeScrollView(pageLayout: layout)
        scrollView.frame = NSRect(x: 0, y: 0, width: 900, height: 1100)
        window.contentView = scrollView
        window.makeKeyAndOrderFront(nil)
        scrollView.layoutSubtreeIfNeeded()
        return (window, scrollView.documentView as! PageStackView)
    }

    /// The view AppKit would deliver a press at `point` (in `page`) to.
    private static func viewHit(at point: NSPoint, on page: PageTextView, in window: NSWindow) -> NSView? {
        let frameView = window.contentView!.superview!
        return frameView.hitTest(frameView.convert(page.convert(point, to: nil), from: nil))
    }

    /// `NSTextView` claims only its text container's area, so a press in a
    /// page's margins fell through to the canvas behind it, which treats any
    /// press as "click beside the text": it moved the caret and deselected
    /// the image. A handle on an image that reaches into the margin — every
    /// edge of a full-page picture book image — could never be grabbed.
    @Test(arguments: [PagedEditorLayout.pictureBook, .letter])
    func aPressInThePageMarginLandsOnThePage(layout: PagedEditorLayout) throws {
        let (window, stack) = Self.windowed(layout)
        defer { window.orderOut(nil) }
        let page = try #require(stack.pageViews.first)
        let inset = page.textContainerOrigin
        for point in [
            NSPoint(x: page.bounds.midX, y: inset.y / 2),                     // top margin
            NSPoint(x: page.bounds.midX, y: page.bounds.maxY - inset.y / 2),  // bottom margin
            NSPoint(x: inset.x / 2, y: page.bounds.midY),                     // left margin
            NSPoint(x: page.bounds.maxX - inset.x / 2, y: page.bounds.midY),  // right margin
        ] {
            #expect(Self.viewHit(at: point, on: page, in: window) === page, "press at \(point)")
        }
    }

    @Test func aFullPagePictureBookImageCanBeResizedFromItsEdgeHandles() throws {
        let (window, stack) = Self.windowed(.pictureBook)
        defer { window.orderOut(nil) }
        let page = try #require(stack.pageViews.first)
        let image = NSImage(size: NSSize(width: 3000, height: 4000), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            return true
        }
        let controller = RichTextController()
        controller.textView = page
        controller.insertImage(image)
        stack.prepareFloatingImages()
        stack.rebuildFloatingImageLayout()
        let location = try #require(page.floatingImages.first?.location)
        stack.selectImage(at: location, in: page)
        let imageRect = try #require(stack.selectedImageRect(in: page))
        // Fitted to the whole sheet, so the image's bottom edge is the paper's.
        #expect(imageRect.maxY >= page.bounds.maxY - 1)

        let handle = try #require(stack.handleRects(for: imageRect).first { $0.0 == .bottomRight }?.1)
        let press = NSPoint(x: handle.midX, y: handle.midY)
        let hit = try #require(Self.viewHit(at: press, on: page, in: window))
        #expect(hit === page)
        hit.mouseDown(with: NSEvent.mouseEvent(
            with: .leftMouseDown, location: page.convert(press, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!)
        #expect(stack.resizeSession != nil)
        #expect(stack.selectedImageLocation == location)
        _ = stack.endImageResize()
    }

    /// AppKit backs a text view's text area with its own content sublayer,
    /// which sits above anything the view draws itself. Image handles drawn by
    /// the page showed only where they stuck out past the text area, so they
    /// are drawn by an overlay subview that stays above everything else.
    @Test(arguments: [PagedEditorLayout.pictureBook, .letter])
    func everyPageDrawsSelectionInATopmostOverlay(layout: PagedEditorLayout) throws {
        let (window, stack) = Self.windowed(layout)
        defer { window.orderOut(nil) }
        stack.insertSidebar()
        stack.layoutSubtreeIfNeeded()
        for page in stack.pageViews {
            let top = try #require(page.subviews.last)
            #expect(String(describing: type(of: top)) == "CanvasOverlayView")
            #expect(top.frame == page.bounds)
            #expect(top.hitTest(NSPoint(x: 100, y: 100)) == nil)
        }
    }

    // MARK: Window style

    @Test func fullSizeContentIsOnlyForMacOS26() {
        if #available(macOS 27, *) {
            #expect(!InklingDocument.needsFullSizeContentForScrollPockets)
        } else {
            #expect(InklingDocument.needsFullSizeContentForScrollPockets)
        }
    }
}
