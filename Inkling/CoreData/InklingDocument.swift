//
//  InklingDocument.swift
//  Inkling
//
//  The document. Each open Inkling project is one NSPersistentDocument
//  backed by its own Core Data store (a single .inkling file). The document
//  creates its window in makeWindowControllers(), hosting the SwiftUI UI via
//  NSHostingController and injecting the document's managed object context.
//

import Cocoa
import CoreData
import SwiftUI
import UniformTypeIdentifiers

@objc(InklingDocument)
final class InklingDocument: NSPersistentDocument {

    /// A single, shared managed object model for every open document.
    ///
    /// By default each NSPersistentDocument builds its own NSManagedObjectModel.
    /// With more than one document open, multiple model instances each contain
    /// the `Project`/`Chapter` entities, and both models claim the same
    /// `@objc` subclass — so `+[Project entity]` can no longer disambiguate and
    /// creating/fetching objects traps. Sharing one model instance fixes it.
    private static let sharedModel: NSManagedObjectModel = {
        if let url = Bundle.main.url(forResource: "Inkling", withExtension: "momd"),
           let model = NSManagedObjectModel(contentsOf: url) {
            return model
        }
        if let url = Bundle.main.url(forResource: "Inkling", withExtension: "mom"),
           let model = NSManagedObjectModel(contentsOf: url) {
            return model
        }
        return NSManagedObjectModel.mergedModel(from: [Bundle.main]) ?? NSManagedObjectModel()
    }()

    override var managedObjectModel: NSManagedObjectModel? {
        Self.sharedModel
    }

    /// Stops Undo and Redo from rolling a chapter's text back. Installed with
    /// the document, not the window, so it covers every way an undo can
    /// arrive. See `RichTextUndoGuard`.
    private(set) var undoGuard: RichTextUndoGuard?

    override init() {
        super.init()
        undoGuard = RichTextUndoGuard(document: self)
    }

    /// Enable automatic lightweight migration so documents written by an older
    /// model (e.g. before `Project.author` existed) still open. The change is
    /// additive and optional, so Core Data can infer the mapping.
    override func configurePersistentStoreCoordinator(
        for url: URL,
        ofType fileType: String,
        modelConfiguration configuration: String?,
        storeOptions: [String: Any]? = nil
    ) throws {
        var options = storeOptions ?? [:]
        options[NSMigratePersistentStoresAutomaticallyOption] = true
        options[NSInferMappingModelAutomaticallyOption] = true
        // A project saved before the switch to SQLite is an XML store. Open it
        // as one; `write(to:...)` converts it the next time it is saved.
        let storeType = ProjectFileFormat.storeType(forFileAt: url)
        if storeType == ProjectFileFormat.storeType {
            options.merge(ProjectFileFormat.sqliteOptions) { _, new in new }
        }
        storeTypeBeingOpened = storeType
        defer { storeTypeBeingOpened = nil }
        try super.configurePersistentStoreCoordinator(
            for: url,
            ofType: fileType,
            modelConfiguration: configuration,
            storeOptions: options
        )
    }

    /// Extends the sandbox to SQLite's journal beside the current file. See
    /// `SQLiteJournalAccess`.
    private var journalAccess: SQLiteJournalAccess?

    nonisolated override var fileURL: URL? {
        didSet {
            guard fileURL != oldValue else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { updateJournalAccess() }
            } else {
                DispatchQueue.main.async { self.updateJournalAccess() }
            }
        }
    }

    @MainActor
    private func updateJournalAccess() {
        journalAccess?.invalidate()
        journalAccess = fileURL.map { SQLiteJournalAccess(projectURL: $0) }
    }

    /// True while the open file is still a pre-SQLite XML store.
    var isBackedByLegacyStore: Bool {
        managedObjectContext?.persistentStoreCoordinator?.persistentStores
            .contains { $0.type == NSXMLStoreType } ?? false
    }

    /// The store type `configurePersistentStoreCoordinator` is opening, so
    /// the superclass opens a legacy XML file as XML rather than as SQLite.
    private var storeTypeBeingOpened: String?

    /// New projects, and every project saved from now on, are SQLite. See
    /// `ProjectFileFormat`.
    override func persistentStoreType(forFileType fileType: String) -> String {
        storeTypeBeingOpened ?? ProjectFileFormat.storeType
    }

    /// A plain Save writes into the store the file was opened with, so a
    /// legacy XML project would stay XML for ever. Convert it instead. (Save
    /// As and a new project's first save already migrate to SQLite through
    /// the superclass, via `persistentStoreType(forFileType:)`.)
    nonisolated override func write(
        to url: URL,
        ofType typeName: String,
        for saveOperation: NSDocument.SaveOperationType,
        originalContentsURL absoluteOriginalContentsURL: URL?
    ) throws {
        // NSPersistentDocument saves on the main thread.
        let converts = MainActor.assumeIsolated {
            saveOperation == .saveOperation && isBackedByLegacyStore
        }
        guard converts else {
            try super.write(
                to: url, ofType: typeName, for: saveOperation,
                originalContentsURL: absoluteOriginalContentsURL
            )
            return
        }
        try MainActor.assumeIsolated { try convertLegacyStore(savingTo: url) }
    }

    /// Rewrites the open XML store as SQLite at `url`, unsaved changes
    /// included.
    ///
    /// The SQLite database is created at its final path rather than built
    /// elsewhere and moved into place: SQLite treats moving an open database
    /// file as corruption ("vnode renamed while in use") and drops its file
    /// handles, which left the document unable to save again. An XML store is
    /// held entirely in memory once open, so its file can be set aside first.
    /// If anything fails before the SQLite file exists, the XML file is put
    /// back exactly as it was.
    private func convertLegacyStore(savingTo url: URL) throws {
        guard let context = managedObjectContext,
              let coordinator = context.persistentStoreCoordinator,
              let legacy = coordinator.persistentStores.first(where: { $0.type == NSXMLStoreType })
        else { throw CocoaError(.fileWriteUnknown) }

        let fileManager = FileManager.default
        // Set aside among the crash-recovery copies, not in the temp folder.
        // Between removing the original and finishing the migration this is
        // the only copy of the project on disk; if the app dies there, the
        // launch prompt finds it (it is an XML store like any safety copy)
        // and offers it back, instead of it sitting unseen in a temp folder.
        // Inside the sandbox container, which needs no extra file access.
        let backupDirectory = CrashRecovery.directory
        try fileManager.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        let name = url.deletingPathExtension().lastPathComponent
        let backup = backupDirectory.appendingPathComponent(
            "\(name) (before conversion) \(UUID().uuidString.prefix(8)).inkling"
        )
        try fileManager.copyItem(at: url, to: backup)
        coordinator.setURL(backup, for: legacy)

        do {
            try fileManager.removeItem(at: url)
            _ = try coordinator.migratePersistentStore(
                legacy, to: url,
                options: ProjectFileFormat.sqliteOptions,
                withType: ProjectFileFormat.storeType
            )
        } catch {
            // Nothing was converted: restore the original file and store.
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
            do {
                try fileManager.copyItem(at: backup, to: url)
                coordinator.setURL(url, for: legacy)
                try? fileManager.removeItem(at: backup)
            } catch {
                // Keep the backup: it is now the only copy on disk, and the
                // store still points at it, so the document stays intact and
                // Save As can write it somewhere else.
                NSLog("Inkling: could not restore %@ after a failed conversion; the original is at %@",
                      url.path, backup.path)
            }
            throw error
        }
        try? fileManager.removeItem(at: backup)
        // The SQLite file now holds everything the XML file did. If writing
        // the unsaved changes fails, they stay in memory and the next save
        // writes them in place, like any other SQLite save.
        try context.save()
    }


    /// Keep explicit save semantics: an edited existing project must ask the
    /// user to save when its window closes or the application quits.
    override nonisolated class var autosavesInPlace: Bool { false }

    // MARK: - Crash recovery

    /// Keeps a safety copy of unsaved work outside the document's own file.
    /// See `CrashRecovery.swift`. Created with the window, so a document that
    /// is never shown (e.g. in tests) takes no snapshots.
    private(set) var recovery: DocumentRecovery?

    /// Called when this document was opened from a safety copy left by a
    /// crash: it carries unsaved work, so treat it as edited (closing it must
    /// ask to save), and keep that copy until the writer decides.
    ///
    /// `scratch` is the temporary copy this document was actually read from
    /// (see `AppDelegate.openRecoveredCopy`). Its store may still be reading
    /// it — a Save As migrates the store from there — so it is deleted on
    /// close, not now. Nothing deleted it before, so one piled up in the temp
    /// folder per recovery.
    func adoptRecoveredCopy(at url: URL, readFrom scratch: URL? = nil) {
        if recovery == nil {
            recovery = DocumentRecovery(document: self)
        }
        recovery?.adopt(url)
        recoveryScratchURL = scratch
        updateChangeCount(.changeDone)
    }

    /// The temporary copy a recovered document was read from; see
    /// `adoptRecoveredCopy`.
    private(set) var recoveryScratchURL: URL?

    override func save(
        to url: URL,
        ofType typeName: String,
        for saveOperation: NSDocument.SaveOperationType,
        completionHandler: @escaping (Error?) -> Void
    ) {
        super.save(to: url, ofType: typeName, for: saveOperation) { [weak self] error in
            // Save To writes a copy and leaves this document's changes
            // unsaved, so its safety copy is still needed.
            if error == nil, saveOperation == .saveOperation || saveOperation == .saveAsOperation {
                self?.recovery?.discard()
            }
            completionHandler(error)
        }
    }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        try super.revert(toContentsOf: url, ofType: typeName)
        recovery?.discard()
    }

    /// Whether this macOS misplaces split-view scroll pockets unless the
    /// window uses full-size content. See `makeWindowControllers`.
    static var needsFullSizeContentForScrollPockets: Bool {
        if #available(macOS 27, *) { return false }
        return true
    }

    override func makeWindowControllers() {
        guard let context = managedObjectContext else {
            assertionFailure("Document has no managed object context")
            return
        }

        let rootView = ProjectRootView(
            context: context,
            documentName: displayName,
            initialPosition: fileURL.flatMap { LastEditPositionStore.position(for: $0) },
            onSelectionChange: { [weak self] id in self?.currentChapterID = id },
            onCaretChange: { [weak self] location in self?.currentCaretLocation = location }
        )
        .environment(\.managedObjectContext, context)
        .environmentObject(projectCommands)
        .environmentObject(lifecycle)

        let hosting = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hosting)
        // macOS 26 only: the sidebar's `.toolbar` gives this window a toolbar,
        // and macOS 26 then parks a 52pt-tall scroll pocket (a blur scrolling
        // content passes under) at the top of each split-view column. Without
        // full-size content those pockets land *inside* the content area,
        // above the detail column, and smear the chapter title. Full-size
        // content puts them behind the real title bar.
        //
        // macOS 27 no longer misplaces the pockets (checked on 27.3 in the
        // real app: the title is sharp without this), and full-size content
        // has a cost there: the editor's scroll view then registers with the
        // title bar's separator tracking, the AppKit path of a launch crash
        // (EXC_BAD_ACCESS under -[NSWindow registerScrollViewSeparatorTrackingAdapter:],
        // 23 Dec 2026). So the style is applied only where it is needed.
        //
        // With full-size content the title bar overlays the content view, so
        // the content size is the whole window; without it, the area below
        // the bar. Both give the same 984×967 window.
        if Self.needsFullSizeContentForScrollPockets {
            window.styleMask.insert(.fullSizeContentView)
            window.setContentSize(NSSize(width: 984, height: 967))
        } else {
            window.setContentSize(NSSize(width: 984, height: 915))
        }
        window.minSize = NSSize(width: 760, height: 480)
        window.title = displayName

        let controller = NSWindowController(window: window)
        controller.shouldCascadeWindows = true
        addWindowController(controller)

        if recovery == nil {
            recovery = DocumentRecovery(document: self)
        }
    }

    /// Bridge for menu commands that drive this window's SwiftUI layer (Project
    /// Settings, New Chapter). Injected into the root view's environment in
    /// `makeWindowControllers`; the `@objc` actions below poke it.
    let projectCommands = ProjectCommands()

    /// Signals the SwiftUI layer that this document is closing, so it stops
    /// reading Core Data objects that a late layout pass would fault out of a
    /// torn-down store. See `DocumentLifecycle`.
    let lifecycle = DocumentLifecycle()

    /// Raises the Project Settings sheet. Wired to the app menu's Settings…
    /// item (⌘,) through the responder chain, like the print/export actions.
    @objc func showProjectSettings(_ sender: Any?) {
        projectCommands.presentSettings()
    }

    /// Raises the project-wide Find & Replace sheet. Wired to the Edit menu's
    /// Find & Replace in Project… item (⇧⌘F) through the responder chain.
    @objc func showFindReplace(_ sender: Any?) {
        projectCommands.presentFindReplace()
    }

    /// Adds a chapter and selects it. Wired to the File menu's New Chapter item
    /// (⇧⌘N); the sidebar observes the request and reuses its own insert path so
    /// the menu and the toolbar button behave identically.
    @objc func newChapter(_ sender: Any?) {
        projectCommands.requestNewChapter()
    }

    /// Keep the shortcut available when focus is in the picture book's page list.
    @objc func insertSidebarBox(_ sender: Any?) {
        guard let stack = chapterEditorPage?.pageStack,
              stack.isPictureBookCanvas, stack.isContentEditable else { return }
        stack.insertSidebarBox(sender)
    }

    // MARK: - Find from anywhere in the project window

    /// The chapter editor's page holding the caret, if this window shows one.
    private var chapterEditorPage: PageTextView? {
        guard let content = windowControllers.first?.window?.contentView,
              let stack = Self.firstPageStack(in: content)
        else { return nil }
        return stack.focusedPageView ?? stack.pageViews.first
    }

    private static func firstPageStack(in view: NSView) -> PageStackView? {
        if let stack = view as? PageStackView { return stack }
        for subview in view.subviews {
            if let stack = firstPageStack(in: subview) { return stack }
        }
        return nil
    }

    /// The Find menu (⌘F, ⌘G, ⌘E…) travels the responder chain from whatever
    /// has focus. With the chapter list focused nothing on that path handles
    /// it, so it beeped. The document is the chain's last stop for its window:
    /// hand the command to the chapter editor, focused, as if the author had
    /// clicked into it first. A text view that handles find itself (the notes
    /// panel) never lets the command get this far.
    @objc func performTextFinderAction(_ sender: Any?) {
        guard let window = windowControllers.first?.window,
              let page = chapterEditorPage
        else {
            NSSound.beep()
            return
        }
        window.makeFirstResponder(page)
        page.performTextFinderAction(sender)
    }

    /// The project-wide scratchpad window (see `ProjectNotesView`). Created
    /// lazily the first time the user shows it, then kept alive across hide/show
    /// so its editor state and scroll position persist — `isReleasedWhenClosed`
    /// is left off so closing/toggling only orders it out rather than freeing it.
    private var projectNotesWindow: NSWindow?

    /// The single root `Project` in this document's store, or nil before it
    /// exists. `fetch` returns `[Project]`, so `.first` is `Project?`.
    private func rootProject() -> Project? {
        try? managedObjectContext?.fetch(Project.fetchRequest()).first
    }

    /// Show the notes window (creating it on first use) or hide it if it's
    /// already the front-facing window. Wired to the Window menu through the
    /// responder chain, like the print/export actions below.
    @objc func toggleProjectNotes(_ sender: Any?) {
        if let window = projectNotesWindow, window.isVisible {
            window.orderOut(nil)
            return
        }
        showProjectNotesWindow()
    }

    private func showProjectNotesWindow() {
        if projectNotesWindow == nil {
            guard let context = managedObjectContext, let project = rootProject() else {
                NSSound.beep()
                return
            }

            let rootView = ProjectNotesView(project: project)
                .environment(\.managedObjectContext, context)
            let hosting = NSHostingController(rootView: rootView)
            // A plain NSWindow that becomes key also becomes the app's *main*
            // window. This window has no NSWindowController, so the document
            // isn't reachable through its responder chain — while it was
            // frontmost, document-targeted menu commands (Hide Project Notes,
            // Save, Print…) would grey out. Refusing "main" keeps the project
            // window as main, so AppKit still resolves those against the
            // document; this window can still be key and take typing.
            let window = ProjectNotesWindow(contentViewController: hosting)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 480, height: 600))
            window.minSize = NSSize(width: 320, height: 240)
            projectNotesWindow = window
        }
        // Refresh each time so the title isn't stale if the project was
        // renamed after the window was first created.
        projectNotesWindow?.title = "Project Notes — \(bookTitle())"
        projectNotesWindow?.makeKeyAndOrderFront(nil)
    }

    /// Keep the menu item's title in sync with the window's state. NSDocument
    /// routes menu validation for its own actions through here (it implements
    /// `NSUserInterfaceValidations`); we override to relabel our item and defer
    /// to `super` for every other document action (Save, Print, etc.).
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleProjectNotes(_:)) {
            if let menuItem = item as? NSMenuItem {
                let showing = projectNotesWindow?.isVisible ?? false
                menuItem.title = showing ? "Hide Project Notes" : "Show Project Notes"
            }
            return true
        }
        if item.action == #selector(insertSidebarBox(_:)) {
            (item as? NSMenuItem)?.title = isPictureBook ? "Insert Text Box" : "Insert Sidebar"
            guard let stack = chapterEditorPage?.pageStack else { return false }
            return stack.isPictureBookCanvas && stack.isContentEditable
        }
        if item.action == #selector(newChapter(_:)) {
            (item as? NSMenuItem)?.title = isPictureBook ? "Insert Page Break" : "New Chapter"
            return true
        }
        if item.action == #selector(printChapter(_:)) {
            (item as? NSMenuItem)?.title = isPictureBook ? "Print Page…" : "Print Chapter…"
            return currentChapterID != nil
        }
        if item.action == #selector(importWordChapters(_:)) || item.action == #selector(exportWordChapters(_:))
            || item.action == #selector(exportPlainTextChapters(_:)) {
            return !isPictureBook
        }
        if item.action == #selector(performTextFinderAction(_:)) {
            return chapterEditorPage?.validateUserInterfaceItem(item) ?? false
        }
        return super.validateUserInterfaceItem(item)
    }

    /// The notes window is a satellite of the project window, so it must never
    /// outlive the document. `close()` fires when the document closes for any
    /// reason (window close, quit), so tear the notes window down here.
    override func close() {
        journalAccess?.invalidate()
        journalAccess = nil
        // First, and synchronously: AppKit can lay this window out again after
        // `super.close()` has taken the persistent store away, and anything
        // still reading a fetched Chapter at that point throws inside layout.
        lifecycle.documentIsClosing()
        persistLastEditPosition()
        projectNotesWindow?.close()
        projectNotesWindow = nil
        // Closing is the writer's decision — saved, or "Don't Save" — so the
        // safety copy has done its job. Only a crash skips this.
        recovery?.stop()
        recovery?.discard()
        super.close()
        // After `super.close()`, which takes the store off the scratch file.
        if let scratch = recoveryScratchURL {
            recoveryScratchURL = nil
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    /// Remember the current chapter + caret so reopening this file jumps back
    /// here. Only saved documents have a `fileURL` to key on; an untitled,
    /// never-saved document has nothing to store against (and will just open at
    /// its first chapter next time).
    private func persistLastEditPosition() {
        guard let url = fileURL,
              let id = currentChapterID,
              let chapter = try? managedObjectContext?.existingObject(with: id) as? Chapter,
              let chapterID = chapter.id
        else { return }
        LastEditPositionStore.save(
            LastEditPosition(chapterID: chapterID, caret: currentCaretLocation),
            for: url
        )
    }

    // MARK: - Printing

    /// The chapter currently shown in the editor, reported by the SwiftUI view.
    /// Used by "Print Chapter…" and by the reopen-where-you-left-off save.
    private var currentChapterID: NSManagedObjectID?

    /// The caret's character offset in the current chapter's body, reported by
    /// the editor. Persisted on close so reopening restores the cursor.
    private var currentCaretLocation: Int = 0

    private func orderedChapters() -> [Chapter] {
        guard let context = managedObjectContext else { return [] }
        let request = Chapter.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Chapter.sortIndex, ascending: true)]
        return (try? context.fetch(request)) ?? []
    }

    private var storedProject: Project? {
        try? managedObjectContext?.fetch(Project.fetchRequest()).first
    }

    private var isPictureBook: Bool { storedProject?.kind == .pictureBook }
    private var pageNumberPosition: PageNumberPosition { storedProject?.pageNumberPosition ?? .bottomCenter }

    /// The book title for running heads and the title page: the project's title
    /// if the user set one, otherwise the document's file name.
    private func bookTitle() -> String {
        ProjectMetadata.effectiveTitle(
            stored: storedProject?.title,
            documentName: displayName
        )
    }

    /// The subtitle for the title page, or "" when the user hasn't set one (in
    /// which case the title page simply omits it).
    private func subtitle() -> String {
        ProjectMetadata.effectiveSubtitle(stored: storedProject?.subtitle)
    }

    /// The author for the title page: the project's author if set, otherwise the
    /// macOS account name.
    private func author() -> String {
        ProjectMetadata.effectiveAuthor(stored: storedProject?.author)
    }

    /// Chapters to print for the whole project, in order, with empty chapters
    /// skipped so they don't produce blank pages. Falls back to a single
    /// placeholder page if there is nothing to print at all.
    private func printableProjectChapters() throws -> [PrintableChapter] {
        let all = orderedChapters().map { PrintableChapter(title: $0.title, bodyData: $0.bodyData) }
        let chapters = isPictureBook ? all : all.filter(\.hasContent)
        try PrintableChapter.validateReadable(chapters)
        return chapters.isEmpty
            ? [PrintableChapter(title: displayName, bodyData: nil)]
            : chapters
    }

    /// AppKit's standard Print command enters through this method. Without
    /// this override NSDocument reports that the application does not support
    /// printing, even if the document has other custom print actions.
    override func printOperation(
        withSettings printSettings: [NSPrintInfo.AttributeKey: Any]
    ) throws -> NSPrintOperation {
        let info = printInfo.copy() as! NSPrintInfo
        info.dictionary().addEntries(from: printSettings)

        let chapters = try printableProjectChapters()
        if isPictureBook {
            return try ManuscriptPrinter.pictureBookPrintOperation(
                pages: chapters, jobTitle: displayName, printInfo: info, pageNumberPosition: pageNumberPosition
            )
        }
        return ManuscriptPrinter.printOperation(
            chapters: chapters,
            jobTitle: displayName,
            bookTitle: bookTitle(),
            subtitle: subtitle(),
            author: author(),
            includeTitlePage: true,
            pageNumberPosition: pageNumberPosition,
            printInfo: info
        )
    }

    @objc func printProject(_ sender: Any?) {
        do {
            try runPrint(
                chapters: printableProjectChapters(),
                jobTitle: displayName,
                includeTitlePage: true
            )
        } catch {
            presentError(error)
        }
    }

    @objc func printChapter(_ sender: Any?) {
        guard let context = managedObjectContext,
              let id = currentChapterID,
              let chapter = try? context.existingObject(with: id) as? Chapter else {
            NSSound.beep()
            return
        }
        do {
            try runPrint(
                chapters: [PrintableChapter(title: chapter.title, bodyData: chapter.bodyData)],
                jobTitle: isPictureBook ? displayName : chapter.title ?? displayName,
                firstPageNumber: (orderedChapters().firstIndex(of: chapter) ?? 0) + 1
            )
        } catch {
            presentError(error)
        }
    }

    // MARK: - Undo notices

    /// Says, in a sheet on the project window, that an undo left some chapters
    /// alone. Deferred a turn because it is called from inside the undo; with
    /// no window (a document being driven without UI) there is nobody to tell.
    func present(_ notice: RichTextUndoNotice) {
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.windowControllers.first?.window else { return }
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = notice.message
            alert.informativeText = notice.explanation
            alert.beginSheetModal(for: window)
        }
    }

    // MARK: - Plain text export

    @objc func exportProjectAsPlainText(_ sender: Any?) {
        // A picture book's pages have no titles; head each with its number,
        // as the page list and Find do, rather than "Untitled Chapter".
        let isPictureBook = isPictureBook
        let chapters = orderedChapters().enumerated().map { index, chapter in
            PrintableChapter(
                title: isPictureBook ? "Page \(index + 1)" : chapter.title,
                bodyData: chapter.bodyData
            )
        }
        let text: String
        do {
            text = try PlainTextExporter.plainText(for: chapters)
        } catch {
            presentError(error)
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSSound.beep()
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue =
            (displayName as NSString).deletingPathExtension.isEmpty
            ? "Untitled"
            : (displayName as NSString).deletingPathExtension

        let write: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                self?.presentError(error)
            }
        }

        if let window = windowControllers.first?.window {
            panel.beginSheetModal(for: window, completionHandler: write)
        } else {
            write(panel.runModal())
        }
    }

    /// One `.txt` file per chapter, into a folder the author picks.
    @MainActor @objc func exportPlainTextChapters(_ sender: Any?) {
        exportChapterFiles(
            message: "Choose a folder for the plain text chapter files.",
            kind: "plain text",
            export: PlainTextExporter.exportChapters
        )
    }

    // MARK: - Word export

    @MainActor @objc func exportWordChapters(_ sender: Any?) {
        exportChapterFiles(
            message: "Choose a folder for the Word chapter documents.",
            kind: "Word",
            export: WordDocumentExporter.exportChapters
        )
    }

    /// Shared by the two per-chapter exports: check every chapter is readable,
    /// ask for a folder, write one file per chapter with content, say how many.
    @MainActor
    private func exportChapterFiles(
        message: String,
        kind: String,
        export: @escaping @MainActor ([PrintableChapter], URL) throws -> [URL]
    ) {
        let chapters = orderedChapters().map {
            PrintableChapter(title: $0.title, bodyData: $0.bodyData)
        }
        do {
            try PrintableChapter.validateReadable(chapters)
        } catch {
            presentError(error)
            return
        }
        guard chapters.contains(where: \.hasContent) else {
            NSSound.beep()
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export"
        panel.message = message

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            do {
                let urls = try export(chapters, folder)
                self?.presentChapterExportSummary(count: urls.count, kind: kind, folder: folder)
            } catch {
                self?.presentError(error)
            }
        }

        if let window = windowControllers.first?.window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    private func presentChapterExportSummary(count: Int, kind: String, folder: URL) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = count == 1
            ? "Exported 1 \(kind) chapter."
            : "Exported \(count) \(kind) chapters."
        alert.informativeText = folder.path
        if let window = windowControllers.first?.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    // MARK: - Word import

    /// Opens a multi-select panel for `.docx` files and imports each one as a
    /// new chapter, appended in the order chosen. Failures are per file and
    /// non-fatal — a corrupt or unreadable file is skipped and reported in a
    /// single summary alert once every file has been tried.
    @objc func importWordChapters(_ sender: Any?) {
        guard let context = managedObjectContext else {
            NSSound.beep()
            return
        }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "docx")].compactMap { $0 }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "Choose one or more Word documents to import as chapters."

        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.importWordDocuments(panel.urls, into: context)
        }

        if let window = windowControllers.first?.window {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    private func importWordDocuments(_ urls: [URL], into context: NSManagedObjectContext) {
        guard !urls.isEmpty,
              let project = try? context.fetch(Project.fetchRequest()).first
        else {
            NSSound.beep()
            return
        }

        let maximumImageWidth = PagedEditorLayout.letter.contentWidth
        var nextSortIndex = (project.orderedChapters.last?.sortIndex ?? -1) + 1
        var importedCount = 0
        var failures: [(name: String, message: String)] = []

        for url in urls {
            do {
                let body = try WordDocumentImporter.importChapterBody(
                    from: url, maximumImageWidth: maximumImageWidth
                )
                let styledBody = ProjectFontStyler.restyled(body, familyName: project.bodyFontFamily)
                let chapter = Chapter(context: context)
                chapter.id = UUID()
                chapter.title = url.deletingPathExtension().lastPathComponent
                chapter.createdAt = Date()
                chapter.sortIndex = nextSortIndex
                chapter.project = project
                guard let encoded = RichTextCodec.encode(styledBody) else {
                    context.delete(chapter)
                    throw WordDocumentImporter.ImportError.richTextEncodingFailed
                }
                chapter.bodyData = encoded
                nextSortIndex += 1
                importedCount += 1
            } catch {
                failures.append((url.lastPathComponent, error.localizedDescription))
            }
        }

        presentImportSummary(importedCount: importedCount, totalCount: urls.count, failures: failures)
    }

    private func presentImportSummary(
        importedCount: Int,
        totalCount: Int,
        failures: [(name: String, message: String)]
    ) {
        let alert = NSAlert()
        if failures.isEmpty {
            alert.messageText = importedCount == 1 ? "Imported 1 chapter." : "Imported \(importedCount) chapters."
            alert.alertStyle = .informational
        } else {
            alert.messageText = "Imported \(importedCount) of \(totalCount) chapter\(totalCount == 1 ? "" : "s")."
            alert.informativeText = failures.map { "\($0.name): \($0.message)" }.joined(separator: "\n")
            alert.alertStyle = .warning
        }

        if let window = windowControllers.first?.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func runPrint(
        chapters: [PrintableChapter],
        jobTitle: String,
        includeTitlePage: Bool = false,
        firstPageNumber: Int = 1
    ) throws {
        let operation: NSPrintOperation
        if isPictureBook {
            operation = try ManuscriptPrinter.pictureBookPrintOperation(
                pages: chapters, jobTitle: jobTitle, printInfo: printInfo,
                firstPageNumber: firstPageNumber, pageNumberPosition: pageNumberPosition
            )
        } else {
            try PrintableChapter.validateReadable(chapters)
            operation = ManuscriptPrinter.printOperation(
                chapters: chapters,
                jobTitle: jobTitle,
                bookTitle: bookTitle(),
                subtitle: subtitle(),
                author: author(),
                includeTitlePage: includeTitlePage,
                pageNumberPosition: pageNumberPosition,
                printInfo: printInfo
            )
        }
        if let window = windowControllers.first?.window {
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        } else {
            operation.run()
        }
    }
}
