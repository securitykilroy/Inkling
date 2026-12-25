//
//  RichTextController.swift
//  Inkling
//
//  Bridges formatting commands from the SwiftUI toolbar to the AppKit
//  NSTextView that actually renders/edits the rich text. The editor view
//  hands its NSTextView to this controller; the toolbar calls the methods.
//

import AppKit
import Combine
import UniformTypeIdentifiers

/// Paragraph-level text styles offered in the editor's Style menu.
enum TextStyle: String, CaseIterable, Identifiable {
    case title, heading, subheading, body

    var id: String { rawValue }

    var label: String {
        switch self {
        case .title: return "Title"
        case .heading: return "Heading"
        case .subheading: return "Subheading"
        case .body: return "Body"
        }
    }

    var pointSize: CGFloat {
        switch self {
        case .title: return 28
        case .heading: return 22
        case .subheading: return 17
        case .body: return 14
        }
    }

    var isBold: Bool { self != .body }

    /// The Format ▸ Style shortcut: ⌘1–⌘3 for the headings, ⌘0 for body.
    var shortcutKey: String {
        switch self {
        case .title: return "1"
        case .heading: return "2"
        case .subheading: return "3"
        case .body: return "0"
        }
    }

    var font: NSFont {
        isBold ? .boldSystemFont(ofSize: pointSize) : .systemFont(ofSize: pointSize)
    }

    /// This style's font in a specific typeface (nil = system default),
    /// keeping the style's point size and weight. Falls back to the system
    /// font if `familyName` can't be resolved (e.g. a project font that's no
    /// longer installed).
    func font(familyName: String?) -> NSFont {
        font.withFamily(familyName)
    }
}

extension NSFont {
    /// This font re-created in a different family, preserving point size and
    /// bold/italic traits. `nil` means "system default". Falls back to `self`
    /// if the family can't resolve a matching font.
    func withFamily(_ familyName: String?) -> NSFont {
        var traits: NSFontTraitMask = []
        if fontDescriptor.symbolicTraits.contains(.bold) { traits.insert(.boldFontMask) }
        if fontDescriptor.symbolicTraits.contains(.italic) { traits.insert(.italicFontMask) }
        guard let familyName else {
            let system = NSFont.systemFont(ofSize: pointSize)
            var symbolicTraits: NSFontDescriptor.SymbolicTraits = []
            if traits.contains(.boldFontMask) { symbolicTraits.insert(.bold) }
            if traits.contains(.italicFontMask) { symbolicTraits.insert(.italic) }
            let descriptor = system.fontDescriptor.withSymbolicTraits(symbolicTraits)
            return NSFont(descriptor: descriptor, size: pointSize) ?? system
        }
        return NSFontManager.shared.font(withFamily: familyName, traits: traits, weight: 5, size: pointSize) ?? self
    }
}

@MainActor
final class RichTextController: ObservableObject {

    /// The text view currently driven by this controller. Set by RichTextEditor.
    weak var textView: NSTextView?

    static let defaultBodyFont = NSFont.systemFont(ofSize: 14)

    /// The project's chosen typeface (nil = system default). Set by
    /// ChapterDetailView from `Project.bodyFontFamily`; every font this
    /// controller applies goes through it so typed/styled text matches the
    /// project-wide font.
    var fontFamilyName: String?

    /// The style the cursor (or the start of the selection) is currently in —
    /// drives the checkmark in the Style menu. `@Published` (not just a plain
    /// method) because nothing else about this controller changes when the
    /// cursor merely moves within the text view: without a published property
    /// to trigger it, SwiftUI has no signal to ever recompute FormatToolbar,
    /// so the checkmark would just freeze at whatever it was on first render.
    /// Kept up to date by `RichTextEditor.Coordinator.textViewDidChangeSelection`.
    @Published private(set) var currentStyle: TextStyle = .body

    /// The callout kind the cursor (or start of selection) sits inside, or `nil`
    /// in ordinary body text. Drives the checkmark in the Callout menu; kept in
    /// sync by `selectionDidChange`, for the same reason `currentStyle` is.
    @Published private(set) var currentCallout: CalloutKind?

    private var bodyFont: NSFont { TextStyle.body.font(familyName: fontFamilyName) }

    /// The sidebar box the author is typing in, if any. `textView` stays the
    /// chapter's page view while a box is entered, so without this check the
    /// toolbar formatted whatever was selected in the chapter behind the box.
    private var enteredSidebar: SidebarTextView? {
        (textView as? PageTextView)?.pageStack?.enteredSidebarTextView
    }

    /// Where character-level commands (bold, italic, bullets) apply: the
    /// entered box, else the chapter.
    private var characterTarget: NSTextView? { enteredSidebar ?? textView }

    /// Where paragraph-level commands (styles, callouts, images, sidebars)
    /// apply. A box can't hold those, so while one is entered there is no
    /// target — the command beeps rather than reaching the chapter behind it.
    private var paragraphTarget: NSTextView? {
        guard enteredSidebar == nil else {
            NSSound.beep()
            return nil
        }
        return textView
    }

    // MARK: - Images

    func chooseImage() {
        if let stack = (textView as? PageTextView)?.pageStack, stack.isPictureBookCanvas {
            stack.exitSidebar()
        }
        guard let textView = paragraphTarget else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Insert"

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK,
                  let url = panel.url,
                  let data = try? Data(contentsOf: url),
                  let image = NSImage(data: data)
            else { return }
            self?.insertImage(
                image,
                sourceData: data,
                contentType: try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
                filename: url.lastPathComponent
            )
        }

        if let window = textView.window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    func insertImage(
        _ image: NSImage,
        sourceData: Data? = nil,
        contentType: UTType? = nil,
        filename: String? = nil
    ) {
        guard let textView = paragraphTarget else { return }
        let stack = (textView as? PageTextView)?.pageStack
        let maximumWidth = if let stack, stack.isPictureBookCanvas {
            stack.pageLayout.paperSize.width
        } else {
            stack?.pageLayout.contentWidth ?? textView.textContainer?.containerSize.width ?? image.size.width
        }
        RichTextImageInserter.insert(
            image,
            sourceData: sourceData,
            contentType: contentType,
            filename: filename,
            into: textView,
            at: stack?.isPictureBookCanvas == true
                ? NSRange(location: textView.textStorage?.length ?? 0, length: 0)
                : textView.selectedRange(),
            maximumWidth: maximumWidth
        )
    }

    // MARK: - Navigation

    /// Moves keyboard focus into the text, keeping its selection, and brings
    /// the caret into view. Used when the chapter title is finished with
    /// Return or Tab.
    func focusText() {
        guard let textView else { return }
        if let stack = (textView as? PageTextView)?.pageStack {
            stack.scroll(toCharacterRange: textView.selectedRange())
            return
        }
        textView.window?.makeFirstResponder(textView)
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    /// Scrolls the editor to a character range (used by the outline to jump to
    /// a heading, and by project-wide Find to jump to a match) and selects it,
    /// so the destination text is actually visible/highlighted rather than
    /// just placing a collapsed cursor at its start.
    func scroll(to range: NSRange) {
        // In the per-page editor the target may live on a different page than
        // the focused one, and a page view's scrollRangeToVisible only
        // understands its own container. Let the stack resolve it.
        if let stack = (textView as? PageTextView)?.pageStack {
            stack.scroll(toCharacterRange: range)
            return
        }
        guard let textView, range.location != NSNotFound else { return }
        let length = textView.textStorage?.length ?? 0
        guard range.location <= length else { return }
        let clamped = NSRange(location: range.location, length: min(range.length, length - range.location))
        textView.scrollRangeToVisible(clamped)
        textView.setSelectedRange(clamped)
        textView.window?.makeFirstResponder(textView)
    }

    /// Jumps to a project search match inside a sidebar box (`range` is in the
    /// box's own text).
    func revealSidebar(anchor: Int, selecting range: NSRange) {
        (textView as? PageTextView)?.pageStack?.revealSidebar(anchor: anchor, selecting: range)
    }

    /// Jumps to a project search match in an image's caption.
    func revealImage(at anchor: Int) {
        (textView as? PageTextView)?.pageStack?.revealImage(at: anchor)
    }

    @Published private(set) var currentCanvasFont: NSFont?
    @Published private(set) var currentCanvasColor: NSColor = .black

    func refreshCanvasFormatting() {
        let font = canvasTextTarget.flatMap { view -> NSFont? in
            let range = view.selectedRange()
            if range.length > 0,
               let font = view.textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont {
                return font
            }
            return view.typingAttributes[.font] as? NSFont ?? bodyFont
        }
        if currentCanvasFont != font { currentCanvasFont = font }

        let color = canvasTextTarget.flatMap { view -> NSColor? in
            let range = view.selectedRange()
            if range.length > 0,
               let color = view.textStorage?.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor {
                return color
            }
            return view.typingAttributes[.foregroundColor] as? NSColor
        } ?? .black
        if currentCanvasColor != color { currentCanvasColor = color }
    }

    private var canvasTextTarget: SidebarTextView? {
        guard let view = enteredSidebar, view.isCanvasTextBox, view.isEditable else { return nil }
        return view
    }

    func setCanvasFontFamily(_ family: String?) {
        changeCanvasFont { $0.withFamily(family) }
    }

    func setCanvasFontSize(_ size: Double) {
        guard size.isFinite, (1...512).contains(size) else { return }
        changeCanvasFont { NSFontManager.shared.convert($0, toSize: size) }
    }

    func setCanvasTextColor(_ color: NSColor) {
        guard let view = canvasTextTarget else { return }
        let color = color.usingColorSpace(.sRGB) ?? color
        let range = view.selectedRange()
        if range.length == 0 {
            view.typingAttributes[.foregroundColor] = color
        } else if let storage = view.textStorage,
                  NSMaxRange(range) <= storage.length,
                  view.shouldChangeText(in: range, replacementString: nil) {
            storage.addAttribute(.foregroundColor, value: color, range: range)
            view.didChangeText()
        }
        refreshCanvasFormatting()
    }

    private func changeCanvasFont(_ transform: (NSFont) -> NSFont) {
        guard let view = canvasTextTarget else { return }
        let range = view.selectedRange()
        if range.length == 0 {
            let font = view.typingAttributes[.font] as? NSFont ?? bodyFont
            view.typingAttributes[.font] = transform(font)
        } else if let storage = view.textStorage,
                  NSMaxRange(range) <= storage.length,
                  view.shouldChangeText(in: range, replacementString: nil) {
            storage.beginEditing()
            storage.enumerateAttribute(.font, in: range) { value, run, _ in
                storage.addAttribute(.font, value: transform(value as? NSFont ?? bodyFont), range: run)
            }
            storage.endEditing()
            view.didChangeText()
        }
        refreshCanvasFormatting()
    }

    // MARK: - Character formatting

    func toggleBold() { toggleSymbolicTrait(.bold) }
    func toggleItalic() { toggleSymbolicTrait(.italic) }

    private func toggleSymbolicTrait(_ trait: NSFontDescriptor.SymbolicTraits) {
        guard let textView = characterTarget else { return }
        let range = textView.selectedRange()

        // No selection: flip the trait for newly typed text.
        defer { refreshCanvasFormatting() }
        if range.length == 0 {
            let current = (textView.typingAttributes[.font] as? NSFont) ?? bodyFont
            let isOn = current.fontDescriptor.symbolicTraits.contains(trait)
            textView.typingAttributes[.font] = font(current, setting: trait, on: !isOn)
            return
        }

        guard let storage = textView.textStorage,
              textView.shouldChangeText(in: range, replacementString: nil) else { return }

        // If every run already has the trait, turn it off; otherwise turn it on.
        var allHaveTrait = true
        storage.enumerateAttribute(.font, in: range, options: []) { value, _, _ in
            let runFont = (value as? NSFont) ?? bodyFont
            if !runFont.fontDescriptor.symbolicTraits.contains(trait) { allHaveTrait = false }
        }
        let turnOn = !allHaveTrait

        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, subRange, _ in
            let runFont = (value as? NSFont) ?? bodyFont
            storage.addAttribute(.font, value: font(runFont, setting: trait, on: turnOn), range: subRange)
        }
        storage.endEditing()
        textView.didChangeText()
    }

    private func font(_ font: NSFont, setting trait: NSFontDescriptor.SymbolicTraits, on: Bool) -> NSFont {
        var traits = font.fontDescriptor.symbolicTraits
        if on { traits.insert(trait) } else { traits.remove(trait) }
        let descriptor = font.fontDescriptor.withSymbolicTraits(traits)
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    // MARK: - Paragraph styles (headings)

    /// Recomputes `currentStyle` from the font at the cursor (or the start of
    /// the selection), classified the same way `WordDocumentExporter` maps
    /// fonts back to Word heading styles: bold size bands, else body. Called
    /// on every selection change and after applying a style.
    func selectionDidChange() {
        refreshCanvasFormatting()
        guard let textView else {
            currentStyle = .body
            currentCallout = nil
            return
        }
        let location = textView.selectedRange().location
        let storageLength = textView.textStorage?.length ?? 0
        // Classify the callout at the cursor. At end-of-text (location ==
        // length) there's no character to read, so report no callout.
        if location < storageLength,
           let raw = textView.textStorage?.attribute(.inklingCallout, at: location, effectiveRange: nil) as? String {
            currentCallout = CalloutKind(storedRawValue: raw)
        } else {
            currentCallout = nil
        }

        let font: NSFont?
        if location < storageLength {
            font = textView.textStorage?.attribute(.font, at: location, effectiveRange: nil) as? NSFont
        } else {
            font = textView.typingAttributes[.font] as? NSFont
        }
        guard let font else {
            currentStyle = .body
            return
        }
        let bold = font.fontDescriptor.symbolicTraits.contains(.bold)
        if bold && font.pointSize >= 25 { currentStyle = .title }
        else if bold && font.pointSize >= 19 { currentStyle = .heading }
        else if bold && font.pointSize >= 15 { currentStyle = .subheading }
        else { currentStyle = .body }
    }

    func applyStyle(_ style: TextStyle) {
        guard let textView = enteredSidebar.flatMap({ $0.isCanvasTextBox ? $0 : nil }) ?? paragraphTarget, let storage = textView.textStorage else { return }
        let paragraphRange = (textView.string as NSString).paragraphRange(for: textView.selectedRange())
        guard textView.shouldChangeText(in: paragraphRange, replacementString: nil) else { return }

        let font = style.font(familyName: fontFamilyName)
        storage.addAttribute(.font, value: font, range: paragraphRange)
        textView.typingAttributes[.font] = font

        // Only body carries the first-line indent; a Title or Heading sits
        // flush. Without this, switching a paragraph to a heading would leave
        // the body indent behind on it.
        // A callout sets its own indents to inset its box, so leave those
        // paragraphs' indentation alone — otherwise re-styling text inside a
        // callout flattens the box against the margin.
        let indent: CGFloat = style == .body ? RichTextCodec.defaultFirstLineIndent : 0
        storage.enumerateAttribute(.paragraphStyle, in: paragraphRange) { value, range, _ in
            guard !Self.isInCallout(storage, at: range.location) else { return }
            storage.addAttribute(
                .paragraphStyle,
                value: Self.paragraphStyle(value as? NSParagraphStyle, firstLineIndent: indent),
                range: range
            )
        }
        if !Self.isInCallout(storage, at: paragraphRange.location) {
            textView.typingAttributes[.paragraphStyle] = Self.paragraphStyle(
                textView.typingAttributes[.paragraphStyle] as? NSParagraphStyle,
                firstLineIndent: indent
            )
        }

        textView.didChangeText()
        selectionDidChange()
    }

    private static func isInCallout(_ storage: NSTextStorage, at location: Int) -> Bool {
        guard location >= 0, location < storage.length else { return false }
        return storage.attribute(.inklingCallout, at: location, effectiveRange: nil) != nil
    }

    /// `base` with its first-line indent replaced, keeping everything else.
    /// A missing base starts from the document default rather than a blank
    /// style, so this can't silently drop the paragraph spacing.
    private static func paragraphStyle(
        _ base: NSParagraphStyle?,
        firstLineIndent: CGFloat
    ) -> NSParagraphStyle {
        let source = base ?? RichTextCodec.defaultParagraphStyle
        let updated = (source.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        updated.firstLineHeadIndent = firstLineIndent
        return updated
    }

    // MARK: - Callouts

    /// Wraps the selection's paragraph(s) in a callout of `kind` (or re-tags an
    /// existing callout to a different kind). Operates on whole paragraphs, like
    /// `applyStyle`, so a callout is always a clean run of paragraphs.
    func applyCallout(_ kind: CalloutKind) {
        guard let textView = paragraphTarget, let storage = textView.textStorage else { return }
        let range = (textView.string as NSString).paragraphRange(for: textView.selectedRange())
        guard range.length > 0, textView.shouldChangeText(in: range, replacementString: nil) else { return }

        storage.beginEditing()
        CalloutStyling.apply(kind, to: storage, range: range)
        storage.endEditing()
        textView.didChangeText()
        // No explicit relayout: a callout changes attributes only, and
        // `PageStackView` now repaginates on `.editedAttributes` as well as on
        // `.editedCharacters`, so the reserved box padding grows the page stack
        // on its own.
        textView.needsDisplay = true
        selectionDidChange()
    }

    /// Removes any callout covering the selection's paragraph(s), resetting them
    /// to plain body paragraphs.
    func removeCallout() {
        guard let textView = paragraphTarget, let storage = textView.textStorage else { return }
        let range = (textView.string as NSString).paragraphRange(for: textView.selectedRange())
        guard range.length > 0, textView.shouldChangeText(in: range, replacementString: nil) else { return }

        storage.beginEditing()
        CalloutStyling.remove(from: storage, range: range)
        storage.endEditing()
        textView.didChangeText()
        textView.needsDisplay = true
        selectionDidChange()
    }

    // MARK: - Floating sidebar

    /// Inserts a floating margin sidebar at the caret and enters it for typing.
    func insertSidebar() {
        if let stack = (textView as? PageTextView)?.pageStack, stack.isPictureBookCanvas {
            stack.insertSidebar()
        } else {
            (paragraphTarget as? PageTextView)?.pageStack?.insertSidebar()
        }
    }

    func moveCanvasLayer(forward: Bool) {
        (textView as? PageTextView)?.pageStack?.moveCanvasLayer(forward: forward)
    }

    // MARK: - Bullet list

    /// Toggles a simple bullet ("• ⇥") prefix on every paragraph touched by the
    /// selection. Applied/removed uniformly: if all are already bulleted, it
    /// removes them; otherwise it adds them.
    func toggleBulletList() {
        guard let textView = characterTarget, let storage = textView.textStorage else { return }
        let full = textView.string as NSString
        let selectionParagraphs = full.paragraphRange(for: textView.selectedRange())
        guard textView.shouldChangeText(in: selectionParagraphs, replacementString: nil) else { return }

        let marker = "•\t"
        let markerLength = (marker as NSString).length

        var paragraphStarts: [Int] = []
        full.enumerateSubstrings(in: selectionParagraphs, options: [.byParagraphs, .substringNotRequired]) { _, subRange, _, _ in
            paragraphStarts.append(subRange.location)
        }
        // NSString has no paragraph to enumerate for an empty document or the
        // trailing empty paragraph after a newline. The caret still names a
        // valid insertion point where a new list can begin.
        if paragraphStarts.isEmpty, selectionParagraphs.length == 0 {
            paragraphStarts = [selectionParagraphs.location]
        }

        let allBulleted = !paragraphStarts.isEmpty && paragraphStarts.allSatisfy { location in
            location + markerLength <= full.length
                && full.substring(with: NSRange(location: location, length: markerLength)) == marker
        }

        storage.beginEditing()
        // Edit back-to-front so earlier locations stay valid.
        for location in paragraphStarts.sorted(by: >) {
            if allBulleted {
                storage.replaceCharacters(in: NSRange(location: location, length: markerLength), with: "")
            } else {
                let attributedMarker = NSAttributedString(
                    string: marker,
                    attributes: [.font: (textView.typingAttributes[.font] as? NSFont) ?? bodyFont]
                )
                storage.replaceCharacters(in: NSRange(location: location, length: 0), with: attributedMarker)
            }
        }
        storage.endEditing()
        textView.didChangeText()
    }
}
