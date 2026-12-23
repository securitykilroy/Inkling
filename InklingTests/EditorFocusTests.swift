//
//  EditorFocusTests.swift
//  InklingTests
//
//  "I typed a chapter title, clicked into the writing area, and there was no
//  cursor." The page editor only took focus when the click landed on paper.
//  A click on the grey canvas around a page (below a short chapter, beside
//  the page in a wide window, in the gap between pages) went to a view that
//  doesn't accept first responder, so focus stayed in the title field and no
//  caret appeared in the text.
//

import AppKit
import Testing
@testable import Inkling

@MainActor
struct EditorFocusTests {

    /// A window holding a title-like text field above a real paged editor,
    /// with the field focused, as it is right after typing a chapter title.
    @MainActor private final class Harness {
        let window: NSWindow
        let title: NSTextField
        let scrollView: PagedEditorScrollView
        let stack: PageStackView

        init(text: NSAttributedString, width: CGFloat = 1100, height: CGFloat = 1300) {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            title = NSTextField(frame: NSRect(x: 20, y: height - 50, width: 400, height: 30))
            scrollView = PageStackView.makeScrollView()
            scrollView.frame = NSRect(x: 0, y: 0, width: width, height: height - 60)
            stack = scrollView.documentView as! PageStackView
            stack.setAttributedString(text)
            content.addSubview(title)
            content.addSubview(scrollView)
            window.contentView = content
            window.makeKeyAndOrderFront(nil)
            scrollView.layoutSubtreeIfNeeded()
            _ = window.makeFirstResponder(title)
        }

        /// Clicks at a point given in `view`'s coordinates.
        func click(at point: NSPoint, in view: NSView) {
            let location = view.convert(point, to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                )!
            }
            // NSTextView tracks a click in a modal loop until mouse-up; queue it.
            window.postEvent(event(.leftMouseUp), atStart: false)
            // Dispatch as NSWindow does for a click in a key window. (Sending
            // the event through the window under test is unreliable: the test
            // host isn't the active app, and a click on an inactive window
            // only activates it.)
            let content = window.contentView!
            let hit = content.hitTest(content.superview?.convert(location, from: nil) ?? location)!
            if hit.acceptsFirstResponder { window.makeFirstResponder(hit) }
            hit.mouseDown(with: event(.leftMouseDown))
            hitView = hit
        }

        /// The view the last click landed on.
        var hitView: NSView?

        var focusedPage: PageTextView? { window.firstResponder as? PageTextView }

        func close() { window.orderOut(nil) }
    }

    private static func text(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: NSFont.systemFont(ofSize: 12)])
    }

    @Test func clickBelowAShortChaptersPageFocusesTheText() throws {
        let harness = Harness(text: Self.text("A short chapter."))
        defer { harness.close() }
        #expect(harness.stack.pageCount == 1)
        let paper = harness.stack.paperFrame(forPage: 0)
        // The canvas is at least as tall as the viewport, so there is grey
        // stack area beneath a lone page.
        #expect(harness.stack.bounds.maxY > paper.maxY + 40)

        harness.click(at: NSPoint(x: paper.midX, y: paper.maxY + 20), in: harness.stack)

        let page = try #require(harness.focusedPage, "focus stayed in the title")
        #expect(page.selectedRange() == NSRange(location: 16, length: 0))
    }

    @Test func clickBesideThePageInAWideWindowFocusesTheText() throws {
        let harness = Harness(text: Self.text("Line one.\nLine two.\nLine three."))
        defer { harness.close() }
        let paper = harness.stack.paperFrame(forPage: 0)
        // A point right of the canvas, level with the first line of text,
        // in the scroll view's own coordinates.
        let lineY = paper.minY + PagedEditorLayout.letter.topMargin + 4
        let inStack = NSPoint(x: harness.stack.bounds.maxX + 100, y: lineY)
        let inScrollView = harness.scrollView.convert(inStack, from: harness.stack)
        #expect(harness.scrollView.bounds.contains(inScrollView))
        #expect(!harness.stack.frame.contains(
            harness.scrollView.contentView.convert(inScrollView, from: harness.scrollView)
        ))

        harness.click(at: inScrollView, in: harness.scrollView)

        let page = try #require(harness.focusedPage, "focus stayed in the title")
        // Right of line one lands at the end of line one.
        #expect(page.selectedRange() == NSRange(location: 9, length: 0))
    }

    @Test func clickInTheGapBetweenPagesFocusesTheText() throws {
        let body = (1...200).map { "Paragraph \($0) of the filler text." }.joined(separator: "\n")
        let harness = Harness(text: Self.text(body))
        defer { harness.close() }
        #expect(harness.stack.pageCount > 1)
        let first = harness.stack.paperFrame(forPage: 0)
        harness.scrollView.contentView.scroll(to: NSPoint(x: 0, y: first.maxY - 400))
        harness.scrollView.reflectScrolledClipView(harness.scrollView.contentView)

        harness.click(at: NSPoint(x: first.midX, y: first.maxY + 4), in: harness.stack)

        #expect(harness.focusedPage != nil, "focus stayed in the title")
    }

    /// Beside the last line of a page that breaks mid-paragraph: the caret
    /// goes to the end of that line, on that page, not to the top of the next
    /// (the two are the same character position).
    @Test func clickBesideAPagesLastLineKeepsTheCaretOnThatPage() throws {
        let body = Array(repeating: "Words that wrap across the page.", count: 400).joined(separator: " ")
        let harness = Harness(text: Self.text(body))
        defer { harness.close() }
        let stack = harness.stack
        #expect(stack.pageCount > 1)
        let pageRange = stack.characterRange(ofPage: 0)
        let manager = stack.sharedLayoutManager
        let lastGlyph = manager.glyphIndexForCharacter(at: NSMaxRange(pageRange) - 1)
        let line = manager.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
        let paper = stack.paperFrame(forPage: 0)
        let y = paper.minY + stack.pageViews[0].textContainerOrigin.y + line.midY
        harness.scrollView.contentView.scroll(to: NSPoint(x: 0, y: y - 300))
        harness.scrollView.reflectScrolledClipView(harness.scrollView.contentView)

        let inScrollView = harness.scrollView.convert(
            NSPoint(x: stack.bounds.maxX + 100, y: y), from: stack
        )
        harness.click(at: inScrollView, in: harness.scrollView)

        let page = try #require(harness.focusedPage)
        #expect(page === stack.pageViews[0])
        #expect(page.selectedRange() == NSRange(location: NSMaxRange(pageRange), length: 0))
    }

    /// A page kept alive only to hold an image parked on it has no text, so a
    /// click there puts the caret at the end of the chapter, on an earlier
    /// page. The view that owns that caret must be the one with focus, or no
    /// caret is drawn anywhere.
    @Test func clickOnAPageHoldingOnlyAParkedImageShowsTheCaretWhereItLands() throws {
        let attachment = NSTextAttachment()
        let image = NSImage(size: NSSize(width: 100, height: 80))
        image.addRepresentation(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 80, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!)
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: 0, width: 100, height: 80)
        let text = NSMutableAttributedString(attributedString: Self.text("Short text."))
        let piece = NSMutableAttributedString(attachment: attachment)
        piece.addAttribute(
            .inklingFloatingImagePosition,
            value: FloatingImagePosition(page: 2, origin: CGPoint(x: 72, y: 72)),
            range: NSRange(location: 0, length: piece.length)
        )
        text.insert(piece, at: 5)

        let harness = Harness(text: text)
        defer { harness.close() }
        harness.stack.prepareFloatingImages()
        #expect(harness.stack.pageCount == 3)
        let lastPaper = harness.stack.paperFrame(forPage: 2)
        harness.scrollView.contentView.scroll(to: NSPoint(x: 0, y: lastPaper.minY))
        harness.scrollView.reflectScrolledClipView(harness.scrollView.contentView)

        // Low on the empty page, well clear of the parked image.
        harness.click(at: NSPoint(x: lastPaper.midX, y: lastPaper.maxY - 120), in: harness.stack)

        let page = try #require(harness.focusedPage)
        let caret = page.selectedRange().location
        #expect(page === harness.stack.pageView(forCharacterIndex: caret))
    }

    /// Return or Tab in the chapter title moves on into the chapter text.
    @Test func returnInTheTitleMovesFocusIntoTheText() {
        var moved = 0
        let field = ChapterTitleField(text: "", storedText: { "" }, onEdit: { _, _ in }, onFinish: { moved += 1 })
        let coordinator = field.makeCoordinator()
        let control = NSTextField()
        let editor = NSTextView()
        #expect(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:))))
        #expect(!coordinator.control(control, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))))
        #expect(moved == 2)
    }
}
