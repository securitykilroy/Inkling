//
//  ProjectViewModel.swift
//  Inkling
//
//  Owns the document-level state for a single project window: the root
//  Project object and the operations that mutate the chapter list. The
//  view layer talks to this; this talks to Core Data. Inserting/deleting
//  objects dirties the managed object context, which NSPersistentDocument
//  observes to drive autosave — so we never call context.save() directly.
//

import Combine
import CoreData
import SwiftUI

@MainActor
final class ProjectViewModel: ObservableObject {

    let context: NSManagedObjectContext
    @Published private(set) var project: Project

    init(context: NSManagedObjectContext, newProjectKind: ProjectKind = .manuscript) {
        self.context = context
        self.project = Self.fetchOrCreateProject(in: context, kind: newProjectKind)
    }

    /// There is exactly one Project per store. Fetch it, or create it on a
    /// brand-new document (which marks the document dirty so it autosaves).
    private static func fetchOrCreateProject(in context: NSManagedObjectContext, kind: ProjectKind) -> Project {
        let request = Project.fetchRequest()
        request.fetchLimit = 1
        if let existing = try? context.fetch(request).first {
            return existing
        }
        // Seed the root Project without registering undo, so a freshly created
        // (and otherwise untouched) document is not treated as having unsaved
        // changes. Document dirtiness is tracked via the undo manager, so an
        // unregistered insert won't nag the user to save on quit. The Project
        // is still persisted once the user makes a real, undoable edit.
        let undoManager = context.undoManager
        undoManager?.disableUndoRegistration()
        let project = Project(context: context)
        project.id = UUID()
        project.title = "Untitled Project"
        project.createdAt = Date()
        if kind == .pictureBook {
            project.kind = kind
            let page = Chapter(context: context)
            page.id = UUID()
            page.title = ""
            page.createdAt = Date()
            page.project = project
        }
        context.processPendingChanges()
        undoManager?.enableUndoRegistration()
        return project
    }

    /// Appends a new chapter at the end of the list.
    @discardableResult
    func addChapter(title: String = "Untitled Chapter") -> Chapter {
        let chapter = Chapter(context: context)
        chapter.id = UUID()
        chapter.title = title
        chapter.createdAt = Date()
        chapter.sortIndex = (project.orderedChapters.last?.sortIndex ?? -1) + 1
        chapter.project = project
        objectWillChange.send()
        return chapter
    }

    func insertPage(after current: Chapter?) -> Chapter {
        let pages = project.orderedChapters
        let nextIndex = current.flatMap { pages.firstIndex(of: $0) }.map { $0 + 1 } ?? pages.count
        let page = addChapter(title: "")
        var reordered = pages
        reordered.insert(page, at: nextIndex)
        for (index, entry) in reordered.enumerated() where entry.sortIndex != Int64(index) {
            entry.sortIndex = Int64(index)
        }
        context.processPendingChanges()
        context.undoManager?.setActionName("Insert Page Break")
        return page
    }

    /// Deletes a single chapter.
    func deleteChapter(_ chapter: Chapter) {
        context.delete(chapter)
        objectWillChange.send()
    }

    /// Deletes several chapters at once.
    func deleteChapters(_ chapters: [Chapter]) {
        chapters.forEach { context.delete($0) }
        let unit = project.kind == .pictureBook ? "Page" : "Chapter"
        context.undoManager?.setActionName("Delete " + unit + (chapters.count == 1 ? "" : "s"))
        objectWillChange.send()
    }

    /// Whether deleting `chapters` should be confirmed first: any of them has
    /// text, an image or a sidebar in its body, or text in its notes. An empty
    /// chapter — a stray New Chapter — goes without asking.
    nonisolated static func needsDeleteConfirmation(_ chapters: [(bodyData: Data?, notesData: Data?)]) -> Bool {
        chapters.contains { hasContent($0.bodyData) || hasContent($0.notesData) }
    }

    nonisolated private static func hasContent(_ data: Data?) -> Bool {
        guard let data, !data.isEmpty else { return false }
        // Unreadable data is still the author's: treat it as content.
        guard let text = RichTextCodec.decode(data) else { return true }
        // An attachment (image or sidebar) is U+FFFC, which isn't whitespace.
        return text.string.contains { !$0.isWhitespace }
    }

    /// Reorders chapters by reassigning `sortIndex` to match the new order.
    /// `ordered` is the chapter list as currently displayed (sorted by
    /// sortIndex); `source`/`destination` come from SwiftUI's `.onMove`.
    func moveChapters(_ ordered: [Chapter], from source: IndexSet, to destination: Int) {
        var reordered = ordered
        reordered.move(fromOffsets: source, toOffset: destination)
        for (index, chapter) in reordered.enumerated() {
            chapter.sortIndex = Int64(index)
        }
        objectWillChange.send()
    }
}
