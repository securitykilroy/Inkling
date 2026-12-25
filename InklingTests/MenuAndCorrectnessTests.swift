//
//  MenuAndCorrectnessTests.swift
//  InklingTests
//
//  The Format and View menus, and three small correctness fixes: a selected
//  image's remembered position follows edits before it, image undo finds
//  its image by identity, and project search results refresh per chapter.
//

import AppKit
import Testing
@testable import Inkling

@MainActor
struct MenuAndCorrectnessTests {

    // MARK: - Menus

    private static func allItems(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in [item] + (item.submenu.map(allItems) ?? []) }
    }

    @Test func formatAndViewMenusExist() throws {
        let menu = MainMenu.build()
        let titles = menu.items.map { $0.submenu?.title ?? $0.title }
        #expect(titles.contains("Format"))
        #expect(titles.contains("View"))

        let items = Self.allItems(menu)
        func item(_ action: String) -> NSMenuItem? { items.first { $0.action == Selector(action) } }
        #expect(item("toggleBoldface:")?.keyEquivalent == "b")
        #expect(item("toggleItalics:")?.keyEquivalent == "i")
        #expect(item("zoomIn:")?.keyEquivalent == "+")
        #expect(item("zoomOut:")?.keyEquivalent == "-")
        #expect(item("toggleFullScreen:") != nil)
        #expect(item("toggleSidebar:") != nil)
        #expect(item("toggleNotesPanel:") != nil)
        #expect(item("toggleTypewriterScrolling:") != nil)
        let styles = items.filter { $0.action == Selector("applyTextStyle:") }
        #expect(styles.map(\.keyEquivalent) == ["1", "2", "3", "0"])
    }

    @Test func newProjectTypesAreDirectMenuCommands() throws {
        let file = try #require(MainMenu.build().item(withTitle: "File")?.submenu)
        let new = try #require(file.item(withTitle: "New")?.submenu)
        #expect(new.items.map(\.title) == ["Manuscript", "Picture Book"])
        #expect(new.items.first?.action == #selector(NSDocumentController.newDocument(_:)))
        #expect(new.items.last?.action == #selector(AppDelegate.newPictureBook(_:)))
        #expect(new.items.last?.keyEquivalentModifierMask == [.command, .control])
    }

    /// One owner per shortcut: the same key equivalent twice makes AppKit
    /// pick one silently.
    @Test func noTwoMenuItemsShareAShortcut() {
        var seen: [String: String] = [:]
        var clashes: [String] = []
        for item in Self.allItems(MainMenu.build()) where !item.keyEquivalent.isEmpty {
            let key = "\(item.keyEquivalentModifierMask.rawValue)-\(item.keyEquivalent)"
            if let other = seen[key] { clashes.append("\(other) / \(item.title)") }
            seen[key] = item.title
        }
        #expect(clashes.isEmpty, "\(clashes)")
    }

    // MARK: - Format menu actions

    private static func styledStack(_ text: String) -> (PageStackView, RichTextController) {
        let stack = PageStackView()
        stack.setAttributedString(NSAttributedString(
            string: text, attributes: [.font: TextStyle.body.font]
        ))
        let controller = RichTextController()
        controller.textView = stack.pageViews[0]
        stack.formatController = controller
        return (stack, controller)
    }

    @Test func formatMenuStyleAppliesAndIsChecked() {
        let (stack, controller) = Self.styledStack("A heading\nBody text.")
        stack.pageViews[0].setSelectedRange(NSRange(location: 2, length: 0))
        let heading = NSMenuItem(title: "Heading", action: #selector(PageStackView.applyTextStyle(_:)), keyEquivalent: "")
        heading.tag = TextStyle.allCases.firstIndex(of: .heading)!

        stack.applyTextStyle(heading)

        let font = stack.storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == TextStyle.heading.pointSize)
        #expect(controller.currentStyle == .heading)
        #expect(stack.validateMenuItem(heading))
        #expect(heading.state == .on)
        // The second paragraph is untouched.
        let body = stack.storage.attribute(.font, at: 12, effectiveRange: nil) as? NSFont
        #expect(body?.pointSize == TextStyle.body.pointSize)
    }

    @Test func formatMenuBoldTogglesTheSelection() {
        let (stack, controller) = Self.styledStack("Make this bold.")
        defer { withExtendedLifetime(controller) {} }
        stack.pageViews[0].setSelectedRange(NSRange(location: 5, length: 4))
        stack.toggleBoldface(nil)
        let font = stack.storage.attribute(.font, at: 6, effectiveRange: nil) as? NSFont
        #expect(font?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        let before = stack.storage.attribute(.font, at: 1, effectiveRange: nil) as? NSFont
        #expect(before?.fontDescriptor.symbolicTraits.contains(.bold) == false)
    }

    @Test func formatMenuIsDisabledWithoutAnEditableChapter() {
        let (stack, controller) = Self.styledStack("Text.")
        defer { withExtendedLifetime(controller) {} }
        let bold = NSMenuItem(title: "Bold", action: #selector(PageStackView.toggleBoldface(_:)), keyEquivalent: "")
        #expect(stack.validateMenuItem(bold))
        stack.isContentEditable = false
        #expect(!stack.validateMenuItem(bold))
    }

    // MARK: - Images

    private static func stackWithImage(at location: Int) -> PageStackView {
        let text = NSMutableAttributedString(string: "Before the image. After the image.",
                                              attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let image = NSImage(size: NSSize(width: 100, height: 80))
        image.addRepresentation(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 100, pixelsHigh: 80, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!)
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: 0, width: 100, height: 80)
        text.insert(NSAttributedString(attachment: attachment), at: location)
        let stack = PageStackView()
        stack.setAttributedString(text)
        stack.prepareFloatingImages()
        return stack
    }

    @Test func aSelectedImageFollowsTextInsertedBeforeIt() throws {
        let stack = Self.stackWithImage(at: 18)
        #expect(stack.floatingAttachment(at: 18) != nil)
        stack.selectImage(at: 18, in: stack.pageViews[0])

        stack.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "New. ")

        #expect(stack.selectedImageLocation == 23)
        #expect(stack.floatingAttachment(at: 23) != nil)
    }

    @Test func aSelectedImageIsDeselectedWhenItIsRemoved() {
        let stack = Self.stackWithImage(at: 18)
        stack.selectImage(at: 18, in: stack.pageViews[0])
        stack.storage.replaceCharacters(in: NSRange(location: 17, length: 2), with: "")
        #expect(stack.selectedImageLocation == nil)
    }

    /// Undo finds the image itself, not whatever now sits where it was when
    /// the action was recorded.
    @Test func undoingACaptionFindsTheImageAfterTextBeforeItChanged() throws {
        let stack = Self.stackWithImage(at: 18)
        let attachment = try #require(stack.floatingAttachment(at: 18))
        let undo = stack.sharedUndoManager
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        stack.setCaption("A lighthouse", ofImageAt: 18)
        undo.endUndoGrouping()
        #expect(attachment.caption == "A lighthouse")

        // Text before the image changes without an undo step of its own.
        undo.disableUndoRegistration()
        stack.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "New. ")
        undo.enableUndoRegistration()
        #expect(stack.floatingAttachment(at: 23) === attachment)

        undo.undo()
        #expect(attachment.caption == nil)
    }

    // MARK: - Project search refresh

    private static func match(_ chapter: UUID, _ location: Int) -> SearchMatch {
        SearchMatch(
            chapterID: chapter, chapterTitle: "", range: NSRange(location: location, length: 1),
            snippetBefore: "", snippetMatch: "", snippetAfter: ""
        )
    }

    @Test func refreshedSearchReplacesOnlyTheEditedChaptersMatches() {
        let a = UUID(), b = UUID(), c = UUID()
        let old = [Self.match(a, 1), Self.match(b, 5), Self.match(b, 9), Self.match(c, 2)]
        let fresh = [Self.match(b, 7)]

        let merged = ProjectSearch.merging(old, refreshing: [b], with: fresh, order: [a, b, c])

        #expect(merged.map(\.chapterID) == [a, b, c])
        #expect(merged.map(\.range.location) == [1, 7, 2])
    }

    @Test func refreshedSearchDropsDeletedChaptersAndKeepsChapterOrder() {
        let a = UUID(), b = UUID(), c = UUID()
        let old = [Self.match(a, 1), Self.match(b, 5), Self.match(c, 2)]
        // `a` was edited and now matches twice; `b` is gone.
        let fresh = [Self.match(a, 3), Self.match(a, 8)]

        let merged = ProjectSearch.merging(old, refreshing: [a, b], with: fresh, order: [a, c])

        #expect(merged.map(\.chapterID) == [a, a, c])
        #expect(merged.map(\.range.location) == [3, 8, 2])
    }
}
