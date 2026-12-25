//
//  MainMenu.swift
//  Inkling
//
//  Builds the application main menu in code (no storyboard/xib). Items use
//  nil targets so they route through the responder chain to whatever object
//  handles them — NSDocumentController for New/Open, the active NSDocument
//  for Save/Revert, the first responder for Edit actions, and so on.
//

import Cocoa

enum MainMenu {

    static func build() -> NSMenu {
        let mainMenu = NSMenu()
        mainMenu.addItem(makeAppMenu())
        mainMenu.addItem(makeFileMenu())
        mainMenu.addItem(makeEditMenu())
        mainMenu.addItem(makeFormatMenu())
        mainMenu.addItem(makeViewMenu())
        mainMenu.addItem(makeWindowMenu())
        return mainMenu
    }

    // MARK: - Helpers

    private static func item(
        _ title: String,
        _ selector: String,
        _ key: String = "",
        modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: Selector(selector), keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        return item
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let container = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        items.forEach { menu.addItem($0) }
        container.submenu = menu
        return container
    }

    // MARK: - App menu

    private static func makeAppMenu() -> NSMenuItem {
        let appName = ProcessInfo.processInfo.processName
        return submenu(appName, [
            item("About \(appName)", "orderFrontStandardAboutPanel:", ""),
            .separator(),
            item("Settings…", "showProjectSettings:", ","),
            .separator(),
            {
                let hideOthers = item("Hide Others", "hideOtherApplications:", "h")
                hideOthers.keyEquivalentModifierMask = [.command, .option]
                return hideOthers
            }(),
            item("Hide \(appName)", "hide:", "h"),
            item("Show All", "unhideAllApplications:", ""),
            .separator(),
            item("Quit \(appName)", "terminate:", "q"),
        ])
    }

    // MARK: - File menu

    private static func makeFileMenu() -> NSMenuItem {
        let saveAs = item("Save As…", "saveDocumentAs:", "s")
        saveAs.keyEquivalentModifierMask = [.command, .shift]

        let printChapter = item("Print Chapter…", "printChapter:", "p")
        printChapter.keyEquivalentModifierMask = [.command, .shift]

        let exportText = item("Export as Plain Text…", "exportProjectAsPlainText:", "e")
        exportText.keyEquivalentModifierMask = [.command, .shift]

        let exportWord = item("Export Word Chapters…", "exportWordChapters:", "e")
        exportWord.keyEquivalentModifierMask = [.command, .option]

        let newPictureBook = item("Picture Book", "newPictureBook:", "n")
        newPictureBook.keyEquivalentModifierMask = [.command, .control]

        // ⇧⌘N stays distinct from the two project creation commands.
        let newChapter = item("New Chapter", "newChapter:", "n")
        newChapter.keyEquivalentModifierMask = [.command, .shift]

        // macOS automatically augments a document app's File menu with a
        // populated "Open Recent" plus Close All / Rename / Move To /
        // Revert To (the version browser) / Share, so we don't add those here —
        // doing so produced a duplicate, empty "Open Recent".
        return submenu("File", [
            submenu("New", [
                item("Manuscript", "newDocument:", "n"),
                newPictureBook,
            ]),
            newChapter,
            item("Open…", "openDocument:", "o"),
            .separator(),
            item("Close", "performClose:", "w"),
            item("Save…", "saveDocument:", "s"),
            saveAs,
            item("Duplicate", "duplicateDocument:", ""),
            .separator(),
            item("Print Project…", "printProject:", "p"),
            printChapter,
            .separator(),
            item("Import Word Chapters…", "importWordChapters:", ""),
            exportWord,
            exportText,
            item("Export Plain Text Chapters…", "exportPlainTextChapters:", ""),
        ])
    }

    // MARK: - Edit menu

    private static func makeEditMenu() -> NSMenuItem {
        let redo = item("Redo", "redo:", "z")
        redo.keyEquivalentModifierMask = [.command, .shift]

        // Plain Paste restyles the incoming text to match its destination, so
        // the escape hatch is the one that keeps the source's own formatting.
        // ⇧⌥⌘V is what Pages and Word use for the odd-one-out paste.
        let pasteWithFormatting = item("Paste with Formatting", "pasteWithFormatting:", "v")
        pasteWithFormatting.keyEquivalentModifierMask = [.command, .shift, .option]

        return submenu("Edit", [
            item("Undo", "undo:", "z"),
            redo,
            .separator(),
            item("Cut", "cut:", "x"),
            item("Copy", "copy:", "c"),
            item("Paste", "paste:", "v"),
            pasteWithFormatting,
            item("Delete", "delete:", ""),
            item("Select All", "selectAll:", "a"),
            .separator(),
            makeFindMenu(),
        ])
    }

    /// The standard TextKit find bar, driven through the responder chain by
    /// `performTextFinderAction:`. The item tags are `NSTextFinder.Action` raw
    /// values, which the focused text view reads to decide what to do.
    private static func makeFindMenu() -> NSMenuItem {
        func finderItem(
            _ title: String,
            _ action: NSTextFinder.Action,
            _ key: String,
            modifiers: NSEvent.ModifierFlags = .command
        ) -> NSMenuItem {
            let item = NSMenuItem(
                title: title,
                action: #selector(NSResponder.performTextFinderAction(_:)),
                keyEquivalent: key
            )
            item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
            item.tag = action.rawValue
            return item
        }

        return submenu("Find", [
            finderItem("Find…", .showFindInterface, "f"),
            finderItem("Find Next", .nextMatch, "g"),
            finderItem("Find Previous", .previousMatch, "g", modifiers: [.command, .shift]),
            finderItem("Use Selection for Find", .setSearchString, "e"),
            .separator(),
            // Inkling's cross-chapter search, distinct from the per-editor find
            // bar above. Routes to InklingDocument through the responder chain.
            item("Find & Replace in Project…", "showFindReplace:", "f", modifiers: [.command, .shift]),
        ])
    }

    // MARK: - Format menu

    /// Formatting for the chapter text. The actions are handled by
    /// `PageStackView`, which is on the responder chain whenever the caret
    /// is in a chapter (a sidebar box included), so they're disabled while
    /// typing in the title, the notes or the Shelf. These are the only owners
    /// of the shortcuts: a SwiftUI `.keyboardShortcut` on the same key would
    /// register it a second time.
    private static func makeFormatMenu() -> NSMenuItem {
        let styles = TextStyle.allCases.enumerated().map { index, style in
            let styleItem = item(style.label, "applyTextStyle:", style.shortcutKey)
            styleItem.tag = index
            return styleItem
        }
        let callouts = CalloutKind.allCases.enumerated().map { index, kind in
            let calloutItem = item(kind.menuLabel, "applyCalloutKind:")
            calloutItem.tag = index
            return calloutItem
        }
        let insertBox = item("Insert Sidebar", "insertSidebarBox:", "t")
        insertBox.keyEquivalentModifierMask = [.command, .shift]
        return submenu("Format", [
            submenu("Style", styles),
            .separator(),
            item("Bold", "toggleBoldface:", "b"),
            item("Italic", "toggleItalics:", "i"),
            item("Bullet List", "toggleBulletList:"),
            .separator(),
            submenu("Callout", callouts + [.separator(), item("Remove Callout", "removeCalloutBox:")]),
            insertBox,
            item("Insert Image…", "insertImageFromFile:"),
        ])
    }

    // MARK: - View menu

    private static func makeViewMenu() -> NSMenuItem {
        let actualSize = item("Actual Size", "actualSize:", "0")
        // ⌘0 is the Body style.
        actualSize.keyEquivalentModifierMask = [.command, .option]
        let sidebar = item("Hide Sidebar", "toggleSidebar:", "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        let panel = item("Hide Notes & Shelf Panel", "toggleNotesPanel:", "n")
        panel.keyEquivalentModifierMask = [.command, .option]
        let fullScreen = item("Enter Full Screen", "toggleFullScreen:", "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        return submenu("View", [
            item("Zoom In", "zoomIn:", "+"),
            item("Zoom Out", "zoomOut:", "-"),
            actualSize,
            item("Zoom to Fit", "zoomToFit:"),
            .separator(),
            sidebar,
            panel,
            item("Typewriter Scrolling", "toggleTypewriterScrolling:"),
            .separator(),
            fullScreen,
        ])
    }

    // MARK: - Window menu

    private static func makeWindowMenu() -> NSMenuItem {
        let windowItem = submenu("Window", [
            item("Minimize", "performMiniaturize:", "m"),
            item("Zoom", "performZoom:", ""),
            .separator(),
            // Title is updated dynamically (Show/Hide) by
            // InklingDocument.validateUserInterfaceItem(_:).
            item("Show Project Notes", "toggleProjectNotes:", ""),
            .separator(),
            item("Bring All to Front", "arrangeInFront:", ""),
        ])
        // Let AppKit manage the list of open windows in this menu.
        NSApp.windowsMenu = windowItem.submenu
        return windowItem
    }
}
