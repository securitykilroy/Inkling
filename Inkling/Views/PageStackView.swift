//
//  PageStackView.swift
//  Inkling
//
//  The chapter body editor: one text view per page over one shared text
//  storage. Background: docs/per-page-container-editor-plan.md.
//
//  The editor this replaced (`PagedTextView`, now deleted — see
//  `PagedEditorLayout.swift`) laid a whole chapter into ONE infinitely tall text
//  container and faked page breaks with a layout delegate that nudged each
//  line's Y. That forced floating-image exclusion paths to be expressed in a
//  pre-pagination coordinate space, which was the root of the top-of-page image
//  bugs. The printer has none of those bugs because it uses one container per
//  page (`ManuscriptPrintView.layOutPages`).
//
//  This file mirrors the printer's structure for an *editable* surface: one
//  shared NSTextStorage + one shared layout manager feeding N containers, each
//  backed by its own small NSTextView. TextKit flows text container→container
//  natively, so pagination is real and every exclusion path is page-local.
//
//  N text views sharing one layout manager keep a single insertion point:
//  selection spans page breaks, the caret crosses boundaries, and
//  first-responder handoff doesn't fork the selection — all native TextKit 1.
//  Find is the exception; see the `NSTextFinderClient` overrides on
//  `PageTextView`.
//

import AppKit
import SwiftUI

extension NSPasteboard.PasteboardType {
    /// Rich text copied between Inkling editors, including the private RTFD
    /// sidecar that carries image size, placement, and captions.
    static let inklingRichText = NSPasteboard.PasteboardType("com.washere.inkling.rich-text")
}

extension PagedEditorLayout {
    /// Height of one page's text area — the container height in the per-page
    /// model. (The single-container editor never needed this: its one container
    /// is infinitely tall.)
    var contentHeight: CGFloat {
        paperSize.height - topMargin - bottomMargin
    }

    /// The paper rect for `page`, in page-stack coordinates (y grows downward).
    func paperRect(forPage page: Int) -> NSRect {
        NSRect(
            x: 0,
            y: CGFloat(page) * pageStride,
            width: paperSize.width,
            height: paperSize.height
        )
    }
}

/// The image edge or corner the user grabs to resize it.
enum PageResizeHandle: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    case top, right, bottom, left

    var dragsLeftEdge: Bool { self == .topLeft || self == .bottomLeft || self == .left }
    var dragsTopEdge: Bool { self == .topLeft || self == .topRight || self == .top }
    var isHorizontalSide: Bool { self == .left || self == .right }
    var isVerticalSide: Bool { self == .top || self == .bottom }
}

/// One page's editable text area. Fixed size: it never grows to fit text —
/// overflow is TextKit's cue to continue into the next page's container.
final class PageTextView: NSTextView {

    /// This view's index in the stack. Maintained by `PageStackView`.
    var pageIndex: Int = 0

    /// True while NSTextView is tracking a mouse click or drag in this view.
    /// Typewriter scrolling stands aside then: re-centering on the first click
    /// of a double-click slid the text under the pointer, so the second click
    /// hit a different line and selected the wrong word. The caret's line is
    /// pinned again on the next keystroke.
    private var isTrackingMouse = false

    convenience init(pageIndex: Int, container: NSTextContainer, layout: PagedEditorLayout) {
        self.init(frame: layout.paperRect(forPage: pageIndex), textContainer: container)
        self.pageIndex = pageIndex

        // The view is a whole sheet of paper; the container is just the text
        // area, so the margins live in the inset. This is what makes container
        // coordinates page-local — an exclusion path for an image on this page
        // is expressed in 0…contentHeight, with no translation.
        textContainerInset = NSSize(width: layout.leftMargin, height: layout.topMargin)

        // Fixed-size, both axes. NSTextView's default is to grow to fit its
        // text; here the container's fixed height must be the binding
        // constraint, or text would never overflow to the next page.
        isHorizontallyResizable = false
        isVerticallyResizable = false
        autoresizingMask = []

        isEditable = true
        isSelectable = true
        isRichText = true
        allowsUndo = true

        // The stack draws the paper (with its shadow) beneath every page view,
        // so the views themselves are transparent — same split as the shipping
        // editor, which paints paper in `drawBackground(in:)`.
        drawsBackground = false
        // Pages are paper: keep them light regardless of system appearance,
        // matching the shipping editor.
        appearance = NSAppearance(named: .aqua)

        // Cmd-F drives the standard TextKit find bar, hosted by the enclosing
        // scroll view.
        usesFindBar = true
        isIncrementalSearchingEnabled = true
    }

    /// Floating images anchored to this page, in container-local coordinates
    /// (origin = the text column's top-left). `location` is the attachment's
    /// character index, so a hit test can map back to the attachment.
    var floatingImages: [(location: Int, rect: NSRect, image: NSImage)] = [] {
        didSet {
            rebuildFloatingImageAccessibilityElements()
            needsDisplay = true
        }
    }
    fileprivate var canvasImageLayers: [CanvasOverlayView] = []
    fileprivate var canvasSelectionLayer: CanvasOverlayView?
    private var floatingImageAccessibilityElements: [NSAccessibilityElement] = []

    /// Captions beneath this page's floating images, in the same coordinates.
    var floatingCaptions: [(rect: NSRect, text: String, font: NSFont)] = [] {
        didSet { needsDisplay = true }
    }

    /// This page view's rect for a floating image, in view coordinates. The view
    /// is the whole sheet of paper, so view coordinates *are* paper coordinates.
    func viewRect(forFloating rect: NSRect) -> NSRect {
        let origin = textContainerOrigin
        return rect.offsetBy(dx: origin.x, dy: origin.y)
    }

    /// The floating image under `point` (view coordinates), topmost first.
    func floatingImage(at point: NSPoint) -> (location: Int, rect: NSRect, image: NSImage)? {
        floatingImages.reversed().first { item in
            let rect = viewRect(forFloating: item.rect)
            guard let stack, stack.isPictureBookCanvas else { return rect.contains(point) }
            let rotation = stack.floatingAttachment(at: item.location)?.rotationDegrees ?? 0
            return ImageRotation.contains(point, in: rect, degrees: rotation)
        }
    }

    /// The stack hosting this page. Sidebars are child views of a page view, so
    /// this walks up rather than assuming a direct parent.
    var pageStack: PageStackView? { superview as? PageStackView }

    private var stack: PageStackView? { pageStack }

    /// Text pasted in adopts the destination's styling rather than carrying
    /// the source document's. Word (and any other RTF source) hands over its
    /// own typeface, size, colour and paragraph metrics, which dropped a
    /// paragraph of Calibri 11pt into a manuscript set in the project's body
    /// font. Images still come through — they are content, not styling.
    ///
    /// `⇧⌥⌘V` (`pasteWithFormatting`) keeps the source's styling.
    override func paste(_ sender: Any?) {
        let font = typingAttributes[.font] as? NSFont
        let paragraphStyle = typingAttributes[.paragraphStyle] as? NSParagraphStyle
        let before = selectedRange().location
        if forwardPasteToNewTextBox({ $0.paste(sender) }) { return }
        super.paste(sender)
        PasteStyling.adoptDestinationStyle(
            in: self,
            range: PasteStyling.pastedRange(from: before, to: selectedRange().location),
            font: font,
            paragraphStyle: paragraphStyle
        )
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.inklingRichText] + super.writablePasteboardTypes.filter { $0 != .inklingRichText }
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.inklingRichText] + super.readablePasteboardTypes.filter { $0 != .inklingRichText }
    }

    override func writeSelection(
        to pboard: NSPasteboard,
        type: NSPasteboard.PasteboardType
    ) -> Bool {
        guard type == .inklingRichText else {
            return super.writeSelection(to: pboard, type: type)
        }
        let range = selectedRange()
        guard range.location != NSNotFound,
              range.length > 0,
              let storage = textStorage,
              NSMaxRange(range) <= storage.length,
              let data = RichTextCodec.encode(storage.attributedSubstring(from: range))
        else { return false }
        return pboard.setData(data, forType: type)
    }

    /// Whether `pboard` holds files a chapter can't keep — anything but images
    /// and PDFs (see `ImageAttachmentContent.isAcceptableFile`). A file dropped
    /// from Finder used to become an attachment the editor turned into a
    /// floating picture of the file's *icon*, keeping only that icon, so the
    /// file itself was gone after the next save. One such file refuses the
    /// whole drop rather than quietly keeping part of it.
    static func carriesUnacceptableFiles(_ pboard: NSPasteboard) -> Bool {
        guard let urls = pboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL], !urls.isEmpty
        else { return false }
        return !urls.allSatisfy(ImageAttachmentContent.isAcceptableFile)
    }

    // A Finder drag inserts its files without necessarily going through
    // `readSelection`, so the drag itself is refused too — which also shows
    // the no-drop cursor instead of a drop that silently does nothing.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.carriesUnacceptableFiles(sender.draggingPasteboard) ? [] : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.carriesUnacceptableFiles(sender.draggingPasteboard) ? [] : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard !Self.carriesUnacceptableFiles(sender.draggingPasteboard) else { return false }
        isDropping = true
        defer { isDropping = false }
        guard super.performDragOperation(sender) else { return false }
        PasteStyling.stripUnstorableCharacters(in: self)
        return true
    }

    /// True while a drop is in progress; see `PasteStyling.receivingOutsideText`.
    private var isDropping = false

    override func readSelection(
        from pboard: NSPasteboard,
        type: NSPasteboard.PasteboardType
    ) -> Bool {
        PasteStyling.receivingOutsideText(in: self, isDropping: isDropping) {
            readIncoming(from: pboard, type: type)
        }
    }

    private func readIncoming(
        from pboard: NSPasteboard,
        type: NSPasteboard.PasteboardType
    ) -> Bool {
        // Files on the pasteboard arrive under several types at once — the
        // URL, the file's icon, its name — so check the files themselves
        // whichever type AppKit picked.
        if Self.carriesUnacceptableFiles(pboard) {
            NSSound.beep()
            return false
        }
        guard type == .inklingRichText else {
            return super.readSelection(from: pboard, type: type)
        }
        let range = selectedRange()
        guard let data = pboard.data(forType: type),
              let attributed = RichTextCodec.decode(data),
              let storage = textStorage,
              range.location != NSNotFound,
              NSMaxRange(range) <= storage.length,
              shouldChangeText(in: range, replacementString: attributed.string)
        else { return false }
        storage.replaceCharacters(in: range, with: attributed)
        setSelectedRange(NSRange(location: range.location + attributed.length, length: 0))
        didChangeText()
        return true
    }

    @objc func pasteWithFormatting(_ sender: Any?) {
        if forwardPasteToNewTextBox({ $0.pasteWithFormatting(sender) }) { return }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if forwardPasteToNewTextBox({ $0.pasteAsPlainText(sender) }) { return }
        super.pasteAsPlainText(sender)
    }

    // MARK: Picture book canvas text

    // A picture book page holds only images and text boxes: its own text is
    // nothing but their anchors, and `shouldChangeText` refuses anything
    // else. Words typed or pasted onto the bare page start a new text box
    // and carry on inside it, instead of vanishing without a trace.

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let box = newCanvasTextBox(for: string) {
            box.insertText(string, replacementRange: NSRange(location: NSNotFound, length: 0))
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        // Input methods compose (marked text) before they commit.
        if let box = newCanvasTextBox(for: string) {
            box.setMarkedText(
                string, selectedRange: selectedRange,
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            return
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    /// Starts a text box for `string` if this is a picture book page and the
    /// string has words in it, and returns the box, entered for typing.
    /// Whitespace alone (a stray Return or space) starts nothing.
    private func newCanvasTextBox(for string: Any) -> SidebarTextView? {
        guard let stack, stack.isPictureBookCanvas, isEditable else { return nil }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        guard text.contains(where: { !$0.isWhitespace && $0 != "\u{fffc}" }) else { return nil }
        stack.insertSidebar()
        return stack.enteredSidebarTextView
    }

    /// On a picture book page, a paste that brings text (rather than an
    /// image) goes into a new text box via `paste`. Returns whether it did.
    private func forwardPasteToNewTextBox(_ paste: (SidebarTextView) -> Void) -> Bool {
        guard let stack, stack.isPictureBookCanvas, isEditable,
              Self.pasteboardCarriesText(NSPasteboard.general)
        else { return false }
        stack.insertSidebar()
        guard let box = stack.enteredSidebarTextView else { return false }
        paste(box)
        return true
    }

    /// Whether `pboard` holds text to paste rather than an image. Inkling's
    /// own copied content counts as text when it has any words in it.
    static func pasteboardCarriesText(_ pboard: NSPasteboard) -> Bool {
        if let data = pboard.data(forType: .inklingRichText),
           let decoded = RichTextCodec.decode(data) {
            return decoded.string.contains { !$0.isWhitespace && $0 != "\u{fffc}" }
        }
        if NSImage.canInit(with: pboard) { return false }
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true,
        ]) as? [URL], !urls.isEmpty {
            return false
        }
        guard let text = pboard.string(forType: .string) else { return false }
        return text.contains { !$0.isWhitespace }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if stack?.isPictureBookCanvas == true {
            canvasSelectionLayer?.needsDisplay = true
            return
        }
        for item in floatingImages {
            item.image.draw(
                in: viewRect(forFloating: item.rect),
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: nil
            )
        }
        for caption in floatingCaptions {
            ImageCaption.draw(caption.text, in: viewRect(forFloating: caption.rect), font: caption.font)
        }
        // Selection, handles and snap guides draw in the overlay above this
        // view, never here: AppKit backs the text area with its own content
        // sublayer, which sits over whatever this view draws, so handles drawn
        // here showed only where they stuck out past the text area.
        canvasSelectionLayer?.needsDisplay = true
    }

    override func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        children.append(contentsOf: floatingImageAccessibilityElements)
        return children
    }

    private func rebuildFloatingImageAccessibilityElements() {
        floatingImageAccessibilityElements = floatingImages.map { item in
            let caption = stack?.floatingAttachment(at: item.location)?.caption
            let label = ImageCaption.normalized(caption) ?? "Image"
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.image)
            element.setAccessibilityLabel(label)
            element.setAccessibilityParent(self)
            // Relative to this view, so the frame follows scrolling and window
            // moves. A screen frame captured here would go stale on the first
            // scroll.
            element.setAccessibilityFrameInParentSpace(viewRect(forFloating: item.rect))
            element.setAccessibilityHelp(
                "Use the Edit Image action to change the caption and placement."
            )
            element.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: "Edit Image") { [weak self] in
                    guard let self, let stack = self.stack else { return false }
                    stack.selectImage(at: item.location, in: self)
                    stack.editCaption(ofImageAt: item.location)
                    return true
                }
            ])
            return element
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36,
           let stack,
           let location = stack.selectedImageLocation,
           selectedRange() == NSRange(location: location, length: 1) {
            stack.editCaption(ofImageAt: location)
            return
        }
        super.keyDown(with: event)
    }

    // MARK: - Image dragging
    //
    /// The whole sheet of paper takes presses, margins included.
    ///
    /// `NSTextView` claims only its text container's area (measured in the
    /// running app, 24 Dec 2026), so a press in a page's margins fell through
    /// to the canvas behind it. The canvas treats any press as "click beside
    /// the text": it moved the caret and deselected the image. So a resize
    /// handle or text box reaching into the margin could never be grabbed:
    /// every edge of a full-page picture book image, and the outer half of a
    /// manuscript image's corner handles. Subviews (sidebar and text boxes)
    /// are still asked first, since the text view's refusal skips them too.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hit = super.hitTest(point) { return hit }
        guard !isHidden, frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        for subview in subviews.reversed() where !subview.isHidden {
            if let hit = subview.hitTest(local) { return hit }
        }
        return self
    }

    // The drag session lives on the stack, not here, because a drag can carry an
    // image onto a different page — and therefore into a different view — partway
    // through. The stack owns the coordinate conversion.

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // Sidebars first (they sit above the text and own their own hit area),
        // then image handles — handles sit on the image's corners and extend
        // past its edge, so an image-body hit test would swallow them.
        if stack?.isPictureBookCanvas == true,
           stack?.beginImageResize(at: point, windowPoint: event.locationInWindow, in: self) == true { return }
        if stack?.handleSidebarMouseDown(at: point, in: self, event: event) == true { return }
        // Double-clicking an image edits its caption.
        if event.clickCount == 2, let hit = floatingImage(at: point) {
            stack?.editCaption(ofImageAt: hit.location)
            return
        }
        if stack?.beginImageResize(at: point, windowPoint: event.locationInWindow, in: self) == true { return }
        if stack?.beginImageDrag(at: point, in: self) == true { return }
        stack?.clearImageSelection()
        if stack?.isPictureBookCanvas == true {
            window?.makeFirstResponder(self)
            setSelectedRange(NSRange(location: textStorage?.length ?? 0, length: 0))
            return
        }
        // NSTextView tracks the whole click (or drag, or double-click) inside
        // super.mouseDown; every selection change it makes is mouse-driven.
        isTrackingMouse = true
        defer { isTrackingMouse = false }
        super.mouseDown(with: event)
        stack?.focusPageHoldingCaret()
    }

    /// Right-clicking an image offers its caption; anywhere else, the usual
    /// text menu.
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let stack, let hit = floatingImage(at: point),
              let attachment = stack.floatingAttachment(at: hit.location)
        else { return super.menu(for: event) }

        stack.selectImage(at: hit.location, in: self)
        let menu = NSMenu()
        let edit = NSMenuItem(
            title: "Image Settings…",
            action: #selector(PageStackView.editSelectedImageCaption(_:)),
            keyEquivalent: ""
        )
        edit.target = stack
        menu.addItem(edit)
        if attachment.caption != nil {
            let remove = NSMenuItem(
                title: "Remove Caption",
                action: #selector(PageStackView.removeSelectedImageCaption(_:)),
                keyEquivalent: ""
            )
            remove.target = stack
            menu.addItem(remove)
        }
        if stack.isPictureBookCanvas {
            let reduce = NSMenuItem(
                title: "Reduce Image to Half Size",
                action: #selector(PageStackView.halveSelectedImage(_:)),
                keyEquivalent: ""
            )
            reduce.target = stack
            menu.addItem(reduce)
            return menu
        }

        menu.addItem(.separator())
        let follow = NSMenuItem(
            title: "Follow Text",
            action: #selector(PageStackView.followSelectedImageText(_:)),
            keyEquivalent: ""
        )
        follow.target = stack
        follow.state = attachment.position == nil ? .on : .off
        menu.addItem(follow)
        let lock = NSMenuItem(
            title: "Lock to Page",
            action: #selector(PageStackView.lockSelectedImageToPage(_:)),
            keyEquivalent: ""
        )
        lock.target = stack
        lock.state = attachment.position == nil ? .off : .on
        menu.addItem(lock)
        return menu
    }

    override func mouseDragged(with event: NSEvent) {
        if stack?.continueSidebarDrag(with: event) == true { return }
        if stack?.continueImageResize(with: event, in: self) == true { return }
        if stack?.continueImageDrag(with: event) == true { return }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if stack?.endSidebarDrag() == true { return }
        if stack?.endImageResize() == true { return }
        if stack?.endImageDrag() == true { return }
        super.mouseUp(with: event)
    }

    override func shouldChangeText(
        in affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        // A non-nil replacement string rewrites the character range, which
        // would take any floating image or sidebar anchor in it with it — a
        // deletion ("") or typing/pasting over a selection. Both are guarded.
        // A nil replacement is an attributes-only change (e.g. bold), which
        // leaves the anchor intact, so formatting a range that spans an image
        // stays allowed.
        // Undo and redo replay the user's own earlier edits, so they are never
        // an accidental deletion: undoing a dropped image has to remove it.
        let isReplaying = undoManager?.isUndoing == true || undoManager?.isRedoing == true
        if !isReplaying, stack?.isPictureBookCanvas == true,
           let replacementString, !replacementString.isEmpty,
           !replacementString.allSatisfy({ $0 == "\u{fffc}" }) {
            // Text belongs in a text box. Typing and pasting start one
            // (`newCanvasTextBox`); anything else that gets here — a dropped
            // string, a Service — is refused audibly, not silently.
            NSSound.beep()
            return false
        }
        if replacementString != nil, !isReplaying,
           stack?.containsProtectedObject(in: affectedCharRange) == true {
            // Say so: a keystroke that silently did nothing read as a hang.
            NSSound.beep()
            return false
        }
        return super.shouldChangeText(
            in: affectedCharRange,
            replacementString: replacementString
        )
    }

    /// All page views share the stack's undo manager, so undo is one stack for
    /// the whole document rather than one per page.
    override var undoManager: UndoManager? { pageStack?.sharedUndoManager }

    /// NSTextView scrolls a range using *this* view's geometry, ignoring the
    /// text-container inset of the page that actually holds it. Measured on a
    /// real find: for a match on page 2 at page-local y 575.6 — stack y 2207.6 —
    /// it scrolled the clip view to 1390, leaving the match 61.2pt below a
    /// viewport ending at 2162.8. That is the reported bug: the word sat just
    /// out of sight while its indicator, correctly placed, was clamped to the
    /// bottom edge over the status bar. 61.2pt is most of the 72pt top inset.
    ///
    /// Resolve the range against the page that holds it instead.
    override func scrollRangeToVisible(_ range: NSRange) {
        guard let stack = pageStack else {
            super.scrollRangeToVisible(range)
            return
        }
        stack.revealCharacterRange(range)
    }

    // MARK: - NSTextFinderClient across pages
    //
    // NSTextView is a single-view find client: it answers these as though all of
    // its text were displayed in itself. With one container that is true. Here
    // it isn't — the focused page view is the client, but a match usually lives
    // on a *different* page view. The finder then computes the match's geometry
    // in the wrong view's coordinate space, which is why a found word was
    // highlighted correctly (the selection is shared, so the right page draws it)
    // while the scroll landed somewhere meaningless.
    //
    // `contentView(at:effectiveCharacterRange:)` exists precisely for clients
    // that "display content in multiple views", so implement that side properly.

    // NSTextView implements these in Objective-C without surfacing them as
    // overridable Swift members, so they are declared with explicit selectors
    // and override at the runtime level. There is no `super` to fall back to;
    // each degrades to the single-view answer instead.

    @objc(contentViewAtIndex:effectiveCharacterRange:)
    func contentView(
        at index: Int,
        effectiveCharacterRange outRange: NSRangePointer
    ) -> NSView {
        guard let stack = pageStack,
              let host = stack.pageView(forCharacterIndex: index)
        else {
            outRange.pointee = NSRange(location: 0, length: textStorage?.length ?? 0)
            return self
        }
        outRange.pointee = stack.characterRange(ofPage: host.pageIndex)
        return host
    }

    /// Rects enclosing `range`, in the coordinates of the view that displays it
    /// — the page view `contentView(at:)` returns, not necessarily self.
    @objc(rectsForCharacterRange:)
    func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        guard let stack = pageStack,
              let host = stack.pageView(forCharacterIndex: range.location),
              let container = host.textContainer
        else { return nil }

        let manager = stack.sharedLayoutManager
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let onThisPage = NSIntersectionRange(glyphs, manager.glyphRange(for: container))
        guard onThisPage.length > 0 else { return nil }

        var rects: [NSValue] = []
        manager.enumerateEnclosingRects(
            forGlyphRange: onThisPage,
            withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
            in: container
        ) { rect, _ in
            rects.append(NSValue(rect: host.viewRect(forFloating: rect)))
        }
        return rects
    }

    /// Draws the matched characters into the finder's indicator bubble. The
    /// finder calls this on the *client* — the focused page view — but the
    /// glyphs belong to whichever page holds them, so drawing them with this
    /// view's container origin puts them somewhere arbitrary. That is why the
    /// found word rendered outside the page, over the status bar.
    @objc(drawCharactersInRange:forContentView:)
    func drawCharacters(in range: NSRange, forContentView view: NSView) {
        guard let stack = pageStack else { return }
        let host = (view as? PageTextView)
            ?? stack.pageView(forCharacterIndex: range.location)
        guard let host, let container = host.textContainer else { return }

        let manager = stack.sharedLayoutManager
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let onThisPage = NSIntersectionRange(glyphs, manager.glyphRange(for: container))
        guard onThisPage.length > 0 else { return }

        manager.drawGlyphs(forGlyphRange: onThisPage, at: host.textContainerOrigin)
    }

    /// Every character range on screen, across all visible pages — not just this
    /// view's page. Drives incremental highlighting of matches.
    @objc var visibleCharacterRanges: [NSValue] {
        guard let stack = pageStack else { return [] }
        return stack.visiblePageViews()
            .map { stack.characterRange(ofPage: $0.pageIndex) }
            .filter { $0.length > 0 }
            .map { NSValue(range: $0) }
    }

    override func setSelectedRanges(
        _ ranges: [NSValue],
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        guard !stillSelectingFlag, !isTrackingMouse else { return }
        pageStack?.scrollCaretToTypewriterPosition()
    }

    /// After Return, AppKit carries the previous line's attributes into
    /// `typingAttributes`. If that line was a Title/Heading/Subheading (bold,
    /// above body size — the same threshold `RichTextController.currentStyle`
    /// classifies by), the new paragraph starts in plain body instead of
    /// continuing the heading, matching how word processors treat headings as
    /// one-line styles. The typeface is kept; only weight and size change.
    ///
    /// The single-container editor carried this from the moment headings were
    /// added, but the per-page editor that replaced it as the chapter body did
    /// not, so a Title at the top of a chapter ran on into everything typed
    /// after it.
    override func insertNewline(_ sender: Any?) {
        super.insertNewline(sender)
        guard let font = typingAttributes[.font] as? NSFont,
              font.fontDescriptor.symbolicTraits.contains(.bold),
              font.pointSize >= 15
        else { return }

        let plainDescriptor = font.fontDescriptor.withSymbolicTraits([])
        typingAttributes[.font] = NSFont(descriptor: plainDescriptor, size: TextStyle.body.pointSize)
            ?? TextStyle.body.font
        // A heading sits flush, so the inherited paragraph style has no
        // first-line indent. Body paragraphs carry one, and without this the
        // first paragraph of a chapter is the only un-indented one.
        let base = typingAttributes[.paragraphStyle] as? NSParagraphStyle
            ?? RichTextCodec.defaultParagraphStyle
        let restored = (base.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        restored.firstLineHeadIndent = RichTextCodec.defaultFirstLineIndent
        typingAttributes[.paragraphStyle] = restored
    }
}

/// The scrolling document view: a vertical stack of fixed-size page views, all
/// sharing one text storage and one layout manager.
private final class CanvasOverlayView: NSView {
    let order: Int
    let render: () -> Void
    override var isFlipped: Bool { true }

    init(frame: NSRect, order: Int, render: @escaping () -> Void) {
        self.order = order
        self.render = render
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { render() }
}

final class PageStackView: NSView, NSTextStorageDelegate {

    /// Breathing room between the paper edge and the canvas edge, so a page
    /// doesn't sit flush against the scroll view.
    static let canvasPadding: CGFloat = 16

    let pageLayout: PagedEditorLayout
    var isPictureBookCanvas: Bool { pageLayout == .pictureBook }
    let storage: NSTextStorage
    let sharedLayoutManager: CalloutLayoutManager

    private(set) var pageViews: [PageTextView] = []

    /// The chapter's formatting engine, for the Format menu.
    weak var formatController: RichTextController?

    /// Reports a changed page count, for the editor footer.
    var pageCountDidChange: ((Int) -> Void)?

    /// Delegate handed to every page view, including pages added later by
    /// repagination — a page that appears mid-typing must report its edits like
    /// any other.
    weak var pageDelegate: (any NSTextViewDelegate)? {
        didSet { pageViews.forEach { $0.delegate = pageDelegate } }
    }

    /// Typing attributes applied to every page view, present and future.
    var pageTypingAttributes: [NSAttributedString.Key: Any] = [:] {
        didSet { pageViews.forEach { $0.typingAttributes = pageTypingAttributes } }
    }

    /// Unreadable persisted rich text is shown as a diagnostic, but remains
    /// read-only so an edit can never replace the original bytes with the
    /// diagnostic or an empty document.
    var isContentEditable = true {
        didSet { pageViews.forEach { $0.isEditable = isContentEditable } }
    }

    /// Typeface used when a new or empty floating sidebar begins accepting
    /// text. Existing content arrives already restyled in the attachment data.
    var sidebarFontFamilyName: String? {
        didSet { sidebarViews.values.forEach { $0.setTypingFontFamily(sidebarFontFamilyName) } }
    }

    /// Guards against `rebuildPages` re-entering itself by way of the layout it
    /// triggers.
    private var isRebuilding = false
    private var paginationScheduled = false
    /// Set while `setImageGeometry` swaps an image's anchor character, which
    /// it follows with its own synchronous rebuild.
    var isApplyingImageGeometry = false

    override var isFlipped: Bool { true }

    /// Full canvas width: paper plus padding on both sides.
    var canvasWidth: CGFloat { pageLayout.paperSize.width + Self.canvasPadding * 2 }

    init(pageLayout: PagedEditorLayout = .letter) {
        self.pageLayout = pageLayout
        self.storage = NSTextStorage()
        self.sharedLayoutManager = CalloutLayoutManager()
        super.init(frame: NSRect(origin: .zero, size: pageLayout.paperSize))

        storage.addLayoutManager(sharedLayoutManager)
        storage.delegate = self
        appendPage()
        resizeToFitPages()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var pageCount: Int { pageViews.count }

    /// Replaces the whole document and repaginates.
    func setAttributedString(_ text: NSAttributedString) {
        // NSTextView typing undo actions store character ranges into this shared
        // storage. Once the storage is replaced (chapter switch, Replace All,
        // project font change), those ranges belong to the old document and can
        // crash or corrupt the new one if Undo invokes them.
        sharedUndoManager.removeAllActions()
        storage.setAttributedString(text)
        rebuildPages()
    }

    // MARK: - Repagination driven by editing

    func textStorage(
        _ textStorage: NSTextStorage,
        didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        // Attribute-only edits repaginate too. Bold, the Style menu, and the
        // Callout menu all change line heights without touching a single
        // character, and nothing else in this class grows the page stack — so
        // restyling a paragraph used to push text off the end of the last
        // container, where it simply stopped being drawn. Measured: a two-page
        // chapter restyled to 28pt bold laid out 1112 of its 2586 glyphs and
        // silently lost the rest until the next keystroke repaginated.
        //
        // The cost is bounded: both schedulers coalesce to one rebuild per
        // run-loop pass, and neither writes back to the storage, so the extra
        // `.editedAttributes` callbacks (attribute fixing runs after every
        // character edit) can't feed back into another rebuild.
        if editedMask.contains(.editedCharacters) {
            followSelectedImage(throughEditAt: editedRange, changeInLength: delta)
        }
        guard editedMask.contains(.editedCharacters)
                || editedMask.contains(.editedAttributes),
              !isApplyingImageGeometry
        else { return }
        if needsFloatingRebuild(afterEditAt: editedRange.location) {
            scheduleFloatingRebuild()
        } else {
            schedulePagination()
        }
    }

    /// Keeps `selectedImageLocation` on its image when text before it changes
    /// (an Undo while the image is selected, say). Left behind, the index
    /// pointed at some other character, and the deletion exemption for a
    /// deliberately selected image keys off it. If the image itself was
    /// replaced by text, there is nothing selected any more.
    private func followSelectedImage(throughEditAt editedRange: NSRange, changeInLength delta: Int) {
        guard let location = selectedImageLocation else { return }
        // `editedRange` is the post-edit range; the text it replaced ended at
        // `NSMaxRange(editedRange) - delta` in the old string.
        let oldEnd = NSMaxRange(editedRange) - delta
        var moved: Int?
        if location >= oldEnd {
            moved = location + delta
        } else {
            // Before the edit, or inside it: a resize rewrites the image's own
            // character in place, so an image still there is the same one.
            moved = location
        }
        if let moved, moved >= 0, moved < storage.length,
           storage.attribute(.attachment, at: moved, effectiveRange: nil) is FloatingImageAttachment {
            selectedImageLocation = moved
        } else {
            selectedImageLocation = nil
            pageViews.forEach { $0.needsDisplay = true }
        }
    }

    /// Whether this edit needs the full floating pass rather than plain
    /// repagination: an image measured from its anchor has to be re-placed when
    /// the text around it moves, and a sidebar that appeared or disappeared
    /// needs its child editor created or torn down.
    private func needsFloatingRebuild(afterEditAt location: Int) -> Bool {
        hasAnchorRelativeImage(atOrAfter: location) || sidebarAnchorsDiffer()
    }

    /// True when the sidebar anchors in the storage no longer match the child
    /// views hosting them. Only `rebuildFloatingImageLayout` creates and removes
    /// those views, so an inserted sidebar — or an undo that takes one back out
    /// — has to route through it or the box is left orphaned on the page.
    private func sidebarAnchorsDiffer() -> Bool {
        var present = Set<ObjectIdentifier>()
        storage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: storage.length)
        ) { value, _, _ in
            if let sidebar = value as? SidebarAttachment {
                present.insert(ObjectIdentifier(sidebar))
            }
        }
        return present != Set(sidebarViews.keys)
    }

    private func hasAnchorRelativeImage(atOrAfter location: Int) -> Bool {
        guard storage.length > 0 else { return false }
        let start = min(max(0, location), storage.length - 1)
        var found = false
        storage.enumerateAttribute(
            .attachment,
            in: NSRange(location: start, length: storage.length - start)
        ) { value, _, stop in
            if let floating = value as? FloatingImageAttachment,
               floating.position == nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// Repaginates on the next pass of the run loop. Adding or removing text
    /// containers while the storage is still processing an edit re-enters
    /// TextKit; the shipping editor defers page updates the same way.
    private func schedulePagination() {
        guard !paginationScheduled else { return }
        paginationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.paginationScheduled = false
            self.rebuildPages()
        }
    }

    // MARK: - Pagination

    /// Grows or shrinks the page stack until it exactly holds the text, then
    /// resizes to match. Mirrors `ManuscriptPrintView.layOutPages`: add a
    /// container, ask the layout manager to fill it, repeat while glyphs remain.
    func rebuildPages() {
        guard !isRebuilding else { return }
        isRebuilding = true
        defer { isRebuilding = false }

        // Grow. `progressed` guards against a container that accepts no glyphs
        // at all (e.g. a line taller than the page), which would otherwise spin
        // forever adding pages.
        var guardCounter = 0
        while guardCounter < Self.maxPages {
            guardCounter += 1
            guard let last = pageViews.last?.textContainer else { break }
            sharedLayoutManager.ensureLayout(for: last)
            let laidOut = NSMaxRange(sharedLayoutManager.glyphRange(for: last))
            guard laidOut < sharedLayoutManager.numberOfGlyphs else { break }

            let before = pageViews.count
            appendPage()
            guard pageViews.count > before else { break }

            // If the newly added page accepted nothing, stop rather than loop.
            guard let added = pageViews.last?.textContainer else { break }
            sharedLayoutManager.ensureLayout(for: added)
            if sharedLayoutManager.glyphRange(for: added).length == 0 { break }
        }

        // Trim trailing pages that hold no glyphs, always keeping page 1 and any
        // page that exists to hold a floating image rather than text.
        while pageViews.count > max(1, minimumPageCount),
              let last = pageViews.last?.textContainer,
              sharedLayoutManager.glyphRange(for: last).length == 0 {
            removeLastPage()
        }

        let changed = pageViews.count != lastReportedPageCount
        resizeToFitPages()
        if changed {
            lastReportedPageCount = pageViews.count
            pageCountDidChange?(pageViews.count)
            needsDisplay = true
        }
    }

    private var lastReportedPageCount = 1

    /// Pages that must survive trimming even with no text on them, because a
    /// floating image is parked there. Set by `rebuildFloatingImageLayout`.
    var minimumPageCount = 1

    /// The in-flight image move, if the user is dragging one.
    var moveSession: ImageMoveSession?
    /// The in-flight image resize, if the user is dragging a corner handle.
    var resizeSession: ImageResizeSession?
    /// Character index of the selected image, which shows resize handles.
    var selectedImageLocation: Int? {
        didSet {
            if oldValue != selectedImageLocation && isPictureBookCanvas {
                pageViews.forEach { $0.canvasSelectionLayer?.needsDisplay = true }
            }
        }
    }
    private var imageInspectorPopover: NSPopover?

    // Sidebars: one child editor per anchor in the storage, hosted by the page
    // view its box lands on.
    var sidebarViews: [ObjectIdentifier: SidebarTextView] = [:]
    var sidebarAttachments: [ObjectIdentifier: SidebarAttachment] = [:]
    /// Each sidebar's page and its rect in that page's container coordinates.
    var sidebarPlacements: [ObjectIdentifier: (page: Int, rect: NSRect)] = [:]
    var selectedSidebar: ObjectIdentifier?
    var enteredSidebar: ObjectIdentifier? {
        didSet {
            guard oldValue != enteredSidebar, isPictureBookCanvas else { return }
            DispatchQueue.main.async { [weak self] in self?.formatController?.refreshCanvasFormatting() }
        }
    }
    var sidebarMoveSession: SidebarDragSession?
    var sidebarResizeSession: SidebarDragSession?

    /// Caret pinned at this fraction of the viewport height when typewriter
    /// scrolling is on.
    static let typewriterAnchorFraction: CGFloat = 0.42

    var isTypewriterScrollingEnabled = false {
        didSet {
            guard isTypewriterScrollingEnabled, !oldValue else { return }
            scrollCaretToTypewriterPosition()
        }
    }

    /// One undo stack for the whole document. Each NSTextView would otherwise
    /// resolve its own through the responder chain, so an edit made on page 3
    /// could land on a different stack than one made on page 1 — and the image
    /// and sidebar gestures, which register against the stack itself, on a third.
    let sharedUndoManager = UndoManager()

    override var undoManager: UndoManager? { sharedUndoManager }

    /// Applied to every page view, including ones created later by repagination.
    /// Must not touch anything document-wide: `NSTextView.font`, for instance,
    /// restyles the whole storage, and this runs whenever a page is appended.
    var configurePage: ((PageTextView) -> Void)? {
        didSet { pageViews.forEach { configurePage?($0) } }
    }

    /// The page configuration the editor installs. Named and shared so a test
    /// can exercise the real thing: the danger here is that anything
    /// document-wide (notably `NSTextView.font`, which restyles the entire
    /// storage) silently corrupts the chapter every time repagination appends a
    /// page. A test that built its own closure would not catch that.
    static func standardPageConfiguration() -> (PageTextView) -> Void {
        { page in
            page.importsGraphics = true
            page.isContinuousSpellCheckingEnabled = true
            page.isAutomaticSpellingCorrectionEnabled = false
            page.usesAdaptiveColorMappingForDarkAppearance = false
        }
    }

    private var floatingRebuildScheduled = false

    /// Test instrumentation: how many times the floating layout has been rebuilt.
    /// Typing inside a sidebar should not move this unless the box resizes.
    private(set) var floatingLayoutRebuildCount = 0
    /// The snap guide to draw, and the page to draw it on, during a drag.
    var activeSnapGuide: HorizontalGuide?
    var activeSnapPage: Int?

    /// Upper bound on pages, so a pathological layout can't hang the app.
    private static let maxPages = FloatingImagePosition.maximumPageIndex + 1

    private func appendPage() {
        let index = pageViews.count
        let container = NSTextContainer(size: NSSize(
            width: pageLayout.contentWidth,
            height: pageLayout.contentHeight
        ))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        sharedLayoutManager.addTextContainer(container)

        let view = PageTextView(pageIndex: index, container: container, layout: pageLayout)
        view.frame = paperFrame(forPage: index)
        view.delegate = pageDelegate
        view.isEditable = isContentEditable
        if !pageTypingAttributes.isEmpty { view.typingAttributes = pageTypingAttributes }
        // Paper is white in every appearance, so the ink must be explicitly dark.
        view.textColor = .black
        view.insertionPointColor = .black
        installSelectionLayer(on: view)
        configurePage?(view)
        addSubview(view)
        pageViews.append(view)
    }

    /// Where page `page`'s sheet of paper sits in stack coordinates — the pure
    /// page geometry inset from the top and leading edges of the canvas.
    func paperFrame(forPage page: Int) -> NSRect {
        pageLayout.paperRect(forPage: page).offsetBy(dx: Self.canvasPadding, dy: Self.canvasPadding)
    }

    private func removeLastPage() {
        guard let view = pageViews.last else { return }
        // Text views sharing a layout manager share one delegate. Removing a
        // container drops it for the views that remain — while leaving its
        // notification registration behind — so edits made before a page was
        // next appended (notably a paste or drop straight after a chapter got
        // shorter) never reached the editor, and an image was neither floated
        // nor saved. Detach cleanly first, then reattach to the survivors.
        let delegate = pageDelegate
        let wasFocused = window?.firstResponder === view
        for page in pageViews { page.delegate = nil }
        pageViews.removeLast()
        view.removeFromSuperview()
        let containerIndex = sharedLayoutManager.textContainers.count - 1
        if containerIndex >= 0 {
            sharedLayoutManager.removeTextContainer(at: containerIndex)
        }
        for page in pageViews { page.delegate = delegate }
        // A removed view that held focus leaves the window itself as first
        // responder: no caret anywhere, and typing only beeps.
        if wasFocused, let host = focusedPageView ?? pageViews.last {
            window?.makeFirstResponder(host)
        }
    }

    private func resizeToFitPages() {
        let height = Self.canvasPadding + pageLayout.documentHeight(forPageCount: pageViews.count)
        // Never shrink below the viewport, or the last page can't scroll to a
        // comfortable position.
        let viewportHeight = enclosingScrollView?.contentSize.height ?? 0
        let size = NSSize(width: canvasWidth, height: max(height, viewportHeight))
        if abs(frame.width - size.width) > 0.5 || abs(frame.height - size.height) > 0.5 {
            setFrameSize(size)
        }
        for (index, view) in pageViews.enumerated() {
            view.pageIndex = index
            let rect = paperFrame(forPage: index)
            if view.frame != rect { view.frame = rect }
        }
    }

    // MARK: - Paper

    override func draw(_ dirtyRect: NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        dirtyRect.fill()

        for page in 0..<pageCount {
            let paper = paperFrame(forPage: page)
            guard paper.intersects(dirtyRect) else { continue }

            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
            shadow.shadowBlurRadius = 5
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            shadow.set()
            NSColor.white.setFill()
            NSBezierPath(rect: paper).fill()
            NSGraphicsContext.restoreGraphicsState()

            NSColor.separatorColor.setStroke()
            NSBezierPath(rect: paper).stroke()
        }
    }

    // MARK: - Canvas

    /// Builds the scrolling, magnifying canvas that hosts the page stack —
    /// the scrolling, magnifying canvas the page stack lives in.
    /// The number of pages `data` (RTF/RTFD) occupies, laid out off-screen by
    /// the *same* code the on-screen editor uses.
    ///
    /// This deliberately goes through `PageStackView` — the same class the
    /// on-screen editor uses. Counting with the retired single-container editor,
    /// which had its own floating-image placement logic, let the sidebar
    /// disagree with the editor: a real chapter measured 22 pages one way and 23
    /// on screen.
    /// An empty or undecodable chapter is one page, matching the editor footer.
    static func pageCount(forRTF data: Data?, pageLayout: PagedEditorLayout = .letter) -> Int {
        let stack = PageStackView(pageLayout: pageLayout)
        guard let attributed = RichTextCodec.decode(data) else { return 1 }
        stack.setAttributedString(NSMutableAttributedString(attributedString: attributed))
        stack.prepareFloatingImages(joiningImageOnlyLines: false)
        stack.prepareSidebars()
        return max(1, stack.pageCount)
    }

    static func makeScrollView(pageLayout: PagedEditorLayout = .letter) -> PagedEditorScrollView {
        let stack = PageStackView(pageLayout: pageLayout)
        let scrollView = PagedEditorScrollView(canvasWidth: stack.canvasWidth)
        scrollView.documentView = stack
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.contentInsets = NSEdgeInsets(top: 24, left: 0, bottom: 24, right: 0)
        return scrollView
    }

    // MARK: - Selection helpers

    /// The page view that currently holds the insertion point / start of the
    /// selection, according to the shared layout manager.
    var focusedPageView: PageTextView? {
        sharedLayoutManager.textViewForBeginningOfSelection as? PageTextView
    }

    // MARK: - Scrolling

    /// The caret's rect in stack coordinates, wherever its page happens to be.
    func caretRectInStack() -> NSRect? {
        guard let page = focusedPageView ?? pageViews.first else { return nil }
        guard storage.length > 0, sharedLayoutManager.numberOfGlyphs > 0 else {
            // Empty document: the caret sits at the top of page 1's text column.
            let origin = page.textContainerOrigin
            return page.convert(
                NSRect(x: origin.x, y: origin.y, width: 1, height: 16), to: self
            )
        }
        let location = min(page.selectedRange().location, storage.length - 1)
        let glyph = sharedLayoutManager.glyphIndexForCharacter(at: location)
        guard glyph < sharedLayoutManager.numberOfGlyphs,
              let container = sharedLayoutManager.textContainer(
                  forGlyphAt: glyph, effectiveRange: nil
              ),
              let host = pageViews.first(where: { $0.textContainer === container })
        else { return nil }

        let lineRect = sharedLayoutManager.lineFragmentRect(
            forGlyphAt: glyph, effectiveRange: nil
        )
        return host.convert(host.viewRect(forFloating: lineRect), to: self)
    }

    /// Pins the caret at a fixed fraction of the viewport height.
    func scrollCaretToTypewriterPosition() {
        guard isTypewriterScrollingEnabled,
              let scrollView = enclosingScrollView,
              let caret = caretRectInStack()
        else { return }

        let clipView = scrollView.contentView
        let visibleHeight = clipView.bounds.height
        let targetY = caret.midY - visibleHeight * Self.typewriterAnchorFraction
        let maxY = max(0, bounds.height - visibleHeight)
        clipView.setBoundsOrigin(NSPoint(
            x: clipView.bounds.origin.x,
            y: min(max(targetY, 0), maxY)
        ))
        scrollView.reflectScrolledClipView(clipView)
    }

    /// The rect for `range` in stack coordinates, on whichever page holds it.
    /// Clipped to that page's glyphs, since a range straddling a page break has
    /// no single rect.
    func rect(forCharacterRange range: NSRange) -> NSRect? {
        guard storage.length > 0, sharedLayoutManager.numberOfGlyphs > 0 else { return nil }
        let location = min(max(0, range.location), storage.length - 1)
        let glyph = sharedLayoutManager.glyphIndexForCharacter(at: location)
        guard glyph < sharedLayoutManager.numberOfGlyphs,
              let container = sharedLayoutManager.textContainer(
                  forGlyphAt: glyph, effectiveRange: nil
              ),
              let host = pageViews.first(where: { $0.textContainer === container })
        else { return nil }

        let wanted = sharedLayoutManager.glyphRange(
            forCharacterRange: NSRange(
                location: location,
                length: max(1, min(range.length, storage.length - location))
            ),
            actualCharacterRange: nil
        )
        let onThisPage = NSIntersectionRange(
            wanted, sharedLayoutManager.glyphRange(for: container)
        )
        guard onThisPage.length > 0 else { return nil }

        let bounds = sharedLayoutManager.boundingRect(forGlyphRange: onThisPage, in: container)
        return host.convert(host.viewRect(forFloating: bounds), to: self)
    }

    /// Scrolls `range` into view without disturbing the selection. This is what
    /// the find bar needs: it has already selected the match, and only wants it
    /// revealed — on whichever page actually holds it.
    /// Always scrolls to the *range*, never the caret: the finder reveals a
    /// match before the selection settles, and a caret-based scroll would aim at
    /// the wrong place. If typewriter scrolling is on, the selection change that
    /// follows re-pins the caret anyway.
    func revealCharacterRange(_ range: NSRange) {
        guard range.location != NSNotFound,
              let rect = rect(forCharacterRange: range)
        else { return }
        // Padding so a match never lands flush against the viewport edge.
        scrollToVisible(rect.insetBy(dx: 0, dy: -80))
    }

    /// Selects `range` and scrolls it into view, whichever page it lives on.
    /// This is what outline jumps, find results, and reopen-last-position use;
    /// a page view's own `scrollRangeToVisible` only understands its container.
    func scroll(toCharacterRange range: NSRange) {
        guard range.location != NSNotFound, range.location <= storage.length else { return }
        let clamped = NSRange(
            location: range.location,
            length: min(range.length, storage.length - range.location)
        )
        guard let host = pageView(forCharacterIndex: clamped.location) else { return }
        host.setSelectedRange(clamped)
        window?.makeFirstResponder(host)
        revealCharacterRange(clamped)
    }

    /// Scrolls to the sidebar box anchored at `anchor`, enters it and selects
    /// `range` in its own text — a project search match inside the box. The
    /// box can be parked on another page from its anchor, so this scrolls to
    /// the box, not the anchor. Does nothing if no box is anchored there any
    /// more (the text changed since the search).
    func revealSidebar(anchor: Int, selecting range: NSRange) {
        guard anchor >= 0, anchor < storage.length,
              let sidebar = storage.attribute(.attachment, at: anchor, effectiveRange: nil) as? SidebarAttachment
        else { return }
        let id = ObjectIdentifier(sidebar)
        enterSidebar(id)
        guard let view = sidebarViews[id] else { return }
        let length = (view.string as NSString).length
        let location = min(max(0, range.location), length)
        view.setSelectedRange(NSRange(location: location, length: min(range.length, length - location)))
        view.scrollToVisible(view.bounds)
    }

    /// Scrolls to the floating image anchored at `anchor` and selects it — a
    /// project search match in its caption. Like a box, the image can be
    /// drawn on another page from its anchor.
    func revealImage(at anchor: Int) {
        guard let host = pageViews.first(where: { page in
            page.floatingImages.contains { $0.location == anchor }
        }),
              let item = host.floatingImages.first(where: { $0.location == anchor })
        else { return }
        exitSidebar()
        window?.makeFirstResponder(host)
        selectImage(at: anchor, in: host)
        host.scrollToVisible(host.viewRect(forFloating: item.rect).insetBy(dx: 0, dy: -40))
    }

    /// The character range `page` displays.
    func characterRange(ofPage page: Int) -> NSRange {
        guard page >= 0, page < pageViews.count,
              let container = pageViews[page].textContainer
        else { return NSRange(location: 0, length: 0) }
        return sharedLayoutManager.characterRange(
            forGlyphRange: sharedLayoutManager.glyphRange(for: container),
            actualGlyphRange: nil
        )
    }

    /// The pages currently intersecting the viewport.
    func visiblePageViews() -> [PageTextView] {
        guard let clip = enclosingScrollView?.contentView else { return pageViews }
        let visible = clip.bounds
        return pageViews.filter { $0.frame.intersects(visible) }
    }

    // MARK: - Focus

    /// A click on the canvas around the paper (below a short chapter, beside
    /// the page, in the gap between pages) puts the caret in the nearest text,
    /// as a word processor does. Without this the click hit a view that takes
    /// no focus, so focus stayed wherever it was, typically the chapter title,
    /// and no caret appeared in the text.
    override func mouseDown(with event: NSEvent) {
        focusText(nearestTo: convert(event.locationInWindow, from: nil))
    }

    /// Places the caret at the text position nearest `point` (stack
    /// coordinates) and gives its page focus.
    func focusText(nearestTo point: NSPoint) {
        guard !pageViews.isEmpty else { return }
        if enteredSidebar != nil || selectedSidebar != nil {
            exitSidebar()
            selectedSidebar = nil
            needsDisplay = true
        }
        clearImageSelection()
        let page = nearestPageView(to: point)
        let local = page.convert(point, from: self)
        let origin = page.textContainerOrigin
        let size = page.textContainer?.size ?? .zero
        // Clamp into the text column so a point in the margin or off the
        // paper maps to the line level with it.
        let clamped = NSPoint(
            x: min(max(local.x, origin.x), origin.x + size.width - 1),
            y: min(max(local.y, origin.y), origin.y + max(0, size.height - 1))
        )
        let index = min(page.characterIndexForInsertion(at: clamped), storage.length)
        // The end of a page's text is also the start of the next page's: keep
        // it on this page (drawn at the end of its last line) when that's the
        // page clicked beside, as NSTextView itself does.
        let pageRange = characterRange(ofPage: page.pageIndex)
        let onThisPage = pageRange.length > 0
            && index >= pageRange.location && index <= NSMaxRange(pageRange)
        let host = onThisPage ? page : (pageView(forCharacterIndex: index) ?? page)
        window?.makeFirstResponder(host)
        host.setSelectedRange(
            NSRange(location: index, length: 0),
            affinity: onThisPage && index == NSMaxRange(pageRange) ? .upstream : .downstream,
            stillSelecting: false
        )
    }

    /// The page whose paper is nearest `point`, vertically first.
    private func nearestPageView(to point: NSPoint) -> PageTextView {
        pageViews.min { a, b in
            Self.distance(from: point, to: a.frame) < Self.distance(from: point, to: b.frame)
        } ?? pageViews[0]
    }

    private static func distance(from point: NSPoint, to rect: NSRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dy * 10_000 + dx
    }

    /// The insertion point is drawn only by the page view that has focus, and
    /// only inside that view's own page. A click on a page with no text (one
    /// kept alive for a parked image or box) puts the caret at the end of the
    /// chapter, on an earlier page: hand focus to that page so the caret shows.
    func focusPageHoldingCaret() {
        guard let window,
              let current = window.firstResponder as? PageTextView,
              current.pageStack === self
        else { return }
        // Only from a page with no text of its own. Anywhere else the caret
        // is already drawn on the page clicked, including at the end of its
        // last line, which is also the start of the next page.
        guard characterRange(ofPage: current.pageIndex).length == 0 else { return }
        let selection = current.selectedRange()
        guard selection.length == 0,
              let host = pageView(forCharacterIndex: selection.location),
              host !== current
        else { return }
        window.makeFirstResponder(host)
        host.setSelectedRange(selection)
    }

    /// The page view whose container holds `characterIndex`.
    func pageView(forCharacterIndex characterIndex: Int) -> PageTextView? {
        guard sharedLayoutManager.numberOfGlyphs > 0 else { return pageViews.first }
        // After a final newline the caret sits on the empty extra line, which
        // can fall on the next page from the last character.
        if characterIndex >= storage.length,
           let container = sharedLayoutManager.extraLineFragmentTextContainer,
           let page = pageViews.first(where: { $0.textContainer === container }) {
            return page
        }
        let clamped = min(max(0, characterIndex), max(0, storage.length - 1))
        let glyph = sharedLayoutManager.glyphIndexForCharacter(at: clamped)
        guard let container = sharedLayoutManager.textContainer(
            forGlyphAt: glyph, effectiveRange: nil
        ) else { return nil }
        return pageViews.first { $0.textContainer === container }
    }
}

// MARK: - Floating images
//
// This is the payoff of the whole rearchitecture. Every rectangle below is
// expressed in one coordinate space — the page's own text container, origin at
// the text column's top-left — exactly like the printer. There is no
// pre-pagination "proposed" space and no translation between spaces, so the
// old editor's exclusion translation and the top-of-page special cases it
// needed have no counterpart here. An image on a page's first line
// is simply an exclusion at y ≈ 0.

extension PageStackView {

    /// Where one floating image sits: which page, and its rect in that page's
    /// container coordinates.
    struct FloatingPlacement {
        let location: Int
        let page: Int
        let contentRect: NSRect
        let image: NSImage
        /// True when the image sits where its anchor paragraph starts, rather
        /// than at a spot the user dragged it to. Such an image must not let
        /// its exclusion reach up into the line above — see `appendExclusion`.
        var anchoredToParagraph = false
        /// The caption beneath the image, if any, and the height it adds.
        var caption: String?
        var captionFont: NSFont?
        var captionHeight: CGFloat = 0
        var rotationDegrees: Double = 0
        var visibleRect: NSRect { ImageRotation.bounds(of: contentRect, degrees: rotationDegrees) }

        /// The image and its caption together — what text wraps around and
        /// what has to fit on the page.
        var footprintRect: NSRect {
            NSRect(
                x: contentRect.minX,
                y: contentRect.minY,
                width: contentRect.width,
                height: contentRect.height + captionHeight
            )
        }
    }

    /// Gutter between an image and the text that wraps around it. Matches the
    /// printer so screen and paper agree.
    private static let imageGutter: CGFloat = 8

    /// Converts plain image attachments into `FloatingImageAttachment`s — a tiny
    /// inline anchor in the text plus an overlay drawn by the page view — then
    /// lays them out.
    ///
    /// - Parameter joiningImageOnlyLines: whether an image alone on its line
    ///   is joined to the paragraph before it (`ImageOnlyLine`). True for
    ///   images arriving in an edit — a paste or a drop. Anything that merely
    ///   *loads* stored text passes false, so opening a chapter changes
    ///   nothing in it.
    func prepareFloatingImages(joiningImageOnlyLines: Bool = true) {
        guard storage.length > 0 else { return }

        var replacements: [(NSRange, FloatingImageAttachment)] = []
        storage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  !(attachment is FloatingImageAttachment),
                  !(attachment is SidebarAttachment)
            else { return }

            // A floating image draws inside one page's text area, so anything
            // bigger — a dropped or pasted screenshot arrives at its full pixel
            // size — is scaled down to fit it. Left full size, it overran the
            // page with its resize handles off the paper, so it could be neither
            // shrunk nor moved.
            let caption = ImageCaption.normalized(storage.attribute(
                .inklingImageCaption, at: range.location, effectiveRange: nil
            ) as? String)
            let size = fittedFloatingSize(
                Self.displaySize(of: attachment),
                caption: caption,
                at: range.location
            )
            guard size.width > 0, size.height > 0 else { return }
            let floating = FloatingImageAttachment(copying: attachment, displaySize: size)
            floating.position = storage.attribute(
                .inklingFloatingImagePosition, at: range.location, effectiveRange: nil
            ) as? FloatingImagePosition
            floating.importedPlacementHint = storage.attribute(
                .inklingImportedImagePlacementHint, at: range.location, effectiveRange: nil
            ) as? ImportedImagePlacementHint
            floating.caption = caption
            floating.rotationDegrees = ImageRotation.normalized(
                storage.attribute(.inklingImageRotation, at: range.location, effectiveRange: nil) as? Double
            )
            if isPictureBookCanvas, floating.position == nil {
                floating.position = FloatingImagePosition(page: 0, origin: CGPoint(
                    x: (pageLayout.paperSize.width - size.width) / 2,
                    y: (pageLayout.paperSize.height - size.height) / 2
                ))
            }
            replacements.append((range, floating))
        }

        // Descending, so an earlier location can't be invalidated by work done
        // at a later one. (The join is length-preserving, but the ordering
        // documents the intent and survives that changing.)
        for (range, attachment) in replacements.sorted(by: { $0.0.location > $1.0.location }) {
            storage.addAttribute(.attachment, value: attachment, range: range)
            if joiningImageOnlyLines && !isPictureBookCanvas {
                ImageOnlyLine.joinToPrecedingParagraph(in: storage, at: range.location)
            }
        }
        if !replacements.isEmpty {
            rebuildFloatingImageLayout()
        }
    }

    /// `natural` scaled down to fit one page's text area *together with* its
    /// caption. Fitting the image alone to the full page height left no room
    /// for a caption, so a tall image's caption hung off the bottom of the
    /// page. A narrower image can wrap its caption onto more lines, so the
    /// fit is re-checked once after shrinking.
    private func fittedFloatingSize(_ natural: NSSize, caption: String?, at location: Int) -> NSSize {
        let page = isPictureBookCanvas ? pageLayout.paperSize : NSSize(width: pageLayout.contentWidth, height: pageLayout.contentHeight)
        let font = captionFont(at: location)
        return FloatingImagePlacement.fittedSize(natural, within: page) { width in
            caption.map { ImageCaption.height(of: $0, width: width, font: font) } ?? 0
        }
    }

    /// Coalesces a floating-layout rebuild to the next run-loop pass, so a burst
    /// of edits costs one relayout rather than one per edit.
    func scheduleFloatingRebuild() {
        guard !floatingRebuildScheduled else { return }
        floatingRebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.floatingRebuildScheduled = false
            self.rebuildFloatingImageLayout()
        }
    }

    /// Recomputes every floating image's page + rect and installs the resulting
    /// exclusion paths on the page containers they belong to.
    ///
    /// Images are placed in document order, and each one's exclusion is
    /// installed before the next one is measured. That ordering matters twice
    /// over. Measuring every image against a single unwrapped baseline let the
    /// error accumulate — in a real 23-page chapter with eight images, the last
    /// ones were drawn two full pages before the paragraph that introduced
    /// them, because the wrapping added by the earlier seven had pushed the
    /// text down underneath them. But iterating the whole set to a fixed point
    /// instead is unstable: a full-column-width image's own exclusion pushes
    /// down the very paragraph its anchor is measured from, so the image chases
    /// itself down the document and never settles. Measuring each image against
    /// its predecessors only — never against itself — removes the drift without
    /// introducing the feedback.
    func rebuildFloatingImageLayout() {
        floatingLayoutRebuildCount += 1

        // Dragged images and sidebars are pinned to a saved spot, so they don't
        // depend on where the text falls. They form the baseline: no anchored
        // image's exclusion survives from the previous pass, so none can
        // influence the anchor used to build its replacement.
        //
        // The baseline used to be *empty*, with the pinned exclusions re-added
        // straight after. That invalidated and re-laid-out every page holding
        // a pinned image twice per rebuild, and an image drag rebuilds on
        // every mouse-move. `syncExclusions` leaves a page alone when its set
        // is unchanged, so dragging one image now touches only the pages it
        // leaves and enters.
        //
        // The layout must be settled before any exclusion is assigned. An
        // edit that is still pending (inserting a sidebar's anchor, say)
        // leaves the containers' glyph ranges unknown, and a path assigned
        // then never invalidates the stale lines: text was left running full
        // width underneath a sidebar. During a drag this is a no-op, since
        // the previous rebuild already settled everything.
        rebuildPages()
        syncSidebarViews()
        var exclusions = layoutSidebars()
        if isPictureBookCanvas { exclusions.removeAll() }
        var placements = explicitFloatingPlacements()
        for placement in placements { appendExclusion(for: placement, to: &exclusions) }
        installExclusions(exclusions, growingToFit: placements)

        for (location, floating, image) in anchoredFloatingImages() {
            guard let placement = anchoredPlacement(for: floating, at: location, image: image)
            else { continue }
            placements.append(placement)
            appendExclusion(for: placement, to: &exclusions)
            installExclusions(exclusions, growingToFit: placements)
        }

        var drawables: [Int: [(location: Int, rect: NSRect, image: NSImage)]] = [:]
        var captions: [Int: [(rect: NSRect, text: String, font: NSFont)]] = [:]
        for placement in placements {
            drawables[placement.page, default: []].append(
                (placement.location, placement.contentRect, placement.image)
            )
            if let caption = placement.caption, let font = placement.captionFont {
                captions[placement.page, default: []].append((
                    ImageCaption.textRect(below: placement.contentRect, height: placement.captionHeight),
                    caption,
                    font
                ))
            }
        }
        for (index, view) in pageViews.enumerated() {
            // Assigning redraws the page and rebuilds its accessibility
            // elements, so skip the pages this pass didn't change.
            let images = drawables[index] ?? []
            if !Self.sameFloatingImages(view.floatingImages, images) {
                view.floatingImages = images
            }
            let pageCaptions = captions[index] ?? []
            if !Self.sameCaptions(view.floatingCaptions, pageCaptions) {
                view.floatingCaptions = pageCaptions
            }
        }

        positionSidebarViews()
        if isPictureBookCanvas { syncCanvasLayers(placements) }
        needsDisplay = true
    }

    /// The topmost subview of every page, drawing image and sidebar
    /// selection and snap guides over everything on the page.
    private func installSelectionLayer(on page: PageTextView) {
        guard page.canvasSelectionLayer == nil else { return }
        let selection = CanvasOverlayView(frame: page.bounds, order: Int.max) { [weak self, weak page] in
            guard let self, let page else { return }
            self.drawImageSelection(in: page)
            self.drawSidebarSelection(in: page)
            self.drawSnapGuide(in: page)
        }
        page.addSubview(selection)
        page.canvasSelectionLayer = selection
    }

    private func syncCanvasLayers(_ placements: [FloatingPlacement]) {
        for (index, page) in pageViews.enumerated() {
            page.canvasImageLayers.forEach { $0.removeFromSuperview() }
            page.canvasImageLayers = placements.filter { $0.page == index }.map { placement in
                let layer = CanvasOverlayView(frame: page.bounds, order: placement.location) { [weak page] in
                    guard let page else { return }
                    ImageRotation.draw(placement.image, in: page.viewRect(forFloating: placement.contentRect),
                                       degrees: placement.rotationDegrees)
                    if let caption = placement.caption, let font = placement.captionFont {
                        let rect = ImageCaption.textRect(below: placement.visibleRect, height: placement.captionHeight)
                        ImageCaption.draw(caption, in: page.viewRect(forFloating: rect), font: font)
                    }
                }
                page.addSubview(layer)
                return layer
            }
            installSelectionLayer(on: page)
            page.sortSubviews({ lhs, rhs, _ in
                let lhsOrder = (lhs as? CanvasOverlayView)?.order ?? (lhs as? SidebarTextView)?.canvasLayerOrder ?? 0
                let rhsOrder = (rhs as? CanvasOverlayView)?.order ?? (rhs as? SidebarTextView)?.canvasLayerOrder ?? 0
                if lhsOrder == rhsOrder { return .orderedSame }
                return lhsOrder < rhsOrder ? .orderedAscending : .orderedDescending
            }, context: nil)
            page.canvasSelectionLayer?.needsDisplay = true
            page.needsDisplay = true
        }
    }

    private var selectedCanvasLayer: Int? {
        selectedSidebar.flatMap { sidebarAnchorRange(for: $0)?.location } ?? selectedImageLocation
    }

    func moveCanvasLayer(forward: Bool) {
        guard isPictureBookCanvas, let selected = selectedCanvasLayer else { return }
        var layers: [Int] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if value is SidebarAttachment || value is FloatingImageAttachment { layers.append(range.location) }
        }
        guard let index = layers.firstIndex(of: selected) else { return }
        let neighbor = index + (forward ? 1 : -1)
        guard layers.indices.contains(neighbor) else { return }
        swapCanvasLayers(selected, layers[neighbor], actionName: forward ? "Bring Forward" : "Send Backward")
    }

    private func swapCanvasLayers(_ first: Int, _ second: Int, actionName: String) {
        guard first < storage.length, second < storage.length else { return }
        let firstRange = NSRange(location: first, length: 1)
        let secondRange = NSRange(location: second, length: 1)
        let firstAnchor = storage.attributedSubstring(from: firstRange)
        let secondAnchor = storage.attributedSubstring(from: secondRange)
        let sidebar = firstAnchor.attribute(.attachment, at: 0, effectiveRange: nil) as? SidebarAttachment
        exitSidebar()
        clearImageSelection()
        selectedSidebar = nil
        storage.beginEditing()
        storage.replaceCharacters(in: firstRange, with: secondAnchor)
        storage.replaceCharacters(in: secondRange, with: firstAnchor)
        storage.endEditing()
        undoManager?.registerUndo(withTarget: self) { stack in
            stack.swapCanvasLayers(second, first, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
        rebuildFloatingImageLayout()
        if let page = pageViews.first {
            if let sidebar {
                selectSidebar(ObjectIdentifier(sidebar), in: page)
            } else {
                selectImage(at: second, in: page)
            }
            page.didChangeText()
        }
    }

    private static func sameFloatingImages(
        _ lhs: [(location: Int, rect: NSRect, image: NSImage)],
        _ rhs: [(location: Int, rect: NSRect, image: NSImage)]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.location == $1.location && $0.rect == $1.rect && $0.image === $1.image
        }
    }

    private static func sameCaptions(
        _ lhs: [(rect: NSRect, text: String, font: NSFont)],
        _ rhs: [(rect: NSRect, text: String, font: NSFont)]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.rect == $1.rect && $0.text == $1.text && $0.font == $1.font
        }
    }

    private func appendExclusion(
        for placement: FloatingPlacement,
        to exclusions: inout [Int: [NSBezierPath]]
    ) {
        guard !isPictureBookCanvas, var rect = FloatingImagePlacement.exclusionRect(
            contentRect: placement.footprintRect,
            contentWidth: pageLayout.contentWidth,
            gutter: Self.imageGutter,
            topGutter: placement.anchoredToParagraph ? 0 : nil
        ) else { return }

        if placement.anchoredToParagraph {
            // Placements are measured before the final layout settles, so an
            // image's top can land a fraction of a point above its own
            // paragraph's line. That is enough for TextKit to count the line
            // *above* as overlapped and narrow it. Rounding the exclusion's top
            // down-page absorbs that noise; a sub-point shift is invisible.
            let snapped = rect.minY.rounded(.up)
            rect = CGRect(
                x: rect.minX,
                y: snapped,
                width: rect.width,
                height: max(0, rect.maxY - snapped)
            )
        }
        exclusions[placement.page, default: []].append(NSBezierPath(rect: rect))
    }

    /// Installs the exclusions gathered so far and re-paginates, keeping alive
    /// any page that exists only to hold a parked image or sidebar.
    private func installExclusions(
        _ exclusions: [Int: [NSBezierPath]],
        growingToFit placements: [FloatingPlacement]
    ) {
        let lastImagePage = placements.map(\.page).max() ?? -1
        let lastSidebarPage = sidebarPlacements.values.map(\.page).max() ?? -1
        let lastAnchoredPage = min(
            FloatingImagePosition.maximumPageIndex,
            max(lastImagePage, lastSidebarPage)
        )
        minimumPageCount = lastAnchoredPage >= 0 ? max(1, lastAnchoredPage + 1) : 1
        while pageCount < minimumPageCount { appendPage() }

        syncExclusions(exclusions)
        // Wrapping pushes text down, which can need another page.
        rebuildPages()
    }

    /// Assigns each page's exclusion paths, skipping pages whose paths are
    /// already what they should be.
    ///
    /// The skip matters a great deal. Setting `exclusionPaths` invalidates that
    /// container's layout whether or not the value actually changed, and the
    /// document-order sweep calls this once per image. Reassigning every page
    /// every time therefore re-laid-out the whole chapter once per image —
    /// quadratic in a chapter's image count, and the dominant cost of a rebuild
    /// in an image-heavy chapter. Only the page an image lands on changes on
    /// any given pass.
    private func syncExclusions(_ exclusions: [Int: [NSBezierPath]]) {
        for (index, view) in pageViews.enumerated() {
            guard let container = view.textContainer else { continue }
            let wanted = exclusions[index] ?? []
            if !Self.exclusionPathsMatch(container.exclusionPaths, wanted) {
                container.exclusionPaths = wanted
            }
        }
    }

    /// Every path this class builds is a plain rect, so comparing bounds in
    /// order is an exact comparison.
    private static func exclusionPathsMatch(_ lhs: [NSBezierPath], _ rhs: [NSBezierPath]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where a.bounds != b.bounds { return false }
        return true
    }

    /// Images the user has dragged to a fixed spot on a page.
    private func explicitFloatingPlacements() -> [FloatingPlacement] {
        var placements: [FloatingPlacement] = []
        forEachFloatingImage { location, floating, image in
            guard let savedPosition = floating.position else { return }
            // A damaged placement falls back to following the text (the
            // anchored pass runs after this one) rather than dropping the
            // image from every page.
            guard savedPosition.isValidForPersistence else {
                floating.position = nil
                return
            }
            normalizePosition(of: floating, at: location)
            let position = floating.position ?? savedPosition
            // The paper origin converts straight to container coordinates.
            placements.append(withCaption(FloatingPlacement(
                location: location,
                page: position.page,
                contentRect: FloatingImagePlacement.contentRect(
                    origin: position.origin,
                    imageSize: floating.displaySize,
                    leftMargin: pageLayout.leftMargin,
                    topMargin: pageLayout.topMargin
                ),
                image: image
            ), of: floating))
        }
        return placements
    }

    /// Images with no saved position, in document order — the order they have
    /// to be measured and wrapped in.
    private func anchoredFloatingImages() -> [(Int, FloatingImageAttachment, NSImage)] {
        var result: [(Int, FloatingImageAttachment, NSImage)] = []
        forEachFloatingImage { location, floating, image in
            guard floating.position == nil else { return }
            result.append((location, floating, image))
        }
        return result
    }

    private func forEachFloatingImage(
        _ body: (Int, FloatingImageAttachment, NSImage) -> Void
    ) {
        storage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            guard let floating = value as? FloatingImageAttachment,
                  let image = floating.displayImage,
                  floating.displaySize.width > 0,
                  floating.displaySize.height > 0
            else { return }
            body(range.location, floating, image)
        }
    }

    /// An un-placed image floats beside its anchor character's own line, so it
    /// lands where the text actually references it. The line's rect is already
    /// page-local, so this needs no translation — the case the single-container
    /// editor had to special-case and got wrong.
    ///
    /// An image imported from Word with a paragraph-relative anchor is measured
    /// from its paragraph's first line instead; see `ImportedImageAnchor`.
    private func anchoredPlacement(
        for floating: FloatingImageAttachment,
        at location: Int,
        image: NSImage
    ) -> FloatingPlacement? {
        let measurementLocation = ImportedImageAnchor.measurementLocation(
            for: floating.importedPlacementHint,
            attachmentLocation: location,
            in: storage
        )
        let glyphRange = sharedLayoutManager.glyphRange(
            forCharacterRange: NSRange(location: measurementLocation, length: 1),
            actualCharacterRange: nil
        )
        guard glyphRange.length > 0,
              let container = sharedLayoutManager.textContainer(
                  forGlyphAt: glyphRange.location, effectiveRange: nil
              ),
              let page = pageViews.firstIndex(where: { $0.textContainer === container })
        else { return nil }

        let lineRect = sharedLayoutManager.lineFragmentRect(
            forGlyphAt: glyphRange.location, effectiveRange: nil
        )
        if let hint = floating.importedPlacementHint {
            let origin = FloatingImagePlacement.approximatedOrigin(
                for: hint,
                anchorLineRect: lineRect,
                imageSize: floating.displaySize,
                paperSize: pageLayout.paperSize,
                leftMargin: pageLayout.leftMargin,
                topMargin: pageLayout.topMargin,
                contentWidth: pageLayout.contentWidth,
                contentHeight: pageLayout.contentHeight
            )
            var rect = FloatingImagePlacement.contentRect(
                origin: origin,
                imageSize: floating.displaySize,
                leftMargin: pageLayout.leftMargin,
                topMargin: pageLayout.topMargin
            )
            var targetPage = page
            let captionHeight = self.captionHeight(of: floating, width: rect.width, at: location)
            // Word paginated this document differently than Inkling does, so an
            // imported offset can drop a tall image past the bottom of the page
            // its paragraph landed on. Same rule as an un-hinted image: park it
            // at the top of the next page rather than let it bleed. Skipping
            // this left the image hanging off the page bottom *and* pushed its
            // own paragraph onto the following page, stranding the two apart.
            if rect.minY > 0, rect.maxY + captionHeight > pageLayout.contentHeight {
                targetPage = page + 1
                rect.origin.y = 0
            }
            return withCaption(FloatingPlacement(
                location: location,
                page: targetPage,
                contentRect: rect,
                image: image,
                anchoredToParagraph: true
            ), of: floating)
        }
        // If the image can't fit in what's left of this page, park it at the top
        // of the next one rather than let it run past the bottom margin. The
        // caption counts: an image must not leave its caption on another page.
        let width = min(floating.displaySize.width, pageLayout.contentWidth)
        let footprintHeight = floating.displaySize.height
            + captionHeight(of: floating, width: width, at: location)
        let fits = lineRect.minY + footprintHeight <= pageLayout.contentHeight
        let targetPage = fits ? page : page + 1
        let y = fits ? lineRect.minY : 0

        return withCaption(FloatingPlacement(
            location: location,
            page: targetPage,
            contentRect: NSRect(
                x: 0,
                y: y,
                width: width,
                height: floating.displaySize.height
            ),
            image: image,
            anchoredToParagraph: true
        ), of: floating)
    }

    /// The font a caption is set in: small italic in the family of the text
    /// the image is anchored in. Matches the printer.
    private func captionFont(at location: Int) -> NSFont {
        let textFont = location < storage.length
            ? storage.attribute(.font, at: location, effectiveRange: nil) as? NSFont
            : nil
        return ImageCaption.font(near: textFont)
    }

    private func captionHeight(of floating: FloatingImageAttachment, width: CGFloat, at location: Int) -> CGFloat {
        guard floating.caption != nil else { return 0 }
        return ImageCaption.height(of: floating.caption, width: width, font: captionFont(at: location))
    }

    /// `placement` with its image's caption measured and attached.
    private func withCaption(
        _ placement: FloatingPlacement,
        of floating: FloatingImageAttachment
    ) -> FloatingPlacement {
        var placement = placement
        placement.rotationDegrees = isPictureBookCanvas ? floating.rotationDegrees : 0
        guard let caption = ImageCaption.normalized(floating.caption) else { return placement }
        let font = captionFont(at: placement.location)
        placement.caption = caption
        placement.captionFont = font
        placement.captionHeight = ImageCaption.height(
            of: caption, width: placement.visibleRect.width, font: font
        )
        return placement
    }

    /// The image plus its caption, for keeping a dragged image's caption on
    /// the paper too.
    func footprintSize(of floating: FloatingImageAttachment, at location: Int) -> NSSize {
        NSSize(
            width: floating.displaySize.width,
            height: floating.displaySize.height
                + captionHeight(of: floating, width: floating.displaySize.width, at: location)
        )
    }

    // MARK: - Image captions

    /// Selects the image at `location`, as pressing it does.
    func selectImage(at location: Int, in pageView: PageTextView) {
        selectedImageLocation = location
        pageView.setSelectedRange(NSRange(location: location, length: 1))
        pageViews.forEach { $0.needsDisplay = true }
    }

    @objc func editSelectedImageCaption(_ sender: Any?) {
        guard let location = selectedImageLocation else { return }
        editCaption(ofImageAt: location)
    }

    @objc func removeSelectedImageCaption(_ sender: Any?) {
        guard let location = selectedImageLocation else { return }
        setCaption(nil, ofImageAt: location)
    }

    /// Opens nonmodal image controls beside the selected image. The multiline
    /// caption field and placement toggle stay visible while the author refers
    /// to surrounding prose, unlike the old modal single-line alert.
    func editCaption(ofImageAt location: Int) {
        guard let attachment = floatingAttachment(at: location),
              let pageView = pageViews.first(where: { view in
                  view.floatingImages.contains { $0.location == location }
              }),
              let item = pageView.floatingImages.first(where: { $0.location == location })
        else { return }

        selectedImageLocation = location
        imageInspectorPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 360, height: isPictureBookCanvas ? 260 : 220)
        popover.contentViewController = NSHostingController(rootView: ImageInspectorView(
            caption: attachment.caption,
            followsText: attachment.position == nil,
            allowsTextFlow: !isPictureBookCanvas,
            rotationDegrees: isPictureBookCanvas ? attachment.rotationDegrees : nil,
            widthInches: Double(attachment.displaySize.width / 72),
            onApply: { [weak self, weak popover, weak attachment] caption, followsText, rotation, width in
                if let self, let attachment {
                    self.applyImageSettings(
                        caption: caption, followsText: followsText, rotation: rotation,
                        width: width * 72, to: attachment
                    )
                }
                popover?.close()
            },
            onRemoveCaption: { [weak self, weak attachment] in
                guard let self, let attachment, let location = self.location(of: attachment) else { return }
                self.setCaption(nil, ofImageAt: location)
            }
        ))
        imageInspectorPopover = popover
        popover.show(
            relativeTo: pageView.viewRect(forFloating: item.rect),
            of: pageView,
            preferredEdge: .maxX
        )
    }

    /// The popover's Apply, as one undo step. Takes the attachment rather than
    /// a character index because the popover outlives the click that opened
    /// it: text edited meanwhile would shift a remembered index onto another
    /// image. Does nothing if the image has since been deleted.
    func applyImageSettings(
        caption: String, followsText: Bool, rotation: Double? = nil, width: CGFloat? = nil,
        to attachment: FloatingImageAttachment
    ) {
        guard let location = location(of: attachment) else { return }
        let captionChanged = ImageCaption.normalized(caption) != attachment.caption
        let placementChanged = followsText != (attachment.position == nil)
        let requestedRotation = rotation.map { ImageRotation.normalized($0) }
        let rotationChanged = isPictureBookCanvas && requestedRotation.map { $0 != attachment.rotationDegrees } == true
        let widthChanged = isPictureBookCanvas && width.map {
            $0.isFinite && $0 > 0 && abs($0 - attachment.displaySize.width) > 0.01
        } == true
        guard captionChanged || placementChanged || rotationChanged || widthChanged else { return }
        undoManager?.beginUndoGrouping()
        setCaption(caption, ofImageAt: location)
        setImageFollowsText(followsText, at: location)
        if rotationChanged || widthChanged {
            rotateImage(
                at: location, to: requestedRotation ?? attachment.rotationDegrees,
                width: widthChanged ? width : nil
            )
        }
        undoManager?.endUndoGrouping()
        undoManager?.setActionName("Edit Image")
    }

    func rotateImage(at location: Int, to degrees: Double, width: CGFloat? = nil) {
        guard isPictureBookCanvas, let image = floatingAttachment(at: location),
              let position = currentPosition(ofImageAt: location) else { return }
        let angle = ImageRotation.normalized(degrees)
        let oldSize = image.displaySize
        let requestedWidth = width.map { min(max($0, 1), hypot(pageLayout.paperSize.width, pageLayout.paperSize.height)) } ?? oldSize.width
        let desiredSize = CGSize(width: requestedWidth, height: oldSize.height * (requestedWidth / oldSize.width))
        let size = ImageRotation.fittedSize(desiredSize, degrees: angle, paperSize: pageLayout.paperSize) { width in
            self.captionHeight(of: image, width: width, at: location)
        }
        guard angle != image.rotationDegrees || size != oldSize else { return }
        var centered = position
        centered.origin.x += (oldSize.width - size.width) / 2
        centered.origin.y += (oldSize.height - size.height) / 2
        applyRotation(angle, size: size, position: centered, to: image)
    }

    private func applyRotation(
        _ angle: Double, size: NSSize, position: FloatingImagePosition?, to image: FloatingImageAttachment
    ) {
        guard let location = location(of: image) else { return }
        let oldAngle = image.rotationDegrees
        let oldSize = image.displaySize
        let oldPosition = image.position
        image.rotationDegrees = angle
        setImageGeometry(size: size, position: position, importedPlacementHint: nil, at: location)
        undoManager?.registerUndo(withTarget: self) { stack in
            stack.applyRotation(oldAngle, size: oldSize, position: oldPosition, to: image)
        }
        undoManager?.setActionName(angle == oldAngle ? "Resize Image" : "Rotate Image")
        pageViews.first?.didChangeText()
    }

    @objc func followSelectedImageText(_ sender: Any?) {
        guard let location = selectedImageLocation else { return }
        setImageFollowsText(true, at: location)
    }

    @objc func lockSelectedImageToPage(_ sender: Any?) {
        guard let location = selectedImageLocation else { return }
        setImageFollowsText(false, at: location)
    }

    private func setImageFollowsText(_ followsText: Bool, at location: Int) {
        guard !isPictureBookCanvas else { return }
        guard let attachment = floatingAttachment(at: location) else { return }
        let oldPosition = attachment.position
        let oldHint = attachment.importedPlacementHint
        let newPosition = followsText ? nil : currentPosition(ofImageAt: location)
        let newHint = followsText ? oldHint : nil
        guard oldPosition != newPosition || oldHint != newHint else { return }

        attachment.position = newPosition
        attachment.importedPlacementHint = newHint
        undoManager?.registerUndo(withTarget: self) { stack in
            guard let location = stack.location(of: attachment) else { return }
            stack.setImagePlacement(
                oldPosition,
                importedPlacementHint: oldHint,
                at: location,
                actionName: "Change Image Placement"
            )
        }
        undoManager?.setActionName("Change Image Placement")
        rebuildFloatingImageLayout()
        pageViews.first?.didChangeText()
    }

    private func setImagePlacement(
        _ position: FloatingImagePosition?,
        importedPlacementHint: ImportedImagePlacementHint?,
        at location: Int,
        actionName: String
    ) {
        guard let attachment = floatingAttachment(at: location) else { return }
        let previousPosition = attachment.position
        let previousHint = attachment.importedPlacementHint
        attachment.position = position
        attachment.importedPlacementHint = importedPlacementHint
        undoManager?.registerUndo(withTarget: self) { stack in
            guard let location = stack.location(of: attachment) else { return }
            stack.setImagePlacement(
                previousPosition,
                importedPlacementHint: previousHint,
                at: location,
                actionName: actionName
            )
        }
        undoManager?.setActionName(actionName)
        rebuildFloatingImageLayout()
        pageViews.first?.didChangeText()
    }

    private func currentPosition(ofImageAt location: Int) -> FloatingImagePosition? {
        for (page, view) in pageViews.enumerated() {
            guard let item = view.floatingImages.first(where: { $0.location == location }) else { continue }
            return FloatingImagePosition(
                page: page,
                origin: CGPoint(
                    x: item.rect.minX + pageLayout.leftMargin,
                    y: item.rect.minY + pageLayout.topMargin
                )
            )
        }
        return nil
    }

    /// Sets (or, with nil or blank text, removes) the caption of the image at
    /// `location`, with undo.
    func setCaption(_ caption: String?, ofImageAt location: Int) {
        guard let attachment = floatingAttachment(at: location) else { return }
        let old = attachment.caption
        let new = ImageCaption.normalized(caption)
        guard old != new else { return }

        let oldPosition = attachment.position
        attachment.caption = new
        // A longer caption can push a fixed image up to keep both on the
        // paper, so undo has to put the image back as well as the words.
        normalizePosition(of: attachment, at: location)
        let actionName = new == nil ? "Remove Caption" : "Edit Caption"
        undoManager?.registerUndo(withTarget: self) { stack in
            guard let location = stack.location(of: attachment) else { return }
            stack.restoreCaption(old, position: oldPosition, ofImageAt: location, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
        rebuildFloatingImageLayout()
        // Like a move, a caption lives on the attachment rather than in the
        // characters, so no storage edit fires. Tell the delegate directly or
        // the change never reaches the chapter's bodyData.
        pageViews.first?.didChangeText()
    }

    /// Undo/redo for `setCaption`: puts back an exact caption and position
    /// pair, without re-clamping, and registers the inverse.
    private func restoreCaption(
        _ caption: String?,
        position: FloatingImagePosition?,
        ofImageAt location: Int,
        actionName: String
    ) {
        guard let attachment = floatingAttachment(at: location) else { return }
        let currentCaption = attachment.caption
        let currentPosition = attachment.position
        attachment.caption = caption
        attachment.position = position
        undoManager?.registerUndo(withTarget: self) { stack in
            guard let location = stack.location(of: attachment) else { return }
            stack.restoreCaption(
                currentCaption, position: currentPosition, ofImageAt: location, actionName: actionName
            )
        }
        undoManager?.setActionName(actionName)
        rebuildFloatingImageLayout()
        pageViews.first?.didChangeText()
    }

    // MARK: - Dragging an image between pages
    //
    // The single-container editor had to convert a dragged point back to a
    // page, inferring it from a Y offset in a synthetic stacked space. Here the page is simply the
    // page view the cursor is over, and because each page view *is* its sheet of
    // paper, view coordinates are already paper coordinates. Dragging an image
    // onto another page is the same code path as moving it within one.

    struct ImageMoveSession {
        let location: Int
        /// Where inside the image the user grabbed, so it doesn't jump to the
        /// cursor on the first drag event.
        let grabOffset: NSSize
        /// The image plus its caption, so the pair stays on the paper.
        let size: NSSize
        let startPosition: FloatingImagePosition?
        let startImportedPlacementHint: ImportedImagePlacementHint?
    }

    private static let snapThreshold: CGFloat = 10

    /// Starts a move if `point` (in `pageView`'s coordinates) is on an image.
    func beginImageDrag(at point: NSPoint, in pageView: PageTextView) -> Bool {
        guard let hit = pageView.floatingImage(at: point),
              let attachment = floatingAttachment(at: hit.location)
        else { return false }

        let rect = pageView.viewRect(forFloating: hit.rect)
        moveSession = ImageMoveSession(
            location: hit.location,
            grabOffset: NSSize(width: point.x - rect.minX, height: point.y - rect.minY),
            size: footprintSize(of: attachment, at: hit.location),
            startPosition: attachment.position,
            startImportedPlacementHint: attachment.importedPlacementHint
        )
        // Pressing an image also selects it, which is what reveals the resize
        // handles for the next gesture.
        selectedImageLocation = hit.location
        pageView.setSelectedRange(NSRange(location: hit.location, length: 1))
        pageViews.forEach { $0.needsDisplay = true }
        window?.makeFirstResponder(pageView)
        return true
    }

    /// Moves the dragged image to follow the cursor, across pages if needed.
    func continueImageDrag(with event: NSEvent) -> Bool {
        guard let session = moveSession,
              let attachment = floatingAttachment(at: session.location)
        else { return false }

        autoscroll(with: event)
        let stackPoint = convert(event.locationInWindow, from: nil)

        // Whichever page the cursor is over is the image's new page.
        let page = min(max(0, targetPage(forStackY: stackPoint.y)), max(0, pageCount - 1))
        let paper = paperFrame(forPage: page)
        var origin = CGPoint(
            x: stackPoint.x - paper.minX - session.grabOffset.width,
            y: stackPoint.y - paper.minY - session.grabOffset.height
        )

        let snap = FloatingImagePlacement.horizontalSnap(
            originX: origin.x,
            imageWidth: session.size.width,
            leftMargin: pageLayout.leftMargin,
            contentWidth: pageLayout.contentWidth,
            threshold: Self.snapThreshold
        )
        origin.x = snap.x
        activeSnapGuide = snap.guide
        activeSnapPage = page

        attachment.position = FloatingImagePosition(
            page: page,
            origin: FloatingImagePlacement.clampedOrigin(
                origin, imageSize: session.size, paperSize: pageLayout.paperSize
            )
        )
        if isPictureBookCanvas, attachment.rotationDegrees != 0 {
            attachment.position = FloatingImagePosition(page: page, origin: origin)
            normalizePosition(of: attachment, at: session.location)
        }
        attachment.importedPlacementHint = nil
        rebuildFloatingImageLayout()
        return true
    }

    /// Commits the move, with undo, if the image actually moved. A plain click
    /// that merely lands on an image must not dirty the document.
    func endImageDrag() -> Bool {
        guard let session = moveSession else { return false }
        moveSession = nil
        activeSnapGuide = nil
        activeSnapPage = nil
        needsDisplay = true

        guard let attachment = floatingAttachment(at: session.location),
              attachment.position != session.startPosition
                || attachment.importedPlacementHint != session.startImportedPlacementHint
        else { return true }

        setFloatingPosition(
            attachment.position,
            importedPlacementHint: attachment.importedPlacementHint,
            from: session.startPosition,
            previousImportedPlacementHint: session.startImportedPlacementHint,
            at: session.location
        )
        return true
    }

    private func setFloatingPosition(
        _ new: FloatingImagePosition?,
        importedPlacementHint newHint: ImportedImagePlacementHint?,
        from old: FloatingImagePosition?,
        previousImportedPlacementHint oldHint: ImportedImagePlacementHint?,
        at location: Int
    ) {
        guard let attachment = floatingAttachment(at: location) else { return }
        attachment.position = new
        attachment.importedPlacementHint = newHint
        undoManager?.registerUndo(withTarget: self) { stack in
            guard let location = stack.location(of: attachment) else { return }
            stack.setFloatingPosition(
                old,
                importedPlacementHint: oldHint,
                from: new,
                previousImportedPlacementHint: newHint,
                at: location
            )
        }
        undoManager?.setActionName("Move Image")
        rebuildFloatingImageLayout()
        // Position lives on the attachment, not in the character stream, so no
        // storage edit fires. Tell the delegate directly or the move never gets
        // encoded into the chapter's bodyData.
        pageViews.first?.didChangeText()
    }

    /// The page whose paper (or the gap below it) contains `y`.
    func targetPage(forStackY y: CGFloat) -> Int {
        pageLayout.pageIndex(atY: y - Self.canvasPadding)
    }

    func floatingAttachment(at location: Int) -> FloatingImageAttachment? {
        guard location >= 0, location < storage.length else { return nil }
        return storage.attribute(
            .attachment, at: location, effectiveRange: nil
        ) as? FloatingImageAttachment
    }

    /// Where `attachment` sits in the storage now, or nil once it's gone. For
    /// UI that outlives a single event (the image popover): text edited in
    /// the meantime shifts a remembered character index onto another image.
    func location(of attachment: FloatingImageAttachment) -> Int? {
        var found: Int?
        storage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: storage.length)
        ) { value, range, stop in
            if (value as? FloatingImageAttachment) === attachment {
                found = range.location
                stop.pointee = true
            }
        }
        return found
    }

    /// Whether editing `range` would take a floating image or a sidebar box
    /// with it. Such an edit is refused unless the range is exactly the one
    /// object the author has selected — that's how an image or a box is
    /// deliberately deleted. A box holds its own text, so sweeping it away by
    /// typing over a selection that happened to span its anchor lost it.
    func containsProtectedObject(in range: NSRange) -> Bool {
        guard range.location != NSNotFound,
              range.length > 0,
              NSMaxRange(range) <= storage.length
        else { return false }
        if range.length == 1 {
            if range.location == selectedImageLocation { return false }
            if let id = selectedSidebar, sidebarAnchorRange(for: id) == range { return false }
        }

        var containsObject = false
        storage.enumerateAttribute(.attachment, in: range) { value, _, stop in
            if value is FloatingImageAttachment || value is SidebarAttachment {
                containsObject = true
                stop.pointee = true
            }
        }
        return containsObject
    }

    /// Draws the vertical snap guide on the page currently being dragged over.
    func drawSnapGuide(in pageView: PageTextView) {
        guard let guide = activeSnapGuide, activeSnapPage == pageView.pageIndex else { return }
        let x: CGFloat
        switch guide {
        case .left: x = pageLayout.leftMargin
        case .center: x = pageLayout.leftMargin + pageLayout.contentWidth / 2
        case .right: x = pageLayout.leftMargin + pageLayout.contentWidth
        }
        NSColor.systemBlue.withAlphaComponent(0.7).setStroke()
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: pageLayout.topMargin))
        path.line(to: NSPoint(x: x, y: pageLayout.paperSize.height - pageLayout.bottomMargin))
        path.lineWidth = 1
        path.stroke()
    }

    // MARK: - Selecting and resizing an image

    struct ImageResizeSession {
        let location: Int
        let handle: PageResizeHandle
        /// Press point, in the page view's coordinates. Used only for the
        /// initial handle hit-test at mouse-down.
        let startPoint: NSPoint
        /// Press point in window coordinates, used for every drag delta
        /// afterward — see the comment in `continueImageResize` on why the
        /// delta can't be recomputed through the page view on each step.
        let startWindowPoint: NSPoint
        let originalSize: NSSize
        let originalPosition: FloatingImagePosition?
        let originalImportedPlacementHint: ImportedImagePlacementHint?
        let effectivePosition: FloatingImagePosition
    }

    /// Clears any image selection and cancels an in-flight gesture.
    func clearImageSelection() {
        guard selectedImageLocation != nil || resizeSession != nil || moveSession != nil else {
            return
        }
        selectedImageLocation = nil
        resizeSession = nil
        moveSession = nil
        activeSnapGuide = nil
        activeSnapPage = nil
        needsDisplay = true
        pageViews.forEach { $0.needsDisplay = true }
    }

    /// The page view showing the image anchored at `location`, and that image's
    /// rect in the view's coordinates.
    func selectedImageRect(in pageView: PageTextView) -> NSRect? {
        guard let location = selectedImageLocation,
              let item = pageView.floatingImages.first(where: { $0.location == location })
        else { return nil }
        let rect = pageView.viewRect(forFloating: item.rect)
        let rotation = isPictureBookCanvas ? floatingAttachment(at: location)?.rotationDegrees ?? 0 : 0
        return ImageRotation.bounds(of: rect, degrees: rotation)
    }

    /// Resize handles for `imageRect`, sized so they stay constant on screen
    /// regardless of the canvas magnification.
    func handleRects(for imageRect: NSRect) -> [(PageResizeHandle, NSRect)] {
        let magnification = enclosingScrollView?.magnification ?? 1
        let size = 11 / max(magnification, 0.01)
        let half = size / 2
        var points: [(PageResizeHandle, NSPoint)] = [
            (.topLeft, NSPoint(x: imageRect.minX, y: imageRect.minY)),
            (.topRight, NSPoint(x: imageRect.maxX, y: imageRect.minY)),
            (.bottomLeft, NSPoint(x: imageRect.minX, y: imageRect.maxY)),
            (.bottomRight, NSPoint(x: imageRect.maxX, y: imageRect.maxY)),
        ]
        if isPictureBookCanvas {
            points += [
                (.top, NSPoint(x: imageRect.midX, y: imageRect.minY)),
                (.right, NSPoint(x: imageRect.maxX, y: imageRect.midY)),
                (.bottom, NSPoint(x: imageRect.midX, y: imageRect.maxY)),
                (.left, NSPoint(x: imageRect.minX, y: imageRect.midY)),
            ]
        }
        return points.map { handle, point in
            var center = point
            if isPictureBookCanvas {
                // Keep the full handle and its stroke inside the paper's hit area.
                let inset = half + 2 / max(magnification, 0.01)
                center.x = min(max(center.x, inset), pageLayout.paperSize.width - inset)
                center.y = min(max(center.y, inset), pageLayout.paperSize.height - inset)
            }
            return (handle, NSRect(x: center.x - half, y: center.y - half, width: size, height: size))
        }
    }

    /// Starts a resize if `point` is on a handle of the selected image.
    /// `windowPoint` is the same event's location in window coordinates —
    /// see the comment in `continueImageResize` for why the drag tracks that
    /// instead of re-converting through `pageView` on every step.
    func beginImageResize(at point: NSPoint, windowPoint: NSPoint, in pageView: PageTextView) -> Bool {
        guard let location = selectedImageLocation,
              let imageRect = selectedImageRect(in: pageView),
              let attachment = floatingAttachment(at: location)
        else { return false }

        // Generous slop so the small corner targets are easy to grab, scaled so
        // they stay a constant size on screen at any zoom.
        let slop = 8 / max(enclosingScrollView?.magnification ?? 1, 0.01)
        let rects = handleRects(for: imageRect)
        let hits = rects.filter { $0.1.insetBy(dx: -slop, dy: -slop).contains(point) }
        guard let handle = hits.min(by: { first, second in
            hypot(first.1.midX - point.x, first.1.midY - point.y)
                < hypot(second.1.midX - point.x, second.1.midY - point.y)
        })?.0 else { return false }

        resizeSession = ImageResizeSession(
            location: location,
            handle: handle,
            startPoint: point,
            startWindowPoint: windowPoint,
            originalSize: attachment.displaySize,
            originalPosition: attachment.position,
            originalImportedPlacementHint: attachment.importedPlacementHint,
            effectivePosition: FloatingImagePosition(
                page: pageView.pageIndex,
                origin: isPictureBookCanvas ? attachment.position?.origin ?? imageRect.origin : imageRect.origin
            )
        )
        return true
    }

    func continueImageResize(with event: NSEvent, in pageView: PageTextView) -> Bool {
        guard let session = resizeSession else { return false }
        // The delta is computed from window coordinates, not by re-converting
        // through `pageView` on every drag step. Resizing calls `setImageSize`,
        // which triggers `rebuildFloatingImageLayout` — and repagination trims
        // the page stack down to `minimumPageCount` before growing it back out
        // to fit floating images, which can tear down and recreate the very
        // page view hosting this drag, mid-gesture. Converting through a page
        // view that got replaced out from under the drag produced wild,
        // discontinuous jumps (observed: a single drag step landing ~1000pt
        // away with the x coordinate unchanged) — that was the "jumps to a
        // different page" / "shrinks to a thumbnail" reports, not a problem
        // with the resize math itself. Window coordinates don't depend on any
        // page view's identity, so they stay correct across a mid-drag rebuild.
        let magnification = max(enclosingScrollView?.magnification ?? 1, 0.01)
        let windowDelta = NSPoint(
            x: event.locationInWindow.x - session.startWindowPoint.x,
            y: event.locationInWindow.y - session.startWindowPoint.y
        )
        // Page content coordinates are flipped (y grows downward); window
        // coordinates are not, so the vertical component inverts.
        let horizontalDelta = session.handle.isVerticalSide ? 0 : windowDelta.x / magnification
        let verticalDelta = session.handle.isHorizontalSide ? 0 : -windowDelta.y / magnification
        if isPictureBookCanvas, let image = floatingAttachment(at: session.location), image.rotationDegrees != 0 {
            let bounds = ImageRotation.bounds(of: CGRect(origin: .zero, size: session.originalSize), degrees: image.rotationDegrees)
            let proposed = ImageResizeGeometry.resizedSize(
                original: bounds.size,
                horizontalDelta: horizontalDelta * 2,
                verticalDelta: verticalDelta * 2,
                draggingLeftEdge: session.handle.dragsLeftEdge,
                draggingTopEdge: session.handle.dragsTopEdge,
                minimumWidth: 32,
                maximumWidth: pageLayout.paperSize.width,
                maximumHeight: pageLayout.paperSize.height
            )
            let scale = proposed.width / bounds.width
            let size = ImageRotation.fittedSize(
                CGSize(width: session.originalSize.width * scale, height: session.originalSize.height * scale),
                degrees: image.rotationDegrees,
                paperSize: pageLayout.paperSize
            ) { self.captionHeight(of: image, width: $0, at: session.location) }
            var position = session.effectivePosition
            position.origin.x += (session.originalSize.width - size.width) / 2
            position.origin.y += (session.originalSize.height - size.height) / 2
            setImageGeometry(size: size, position: position, importedPlacementHint: nil, at: session.location)
            return true
        }
        // A positioned image's origin is fixed during a resize (only its size
        // changes), so growth has to stay within whatever room is left between
        // that origin and the page's own edges — not just the page's full
        // width. Without this, growing a positioned image sitting anywhere but
        // the top-left corner pushes it past the page's content bounds with no
        // room left for text to lay out, which is how a resize used to make
        // the image disappear entirely.
        //
        // `position.origin` is in paper coordinates (margins included); the
        // content column starts `leftMargin`/`topMargin` in from that, so the
        // origin has to be translated before comparing it against
        // `contentWidth`/`contentHeight` — comparing raw paper coordinates
        // against content-space bounds under-counts the remaining room by a
        // full margin and clamps the image far smaller than it should be.
        // Moving an image only clamps it to stay within the *paper*
        // (`FloatingImagePlacement.clampedOrigin`), not the printable content
        // area, so a dropped image can legitimately end up with an edge
        // slightly past the content bounds already. The room-to-grow figures
        // below must never come out smaller than the image's own current
        // size, or merely starting a resize — even with no drag at all —
        // would immediately shrink it to fit a bound it already exceeded.
        let leftEdge = isPictureBookCanvas ? 0 : pageLayout.leftMargin
        let topEdge = isPictureBookCanvas ? 0 : pageLayout.topMargin
        let availableWidth = isPictureBookCanvas ? pageLayout.paperSize.width : pageLayout.contentWidth
        let availableHeight = isPictureBookCanvas ? pageLayout.paperSize.height : pageLayout.contentHeight
        let contentOrigin = CGPoint(
            x: session.effectivePosition.origin.x - leftEdge,
            y: session.effectivePosition.origin.y - topEdge
        )
        //
        // Which edge is pinned decides which direction the room is measured in.
        // A left-edge handle grows the image *leftward* (the right edge stays
        // put), so its room is the distance from the left margin to the image's
        // right edge — not from its left edge to the right margin. Measuring
        // right-ward for every handle meant an image already touching the right
        // margin reported `contentWidth - contentOrigin.x == its own width`,
        // i.e. zero room, and could not be grown from any corner. The only way
        // to resize one was to drag it off the margin first.
        let maximumWidth = max(
            session.originalSize.width,
            session.handle.dragsLeftEdge
                ? contentOrigin.x + session.originalSize.width
                : availableWidth - contentOrigin.x
        )
        // A caption sits below the image, so growing downward must leave it
        // room on the page.
        let captionRoom = floatingAttachment(at: session.location).map {
            captionHeight(of: $0, width: session.originalSize.width, at: session.location)
        } ?? 0
        let maximumHeight = max(
            session.originalSize.height,
            session.handle.dragsTopEdge
                ? contentOrigin.y + session.originalSize.height
                : availableHeight - contentOrigin.y - captionRoom
        )
        let size = ImageResizeGeometry.resizedSize(
            original: session.originalSize,
            horizontalDelta: horizontalDelta,
            verticalDelta: verticalDelta,
            draggingLeftEdge: session.handle.dragsLeftEdge,
            draggingTopEdge: session.handle.dragsTopEdge,
            minimumWidth: 32,
            maximumWidth: max(32, maximumWidth),
            maximumHeight: max(32, maximumHeight)
        )
        var origin = session.effectivePosition.origin
        if session.handle.isVerticalSide {
            origin.x += (session.originalSize.width - size.width) / 2
        } else if session.handle.dragsLeftEdge {
            origin.x += session.originalSize.width - size.width
        }
        if session.handle.isHorizontalSide {
            origin.y += (session.originalSize.height - size.height) / 2
        } else if session.handle.dragsTopEdge {
            origin.y += session.originalSize.height - size.height
        }
        let position = FloatingImagePosition(
            page: session.effectivePosition.page,
            origin: FloatingImagePlacement.clampedOrigin(
                origin,
                imageSize: size,
                paperSize: pageLayout.paperSize
            )
        )
        setImageGeometry(
            size: size,
            position: position,
            importedPlacementHint: nil,
            at: session.location
        )
        return true
    }

    func endImageResize() -> Bool {
        guard let session = resizeSession else { return false }
        resizeSession = nil

        guard let attachment = floatingAttachment(at: session.location),
              attachment.displaySize != session.originalSize
        else { return true }

        // One undo per gesture rather than per drag event.
        let newSize = attachment.displaySize
        let newPosition = attachment.position
        undoManager?.registerUndo(withTarget: self) { stack in
            guard let location = stack.location(of: attachment) else { return }
            stack.resizeImage(
                to: session.originalSize,
                position: session.originalPosition,
                importedPlacementHint: session.originalImportedPlacementHint,
                from: newSize,
                previousPosition: newPosition,
                at: location
            )
        }
        undoManager?.setActionName("Resize Image")
        pageViews.first?.didChangeText()
        return true
    }

    @objc func halveSelectedImage(_ sender: Any?) {
        guard isPictureBookCanvas, let location = selectedImageLocation,
              let attachment = floatingAttachment(at: location),
              let position = currentPosition(ofImageAt: location) else { return }
        let size = attachment.displaySize
        let smaller = NSSize(width: size.width / 2, height: size.height / 2)
        let centered = FloatingImagePosition(page: position.page, origin: CGPoint(
            x: position.origin.x + size.width / 4,
            y: position.origin.y + size.height / 4
        ))
        resizeImage(
            to: smaller, position: centered, importedPlacementHint: nil,
            from: size, previousPosition: attachment.position, at: location
        )
    }

    /// Undo/redo-able resize.
    private func resizeImage(
        to size: NSSize,
        position: FloatingImagePosition?,
        importedPlacementHint: ImportedImagePlacementHint?,
        from previous: NSSize,
        previousPosition: FloatingImagePosition?,
        at location: Int
    ) {
        guard let attachment = floatingAttachment(at: location) else { return }
        let currentHint = attachment.importedPlacementHint
        setImageGeometry(
            size: size,
            position: position,
            importedPlacementHint: importedPlacementHint,
            at: location
        )
        undoManager?.registerUndo(withTarget: self) { stack in
            guard let location = stack.location(of: attachment) else { return }
            stack.resizeImage(
                to: previous,
                position: previousPosition,
                importedPlacementHint: currentHint,
                from: size,
                previousPosition: position,
                at: location
            )
        }
        undoManager?.setActionName("Resize Image")
        pageViews.first?.didChangeText()
    }

    /// Applies a new display size to a floating image and relays it out.
    func setImageSize(_ size: NSSize, at location: Int) {
        guard let attachment = floatingAttachment(at: location) else { return }
        setImageGeometry(
            size: size,
            position: attachment.position,
            importedPlacementHint: attachment.importedPlacementHint,
            at: location
        )
    }

    private func setImageGeometry(
        size: NSSize,
        position: FloatingImagePosition?,
        importedPlacementHint: ImportedImagePlacementHint?,
        at location: Int
    ) {
        guard let attachment = floatingAttachment(at: location),
              location < storage.length
        else { return }

        attachment.displaySize = size
        attachment.position = position
        attachment.importedPlacementHint = importedPlacementHint
        // The inline anchor stays tiny — the visible image is drawn as an
        // overlay, not as a glyph.
        attachment.bounds = NSRect(x: 0, y: 0, width: 0.1, height: 0.1)
        normalizePosition(of: attachment, at: location)

        // An attachment's size is measured during glyph generation and cached,
        // so mutating it in place is invisible until the glyph for this
        // character is regenerated. Replacing the attachment character (carrying
        // over its other attributes) forces TextKit to remeasure it.
        let range = NSRange(location: location, length: 1)
        var attributes = storage.attributes(at: location, effectiveRange: nil)
        attributes[.attachment] = attachment
        // The rebuild below is synchronous, so the one this edit would queue
        // is redundant: a second full relayout per resize step.
        isApplyingImageGeometry = true
        storage.replaceCharacters(
            in: range,
            with: NSAttributedString(string: "\u{fffc}", attributes: attributes)
        )
        isApplyingImageGeometry = false

        rebuildFloatingImageLayout()
    }

    /// Keeps a fixed image's complete visible footprint — image plus wrapped
    /// caption — on its paper. Caption height is intentionally measured at the
    /// current width because narrowing an image can add many caption lines.
    private func normalizePosition(of attachment: FloatingImageAttachment, at location: Int) {
        guard let position = attachment.position else { return }
        guard position.isValidForPersistence else {
            attachment.position = nil
            return
        }
        let rotation = isPictureBookCanvas ? attachment.rotationDegrees : 0
        let width = ImageRotation.bounds(
            of: NSRect(origin: .zero, size: attachment.displaySize), degrees: rotation
        ).width
        attachment.position = normalizedPosition(
            position,
            imageSize: attachment.displaySize,
            captionHeight: captionHeight(of: attachment, width: width, at: location),
            rotation: rotation
        )
    }

    private func normalizedPosition(
        _ position: FloatingImagePosition,
        imageSize: NSSize,
        captionHeight: CGFloat,
        rotation: Double = 0
    ) -> FloatingImagePosition {
        if rotation != 0 {
            return FloatingImagePosition(page: position.page, origin: ImageRotation.clampedOrigin(
                position.origin, size: imageSize, degrees: rotation,
                paperSize: pageLayout.paperSize, captionHeight: captionHeight
            ))
        }
        return FloatingImagePlacement.clampedPosition(
            position,
            imageSize: imageSize,
            captionHeight: captionHeight,
            paperSize: pageLayout.paperSize
        )
    }

    /// Draws the selection outline and resize handles over the selected image.
    func drawImageSelection(in pageView: PageTextView) {
        guard let imageRect = selectedImageRect(in: pageView) else { return }
        let magnification = enclosingScrollView?.magnification ?? 1

        NSColor.controlAccentColor.setStroke()
        let outline = NSBezierPath(rect: imageRect)
        outline.lineWidth = 2 / max(magnification, 0.01)
        outline.stroke()

        for (_, rect) in handleRects(for: imageRect) {
            NSColor.white.setFill()
            rect.fill()
            NSColor.controlAccentColor.setStroke()
            let handle = NSBezierPath(rect: rect)
            handle.lineWidth = 1 / max(magnification, 0.01)
            handle.stroke()
        }
    }

    // MARK: - Floating margin sidebars
    //
    // Each sidebar is a child NSTextView hosted by the page view its box lands
    // on — not by the stack — so it scrolls, magnifies, and clips with its page.
    // Its exclusion is that page's local rect, the same as a floating image.

    struct SidebarDragSession {
        let id: ObjectIdentifier
        /// Press point, in the hosting page view's coordinates.
        let startPoint: NSPoint
        let startOrigin: NSPoint
        let startWidth: CGFloat
        let startPosition: FloatingImagePosition?
        /// Which edge a resize drag moves. Unused by a move session.
        var edge: SidebarResizeEdge = .trailing
    }

    /// Resets sidebar hosting for a freshly loaded chapter.
    func prepareSidebars() {
        for (_, view) in sidebarViews { view.removeFromSuperview() }
        sidebarViews.removeAll()
        sidebarAttachments.removeAll()
        sidebarPlacements.removeAll()
        selectedSidebar = nil
        enteredSidebar = nil
        rebuildFloatingImageLayout()
    }

    /// Inserts an empty sidebar at the caret, on the right of its page, and
    /// enters it for typing.
    func insertSidebar() {
        let width = SidebarStyle.defaultWidth
        // The insert has to go through the page view that owns the caret, not
        // straight into the storage: `shouldChangeText` is what registers the
        // undo action, so bypassing it left Insert Sidebar unundoable — ⌘Z
        // afterwards undid whatever the author had typed *before* it and left
        // the box sitting there.
        guard let target = focusedPageView ?? pageViews.first else { return }
        let caret = isPictureBookCanvas
            ? NSRange(location: storage.length, length: 0)
            : target.selectedRange()
        // Inserting over a selection *moves* that text into the box. The anchor
        // replaces the range it is given, so seeding the box with nil meant the
        // selected words were simply overwritten and an empty box appeared in
        // their place — silent data loss on a one-key command.
        let source = caret.length > 0 && NSMaxRange(caret) <= storage.length
            ? storage.attributedSubstring(from: caret)
            : nil
        let seeded = source.flatMap {
            SidebarContent.canMove($0) ? SidebarContent.content(from: $0) : nil
        }
        // The selection is consumed only when its words actually reached the
        // box. Otherwise the anchor goes in at the selection's start and the
        // text stays exactly where it was.
        let anchorRange = seeded == nil
            ? NSRange(location: caret.location, length: 0)
            : caret

        let sidebar = SidebarAttachment(
            contentData: seeded,
            width: width,
            position: defaultSidebarPosition(width: width, caret: anchorRange.location),
            contentHeight: SidebarStyle.minContentHeight
        )
        let attributed = NSMutableAttributedString(attachment: sidebar)
        attributed.addAttributes(
            [.font: TextStyle.body.font, .foregroundColor: NSColor.black],
            range: NSRange(location: 0, length: attributed.length)
        )
        // The insert has to go through the page view that owns the caret, not
        // straight into the storage: `shouldChangeText` is what registers the
        // undo action, so bypassing it left Insert Sidebar unundoable — ⌘Z
        // afterwards undid whatever the author had typed *before* it and left
        // the box sitting there.
        guard target.shouldChangeText(in: anchorRange, replacementString: attributed.string)
        else { return }
        storage.replaceCharacters(in: anchorRange, with: attributed)
        target.didChangeText()
        target.undoManager?.setActionName(isPictureBookCanvas ? "Insert Text Box" : "Insert Sidebar")
        rebuildFloatingImageLayout()

        let id = ObjectIdentifier(sidebar)
        enterSidebar(id)
        // Typing continues after the moved text rather than in front of it.
        if seeded != nil, let view = sidebarViews[id] {
            view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        }
    }

    /// Places a new sidebar against the right content edge, level with the
    /// caret's own line, so it lands beside where the author is writing.
    private func defaultSidebarPosition(width: CGFloat, caret: Int) -> FloatingImagePosition {
        if isPictureBookCanvas {
            let offset = CGFloat(sidebarAttachments.count % 6) * 18
            return FloatingImagePosition(page: 0, origin: CGPoint(
                x: (pageLayout.paperSize.width - width) / 2 + offset,
                y: pageLayout.paperSize.height / 2 + offset
            ))
        }
        var page = 0
        var y: CGFloat = 0
        if storage.length > 0, sharedLayoutManager.numberOfGlyphs > 0 {
            let location = min(caret, storage.length - 1)
            let glyph = sharedLayoutManager.glyphIndexForCharacter(at: location)
            if glyph < sharedLayoutManager.numberOfGlyphs,
               let container = sharedLayoutManager.textContainer(
                   forGlyphAt: glyph, effectiveRange: nil
               ),
               let index = pageViews.firstIndex(where: { $0.textContainer === container }) {
                page = index
                y = sharedLayoutManager.lineFragmentRect(
                    forGlyphAt: glyph, effectiveRange: nil
                ).minY
            }
        }
        return FloatingImagePosition(
            page: page,
            origin: CGPoint(
                x: pageLayout.leftMargin + max(0, pageLayout.contentWidth - width),
                y: pageLayout.topMargin + y
            )
        )
    }

    /// Ensures exactly one child editor per sidebar anchor in the storage.
    func syncSidebarViews() {
        var present = Set<ObjectIdentifier>()
        var attachments: [ObjectIdentifier: SidebarAttachment] = [:]
        storage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            guard let sidebar = value as? SidebarAttachment else { return }
            let id = ObjectIdentifier(sidebar)
            present.insert(id)
            attachments[id] = sidebar
            if sidebarViews[id] == nil {
                sidebarViews[id] = makeSidebarView(for: sidebar)
            }
            sidebarViews[id]?.canvasLayerOrder = range.location
        }
        for (id, view) in sidebarViews where !present.contains(id) {
            view.removeFromSuperview()
            sidebarViews[id] = nil
            sidebarPlacements[id] = nil
            if selectedSidebar == id { selectedSidebar = nil }
            if enteredSidebar == id { enteredSidebar = nil }
        }
        sidebarAttachments = attachments
    }

    private func makeSidebarView(for sidebar: SidebarAttachment) -> SidebarTextView {
        let view = SidebarTextView.make(
            width: sidebar.width,
            fontFamilyName: sidebarFontFamilyName,
            isCanvasTextBox: isPictureBookCanvas
        )
        view.load(sidebar.contentData)
        view.title = sidebar.title
        view.onTitleEdited = { [weak self, weak sidebar] title in
            guard let self, let sidebar else { return }
            sidebar.title = title
            // A rename is a document edit like any other, so it has to dirty
            // the document — nothing else writes the anchor back.
            self.pageViews.first?.didChangeText()
            self.needsDisplay = true
        }
        view.onEdited = { [weak self, weak sidebar, weak view] in
            guard let self, let sidebar, let view else { return }
            sidebar.contentData = view.contentRTF()

            // Only the box's *height* changes how body text wraps, so only a
            // height change needs a relayout. Rebuilding on every keystroke
            // relaid the whole chapter twice per character, which is unusably
            // slow on a book-length chapter.
            let height = view.fittingTextHeight()
            if abs(height - sidebar.contentHeight) > 0.5 {
                sidebar.contentHeight = height
                self.scheduleFloatingRebuild()
            }
            self.pageViews.first?.didChangeText()
        }
        view.onExit = { [weak self] in
            self?.enteredSidebar = nil
            self?.needsDisplay = true
        }
        return view
    }

    private func sidebarSize(_ sidebar: SidebarAttachment) -> NSSize {
        let size = sidebar.displaySize
        return isPictureBookCanvas
            ? NSSize(width: size.width, height: size.height - SidebarStyle.headerHeight)
            : size
    }

    /// Resolves each sidebar to a page + page-local rect and returns the
    /// exclusion paths, keyed by page, for the body text to wrap around.
    func layoutSidebars() -> [Int: [NSBezierPath]] {
        var paths: [Int: [NSBezierPath]] = [:]
        var placements: [ObjectIdentifier: (page: Int, rect: NSRect)] = [:]

        for (id, sidebar) in sidebarAttachments {
            guard let view = sidebarViews[id] else { continue }
            view.setBoxWidth(sidebar.width)
            sidebar.contentHeight = view.fittingTextHeight()
            let size = sidebarSize(sidebar)
            if isPictureBookCanvas, let position = sidebar.position {
                sidebar.position = FloatingImagePosition(
                    page: 0, origin: FloatingImagePlacement.clampedOrigin(
                        position.origin, imageSize: size, paperSize: pageLayout.paperSize
                    )
                )
            }

            let page: Int
            let rect: NSRect
            if let position = sidebar.position {
                page = position.page
                rect = FloatingImagePlacement.contentRect(
                    origin: position.origin,
                    imageSize: size,
                    leftMargin: pageLayout.leftMargin,
                    topMargin: pageLayout.topMargin
                )
            } else {
                page = 0
                rect = NSRect(
                    x: max(0, pageLayout.contentWidth - size.width),
                    y: 0,
                    width: size.width,
                    height: size.height
                )
            }
            placements[id] = (page, rect)

            if let exclusion = FloatingImagePlacement.exclusionRect(
                contentRect: rect,
                contentWidth: pageLayout.contentWidth,
                gutter: Self.imageGutter
            ) {
                paths[page, default: []].append(NSBezierPath(rect: exclusion))
            }
        }
        sidebarPlacements = placements
        return paths
    }

    /// Parents each sidebar's child view to the page view it belongs on and
    /// frames it there. Run after pagination settles, so the target page exists.
    func positionSidebarViews() {
        for (id, placement) in sidebarPlacements {
            guard let view = sidebarViews[id],
                  placement.page < pageViews.count
            else { continue }
            let host = pageViews[placement.page]
            if view.superview !== host {
                view.removeFromSuperview()
                // Under the selection overlay, so the box's handles show.
                host.addSubview(view, positioned: .below, relativeTo: host.canvasSelectionLayer)
            }
            view.frame = host.viewRect(forFloating: placement.rect)
        }
    }

    /// The hosting page view and view-space rect for a sidebar.
    func sidebarViewRect(_ id: ObjectIdentifier) -> (view: PageTextView, rect: NSRect)? {
        guard let placement = sidebarPlacements[id],
              placement.page < pageViews.count
        else { return nil }
        let host = pageViews[placement.page]
        return (host, host.viewRect(forFloating: placement.rect))
    }

    /// Which side of the box a resize drag moves. The opposite edge is pinned,
    /// so `.leading` widens the box leftward and `.trailing` rightward.
    enum SidebarResizeEdge {
        case leading, trailing
    }

    /// A box gets a handle on *both* bottom corners. One on the right alone was
    /// useless for the common case: a sidebar parked against the right margin
    /// has no room on that side, so there was no gesture that could widen it.
    func sidebarResizeHandleRect(_ viewRect: NSRect, edge: SidebarResizeEdge = .trailing) -> NSRect {
        let magnification = enclosingScrollView?.magnification ?? 1
        let size = 11 / max(magnification, 0.01)
        return NSRect(
            x: (edge == .leading ? viewRect.minX : viewRect.maxX) - size / 2,
            y: viewRect.maxY - size / 2,
            width: size,
            height: size
        )
    }

    /// The handle under `point`, if any, with generous slop so the small corner
    /// targets stay easy to grab. Leading is tested first: on a box narrowed to
    /// its minimum the two handles can overlap, and the leading one is the only
    /// one that can still widen a right-aligned box.
    func sidebarResizeEdge(at point: NSPoint, boxRect: NSRect) -> SidebarResizeEdge? {
        for edge in [SidebarResizeEdge.leading, .trailing]
        where sidebarResizeHandleRect(boxRect, edge: edge)
            .insetBy(dx: -6, dy: -6).contains(point) {
            return edge
        }
        return nil
    }

    /// The sidebar whose box contains `point` on `pageView`.
    func sidebarID(at point: NSPoint, in pageView: PageTextView) -> ObjectIdentifier? {
        let matches = sidebarPlacements.filter { _, placement in
            placement.page == pageView.pageIndex
                && pageView.viewRect(forFloating: placement.rect).contains(point)
        }
        guard isPictureBookCanvas else { return matches.first?.key }
        let imageOrder = pageView.floatingImage(at: point)?.location ?? -1
        return matches.keys
            .filter { (sidebarViews[$0]?.canvasLayerOrder ?? -1) > imageOrder }
            .max { (sidebarViews[$0]?.canvasLayerOrder ?? -1) < (sidebarViews[$1]?.canvasLayerOrder ?? -1) }
    }

    /// True when the press was on a sidebar (select / enter / drag) or dismissed
    /// one; false lets image and text handling proceed.
    func handleSidebarMouseDown(at point: NSPoint, in pageView: PageTextView, event: NSEvent) -> Bool {
        if let id = selectedSidebar, enteredSidebar == nil,
           let sidebar = sidebarAttachments[id],
           let located = sidebarViewRect(id), located.view === pageView,
           let edge = sidebarResizeEdge(at: point, boxRect: located.rect) {
            sidebarResizeSession = SidebarDragSession(
                id: id, startPoint: point, startOrigin: located.rect.origin,
                startWidth: sidebar.width, startPosition: sidebar.position, edge: edge
            )
            return true
        }

        if let id = sidebarID(at: point, in: pageView), let sidebar = sidebarAttachments[id] {
            // The header band is the rename target; the body of the box is the
            // text. A double-click therefore means two different things
            // depending on which one it landed on.
            let onHeader = !isPictureBookCanvas && (sidebarViewRect(id).map { located in
                located.view === pageView
                    && point.y >= located.rect.minY
                    && point.y < located.rect.minY + SidebarStyle.headerHeight
            } ?? false)

            if event.clickCount >= 2 {
                if onHeader {
                    selectSidebar(id, in: pageView)
                    sidebarViews[id]?.beginTitleEditing()
                } else {
                    enterSidebar(id)
                }
            } else {
                selectSidebar(id, in: pageView)
                sidebarMoveSession = SidebarDragSession(
                    id: id, startPoint: point,
                    startOrigin: sidebarViewRect(id)?.rect.origin ?? .zero,
                    startWidth: sidebar.width, startPosition: sidebar.position
                )
            }
            return true
        }

        if enteredSidebar != nil || selectedSidebar != nil {
            exitSidebar()
            selectedSidebar = nil
            needsDisplay = true
        }
        return false
    }

    private func selectSidebar(_ id: ObjectIdentifier, in pageView: PageTextView) {
        if let entered = enteredSidebar, entered != id { exitSidebar() }
        clearImageSelection()
        selectedSidebar = id
        window?.makeFirstResponder(pageView)
        if let range = sidebarAnchorRange(for: id) {
            pageView.setSelectedRange(range)
        }
        needsDisplay = true
    }

    /// Keeps AppKit's text selection aligned with the selected floating box.
    /// Edit commands such as Delete are routed to the page text view, so a
    /// stale manuscript selection would otherwise be edited instead.
    private func sidebarAnchorRange(for id: ObjectIdentifier) -> NSRange? {
        var found: NSRange?
        storage.enumerateAttribute(
            .attachment, in: NSRange(location: 0, length: storage.length)
        ) { value, range, stop in
            guard let sidebar = value as? SidebarAttachment,
                  ObjectIdentifier(sidebar) == id else { return }
            found = range
            stop.pointee = true
        }
        return found
    }

    func enterSidebar(_ id: ObjectIdentifier) {
        guard let located = sidebarViewRect(id) else { return }
        selectSidebar(id, in: located.view)
        enteredSidebar = id
        if let view = sidebarViews[id] {
            view.isEntered = true
            window?.makeFirstResponder(view)
        }
        needsDisplay = true
    }

    /// The box the author is typing in, if any. Formatting commands act on it
    /// instead of the chapter text behind it.
    var enteredSidebarTextView: SidebarTextView? {
        enteredSidebar.flatMap { sidebarViews[$0] }
    }

    func exitSidebar() {
        guard let id = enteredSidebar else { return }
        sidebarViews[id]?.isEntered = false
        enteredSidebar = nil
        if window?.firstResponder === sidebarViews[id] {
            window?.makeFirstResponder(pageViews.first)
        }
    }

    /// Moves a dragged sidebar, across pages if the cursor leaves this one.
    func continueSidebarDrag(with event: NSEvent) -> Bool {
        if let session = sidebarResizeSession, let sidebar = sidebarAttachments[session.id] {
            guard let located = sidebarViewRect(session.id) else { return true }
            let point = located.view.convert(event.locationInWindow, from: nil)
            let drag = point.x - session.startPoint.x

            // The pinned edge is the one the drag isn't holding, and it decides
            // both how the drag maps to a width and how much room there is. A
            // leading drag widens the box as the cursor moves *left*, growing
            // into the column to the left of a right-pinned box.
            let leftEdge = isPictureBookCanvas ? 0 : pageLayout.leftMargin
            let availableWidth = isPictureBookCanvas ? pageLayout.paperSize.width : pageLayout.contentWidth
            let startLeft = (session.startPosition?.origin.x ?? leftEdge) - leftEdge
            let startRight = startLeft + session.startWidth
            let room = session.edge == .leading
                ? startRight
                : availableWidth - startLeft
            let maxWidth = max(SidebarStyle.minWidth, room)
            let proposed = session.edge == .leading
                ? session.startWidth - drag
                : session.startWidth + drag

            sidebar.width = min(maxWidth, max(SidebarStyle.minWidth, proposed))
            // Widening leftward moves the box's origin; the right edge holds.
            if session.edge == .leading, let position = session.startPosition {
                sidebar.position = FloatingImagePosition(
                    page: position.page,
                    origin: CGPoint(
                        x: position.origin.x + (session.startWidth - sidebar.width),
                        y: position.origin.y
                    )
                )
            }
            rebuildFloatingImageLayout()
            return true
        }

        guard let session = sidebarMoveSession,
              let sidebar = sidebarAttachments[session.id]
        else { return false }

        autoscroll(with: event)
        let stackPoint = convert(event.locationInWindow, from: nil)
        let page = min(max(0, targetPage(forStackY: stackPoint.y)), max(0, pageCount - 1))
        let paper = paperFrame(forPage: page)
        // The press point was in the old host page's coordinates, which equal
        // paper coordinates, so the grab offset carries across pages unchanged.
        var origin = CGPoint(
            x: stackPoint.x - paper.minX - (session.startPoint.x - session.startOrigin.x),
            y: stackPoint.y - paper.minY - (session.startPoint.y - session.startOrigin.y)
        )
        let snap = FloatingImagePlacement.horizontalSnap(
            originX: origin.x,
            imageWidth: sidebar.width,
            leftMargin: pageLayout.leftMargin,
            contentWidth: pageLayout.contentWidth,
            threshold: Self.snapThreshold
        )
        origin.x = snap.x
        activeSnapGuide = snap.guide
        activeSnapPage = page

        sidebar.position = FloatingImagePosition(
            page: page,
            origin: FloatingImagePlacement.clampedOrigin(
                origin, imageSize: sidebarSize(sidebar), paperSize: pageLayout.paperSize
            )
        )
        rebuildFloatingImageLayout()
        return true
    }

    func endSidebarDrag() -> Bool {
        let session = sidebarMoveSession ?? sidebarResizeSession
        guard let session else { return false }
        let action = sidebarResizeSession != nil ? "Resize" : "Move"
        let actionName = isPictureBookCanvas ? "\(action) Text Box" : "\(action) Sidebar"
        sidebarMoveSession = nil
        sidebarResizeSession = nil
        activeSnapGuide = nil
        activeSnapPage = nil
        needsDisplay = true

        guard let sidebar = sidebarAttachments[session.id],
              sidebar.position != session.startPosition || sidebar.width != session.startWidth
        else { return true }

        applySidebarGeometry(
            id: session.id, position: sidebar.position, width: sidebar.width,
            undoPosition: session.startPosition, undoWidth: session.startWidth,
            actionName: actionName
        )
        return true
    }

    private func applySidebarGeometry(
        id: ObjectIdentifier,
        position: FloatingImagePosition?, width: CGFloat,
        undoPosition: FloatingImagePosition?, undoWidth: CGFloat,
        actionName: String
    ) {
        guard let sidebar = sidebarAttachments[id] else { return }
        sidebar.position = position
        sidebar.width = width
        undoManager?.registerUndo(withTarget: self) { stack in
            stack.applySidebarGeometry(
                id: id, position: undoPosition, width: undoWidth,
                undoPosition: position, undoWidth: width,
                actionName: actionName
            )
        }
        undoManager?.setActionName(actionName)
        rebuildFloatingImageLayout()
        pageViews.first?.didChangeText()
    }

    /// Draws the selection outline and resize handle on the selected sidebar.
    func drawSidebarSelection(in pageView: PageTextView) {
        guard let id = selectedSidebar,
              let located = sidebarViewRect(id),
              located.view === pageView
        else { return }

        let magnification = enclosingScrollView?.magnification ?? 1
        NSColor.controlAccentColor.setStroke()
        let outline = NSBezierPath(rect: located.rect)
        outline.lineWidth = 2 / max(magnification, 0.01)
        outline.stroke()

        for edge in [SidebarResizeEdge.leading, .trailing] {
            let handle = sidebarResizeHandleRect(located.rect, edge: edge)
            NSColor.white.setFill()
            handle.fill()
            NSColor.controlAccentColor.setStroke()
            let handlePath = NSBezierPath(rect: handle)
            handlePath.lineWidth = 1 / max(magnification, 0.01)
            handlePath.stroke()
        }
    }

    static func displaySize(of attachment: NSTextAttachment) -> NSSize {
        let boundsSize = attachment.bounds.size
        if boundsSize.width > 0, boundsSize.height > 0 { return boundsSize }
        if let image = attachment.image, image.size.width > 0, image.size.height > 0 {
            return image.size
        }
        if let cell = attachment.attachmentCell as? NSTextAttachmentCell {
            let cellSize = cell.cellSize()
            if cellSize.width > 0, cellSize.height > 0 { return cellSize }
        }
        if let data = ImageAttachmentContent.storedBytes(of: attachment),
           let image = NSImage(data: data),
           image.size.width > 0, image.size.height > 0 {
            return image.size
        }
        return .zero
    }
}

// MARK: - Format menu
//
// Format ▸ … items have nil targets, so they reach the first PageStackView up
// the responder chain from the focused page or sidebar box. Each forwards to
// the chapter's `RichTextController`, the same code the format toolbar runs,
// which already knows whether a box is entered.

extension PageStackView: NSMenuItemValidation {

    @objc func applyTextStyle(_ sender: Any?) {
        guard let index = (sender as? NSMenuItem)?.tag,
              TextStyle.allCases.indices.contains(index) else { return }
        formatController?.applyStyle(TextStyle.allCases[index])
    }

    @objc func toggleBoldface(_ sender: Any?) { formatController?.toggleBold() }
    @objc func toggleItalics(_ sender: Any?) { formatController?.toggleItalic() }
    @objc func toggleBulletList(_ sender: Any?) { formatController?.toggleBulletList() }

    @objc func applyCalloutKind(_ sender: Any?) {
        guard let index = (sender as? NSMenuItem)?.tag,
              CalloutKind.allCases.indices.contains(index) else { return }
        formatController?.applyCallout(CalloutKind.allCases[index])
    }

    @objc func removeCalloutBox(_ sender: Any?) { formatController?.removeCallout() }
    @objc func insertSidebarBox(_ sender: Any?) { formatController?.insertSidebar() }
    @objc func insertImageFromFile(_ sender: Any?) { formatController?.chooseImage() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let formatting: Set<Selector> = [
            #selector(applyTextStyle(_:)), #selector(toggleBoldface(_:)),
            #selector(toggleItalics(_:)), #selector(toggleBulletList(_:)),
            #selector(applyCalloutKind(_:)), #selector(removeCalloutBox(_:)),
            #selector(insertSidebarBox(_:)), #selector(insertImageFromFile(_:)),
        ]
        guard let action = item.action, formatting.contains(action) else { return true }
        guard isContentEditable, let controller = formatController else { return false }
        // Paragraph-level commands can't reach inside a sidebar box.
        let insideBox = enteredSidebarTextView != nil
        switch action {
        case #selector(applyTextStyle(_:)):
            let index = item.tag
            item.state = TextStyle.allCases.indices.contains(index)
                && controller.currentStyle == TextStyle.allCases[index] ? .on : .off
            return !insideBox || isPictureBookCanvas
        case #selector(applyCalloutKind(_:)):
            let index = item.tag
            item.state = CalloutKind.allCases.indices.contains(index)
                && controller.currentCallout == CalloutKind.allCases[index] ? .on : .off
            return !insideBox
        case #selector(removeCalloutBox(_:)):
            return !insideBox && controller.currentCallout != nil
        case #selector(insertSidebarBox(_:)):
            item.title = isPictureBookCanvas ? "Insert Text Box" : "Insert Sidebar"
            return !insideBox || isPictureBookCanvas
        case #selector(insertImageFromFile(_:)):
            return !insideBox || isPictureBookCanvas
        default:
            return true
        }
    }
}

