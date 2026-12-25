//
//  RichTextEditor.swift
//  Inkling
//
//  SwiftUI wrapper around an AppKit NSTextView (SwiftUI's TextEditor can't do
//  rich text). It is field-agnostic: it binds to any `Data?` holding RTF, so
//  the same view drives both the chapter body and the notes panel. Edits are
//  written back to the binding (dirtying the document for autosave), and the
//  content reloads when `documentID` changes (i.e. a different chapter is
//  selected). Pass a `controller` to let a formatting toolbar drive it.
//

import SwiftUI
import AppKit
import CoreData

enum RichTextEditorPresentation {
    case continuous
    case paged
}

/// The continuous editor owns a local undo stack, just as the per-page editor
/// does. NSTextView typing actions retain character ranges; allowing those
/// actions to survive a chapter/notes reload can make Undo address the newly
/// loaded storage with a stale, out-of-bounds range.
final class ContinuousTextView: NSTextView {
    private let localUndoManager = UndoManager()

    override var undoManager: UndoManager? { localUndoManager }

    // Text arriving from outside (paste, drop, Services) loses what RTF can't
    // store: see `PasteStyling.stripUnstorableCharacters`.
    private var isDropping = false

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        PasteStyling.receivingOutsideText(in: self, isDropping: isDropping) {
            super.readSelection(from: pboard, type: type)
        }
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDropping = true
        defer { isDropping = false }
        guard super.performDragOperation(sender) else { return false }
        PasteStyling.stripUnstorableCharacters(in: self)
        return true
    }

    static func makeScrollView() -> NSScrollView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        ))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        let textView = ContinuousTextView(frame: .zero, textContainer: container)
        textView.minSize = NSSize.zero
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        return scrollView
    }

    func replaceDocument(with attributed: NSAttributedString) {
        localUndoManager.removeAllActions()
        textStorage?.setAttributedString(attributed)
    }
}

struct RichTextEditor: NSViewRepresentable {
    @Binding var data: Data?
    let documentID: NSManagedObjectID
    var controller: RichTextController? = nil
    var presentation: RichTextEditorPresentation = .continuous
    var pageLayout: PagedEditorLayout = .letter
    /// Called with the editor's text on every edit (used for live stats).
    var onTextChange: ((NSAttributedString) -> Void)? = nil
    var onPageCountChange: ((Int) -> Void)? = nil
    /// Called with the caret's character offset whenever the selection moves,
    /// so the document can remember where the user was for reopening.
    var onCaretChange: ((Int) -> Void)? = nil
    /// The project's chosen typeface (nil = system default). Drives both the
    /// initial/reload typing font and the empty-document display font.
    var fontFamilyName: String? = nil
    /// Only meaningful for `.paged` presentation; ignored otherwise.
    var isTypewriterScrollingEnabled = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        // `.paged` lays each page out in its own text container; `.continuous`
        // (notes, shelf entries, project notes) is a single plain NSTextView.
        if presentation == .paged {
            return makePerPageEditor(context: context)
        }

        let scrollView = ContinuousTextView.makeScrollView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }

        textView.delegate = context.coordinator
        textView.isRichText = true
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        // Red squiggles under misspellings, checked as you type. Automatic
        // correction stays off so typos are flagged, never silently rewritten.
        textView.isContinuousSpellCheckingEnabled = true
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.usesAdaptiveColorMappingForDarkAppearance = true
        let bodyFont = TextStyle.body.font(familyName: fontFamilyName)
        textView.font = bodyFont
        textView.typingAttributes = [
            .font: bodyFont,
            .paragraphStyle: RichTextCodec.defaultParagraphStyle,
        ]
        textView.textContainerInset = NSSize(width: 12, height: 16)

        context.coordinator.load(data, documentID: documentID, into: textView)
        controller?.textView = textView
        return scrollView
    }

    /// Builds the experimental per-page-container editor. Deliberately separate
    /// from the main path so the shipping editor is unaffected and this can be
    /// deleted wholesale if the rearchitecture is abandoned.
    private func makePerPageEditor(context: Context) -> NSScrollView {
        let scrollView = PageStackView.makeScrollView(pageLayout: pageLayout)
        guard let stack = scrollView.documentView as? PageStackView else { return scrollView }

        let bodyFont = TextStyle.body.font(familyName: fontFamilyName)
        stack.pageTypingAttributes = [
            .font: bodyFont,
            .paragraphStyle: RichTextCodec.defaultParagraphStyle,
        ]
        stack.sidebarFontFamilyName = fontFamilyName
        // Applied to every page, including ones repagination adds later — a page
        // that appears mid-typing needs spell checking like any other.
        // Note this must never set `page.font`: NSTextView's font setter applies
        // to *all* text in the storage, and this runs for every page appended by
        // repagination — long after the chapter is loaded — so it would reset
        // every Title/Heading run to body font each time the document grew a
        // page. The body font reaches new text via `pageTypingAttributes`.
        stack.configurePage = PageStackView.standardPageConfiguration()
        stack.isTypewriterScrollingEnabled = isTypewriterScrollingEnabled
        stack.pageDelegate = context.coordinator
        stack.pageCountDidChange = { [weak coordinator = context.coordinator] count in
            coordinator?.parent.onPageCountChange?(count)
        }

        context.coordinator.loadStack(data, documentID: documentID, into: stack)
        controller?.textView = stack.pageViews.first
        stack.formatController = controller
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        if let stack = scrollView.documentView as? PageStackView {
            context.coordinator.parent = self
            stack.isTypewriterScrollingEnabled = isTypewriterScrollingEnabled
            stack.formatController = controller
            context.coordinator.loadStackIfChanged(data, documentID: documentID, into: stack)
            context.coordinator.applyFontIfChanged(to: stack)
            return
        }
        guard let textView = scrollView.documentView as? NSTextView else { return }
        // Refresh the coordinator's reference so edits write to the *current*
        // chapter's binding (the struct is recreated on every SwiftUI update).
        context.coordinator.parent = self
        controller?.textView = textView
        context.coordinator.loadIfChanged(data, documentID: documentID, into: textView)
        context.coordinator.applyFontIfChanged(to: textView)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichTextEditor
        private var loadedID: NSManagedObjectID?
        /// The data this editor last loaded *or wrote*. Lets `loadIfChanged`
        /// tell "the binding changed because I just typed" (already reflected
        /// here, so no reload) apart from "the binding changed because
        /// something else touched this chapter's bodyData" (e.g. a
        /// project-wide Replace All), which does need a reload.
        private var loadedData: Data?
        private var loadedFontFamilyName: String?
        private var isLoading = false
        private var isProtectingUnreadableData = false

        private static var unreadableContentMessage: NSAttributedString {
            NSAttributedString(
                string: "Inkling couldn’t read this stored text. The original data is preserved, and editing is disabled.",
                attributes: [
                    .font: NSFont.systemFont(ofSize: TextStyle.body.pointSize),
                    .foregroundColor: NSColor.systemRed,
                ]
            )
        }

        init(_ parent: RichTextEditor) { self.parent = parent }

        func load(_ data: Data?, documentID: NSManagedObjectID, into textView: NSTextView) {
            isLoading = true
            defer { isLoading = false }

            let decoded = data.flatMap(RichTextCodec.decode)
            isProtectingUnreadableData = data != nil && decoded == nil
            let attributed = decoded
                ?? (isProtectingUnreadableData ? Self.unreadableContentMessage : NSAttributedString())
            if let continuous = textView as? ContinuousTextView {
                continuous.replaceDocument(with: attributed)
            } else {
                textView.textStorage?.setAttributedString(attributed)
            }
            textView.isEditable = !isProtectingUnreadableData
            textView.typingAttributes = [
                .font: TextStyle.body.font(familyName: parent.fontFamilyName),
                .paragraphStyle: RichTextCodec.defaultParagraphStyle,
            ]
            loadedID = documentID
            loadedData = data
            loadedFontFamilyName = parent.fontFamilyName
            parent.controller?.selectionDidChange()
        }

        func loadIfChanged(_ data: Data?, documentID: NSManagedObjectID, into textView: NSTextView) {
            guard loadedID != documentID || data != loadedData else { return }
            load(data, documentID: documentID, into: textView)
        }

        func applyFontIfChanged(to textView: NSTextView) {
            guard loadedFontFamilyName != parent.fontFamilyName else { return }
            var attributes = textView.typingAttributes
            let current = attributes[.font] as? NSFont ?? TextStyle.body.font
            attributes[.font] = current.withFamily(parent.fontFamilyName)
            textView.typingAttributes = attributes
            loadedFontFamilyName = parent.fontFamilyName
        }

        // MARK: - Experimental per-page editor

        func loadStack(_ data: Data?, documentID: NSManagedObjectID, into stack: PageStackView) {
            isLoading = true
            defer { isLoading = false }

            stack.clearImageSelection()
            let decoded = data.flatMap(RichTextCodec.decode)
            isProtectingUnreadableData = data != nil && decoded == nil
            stack.setAttributedString(
                decoded ?? (isProtectingUnreadableData ? Self.unreadableContentMessage : NSAttributedString())
            )
            stack.isContentEditable = !isProtectingUnreadableData
            // Opening a chapter never rewrites its text: see `ImageOnlyLine`.
            stack.prepareFloatingImages(joiningImageOnlyLines: false)
            stack.prepareSidebars()
            loadedID = documentID
            loadedData = data
            loadedFontFamilyName = parent.fontFamilyName
            parent.controller?.selectionDidChange()
        }

        func loadStackIfChanged(
            _ data: Data?,
            documentID: NSManagedObjectID,
            into stack: PageStackView
        ) {
            guard loadedID != documentID || data != loadedData else { return }
            loadStack(data, documentID: documentID, into: stack)
        }

        func applyFontIfChanged(to stack: PageStackView) {
            guard loadedFontFamilyName != parent.fontFamilyName else { return }
            stack.pageTypingAttributes = [
                .font: TextStyle.body.font(familyName: parent.fontFamilyName),
                .paragraphStyle: RichTextCodec.defaultParagraphStyle,
            ]
            stack.sidebarFontFamilyName = parent.fontFamilyName
            loadedFontFamilyName = parent.fontFamilyName
        }

        func textDidChange(_ notification: Notification) {
            guard !isLoading, !isProtectingUnreadableData,
                  let textView = notification.object as? NSTextView
            else { return }
            (textView as? PageTextView)?.pageStack?.prepareFloatingImages()
            let attributed = textView.attributedString()
            guard let encoded = encode(attributed) else {
                // The last good data stays in the store, but these edits can't
                // reach it — and since nothing was written, nothing marks the
                // document edited either. Keep it edited so closing still
                // asks, and say so once rather than letting the edits vanish.
                reportUnsavableEdits(in: textView)
                return
            }
            hasUnsavableEdits = false
            // Claim the data as our own *before* writing it. The write can
            // re-render this view synchronously (the first edit after opening
            // dirties the document, and SwiftUI updates inside the setter), and
            // `loadIfChanged` must already see this as the editor's own edit —
            // otherwise it reloads the chapter and the caret jumps away.
            loadedData = encoded
            parent.data = encoded
            parent.onTextChange?(attributed)
        }

        /// The serializer, replaceable so tests can make it fail.
        var encode: (NSAttributedString) -> Data? = RichTextCodec.encode
        /// True while the text on screen holds edits that couldn't be encoded.
        private(set) var hasUnsavableEdits = false

        private func reportUnsavableEdits(in textView: NSTextView) {
            let window = textView.window
            (window?.windowController?.document as? NSDocument)?.updateChangeCount(.changeDone)
            guard !hasUnsavableEdits else { return }
            hasUnsavableEdits = true
            guard let window else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Inkling can’t save your latest changes to this text"
            alert.informativeText = """
                Your edits are still on screen, but saving would keep the last version \
                that could be stored. Undo the most recent change (often a pasted or \
                dropped item), or copy the text somewhere safe.
                """
            alert.beginSheetModal(for: window)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isLoading else { return }
            // In the per-page editor the caret moves between page views, so
            // point the formatting toolbar at whichever page now holds it.
            // (Any page view would edit the same shared storage, but the
            // toolbar reads the selection off the view it's given.)
            if let page = notification.object as? PageTextView {
                parent.controller?.textView = page
            }
            parent.controller?.selectionDidChange()
            if let textView = notification.object as? NSTextView {
                parent.onCaretChange?(textView.selectedRange().location)
            }
        }
    }
}
