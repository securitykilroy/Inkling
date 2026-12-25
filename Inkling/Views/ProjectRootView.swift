//
//  ProjectRootView.swift
//  Inkling
//
//  Root of a project window: a NavigationSplitView with the chapter sidebar on
//  the left and the selected chapter's detail on the right. Selection lives
//  here and is shared with the sidebar, so clicking a chapter navigates the
//  detail pane in-place within this single window.
//

import SwiftUI
import CoreData

struct ProjectRootView: View {
    @StateObject private var viewModel: ProjectViewModel
    @StateObject private var statistics: StatisticsViewModel
    @StateObject private var navigator = OutlineNavigator()
    @State private var selection: Chapter?
    @State private var didApplyInitialSelection = false

    private let onSelectionChange: (NSManagedObjectID?) -> Void
    private let onCaretChange: (Int) -> Void
    private let documentName: String
    /// Where the user last was in this document, if known. Used once, on first
    /// appear, to reopen at the same chapter and caret.
    private let initialPosition: LastEditPosition?

    /// Set the moment the document starts closing. Everything below reads
    /// Core Data objects that stop being safe to touch at that point, so the
    /// whole tree is dropped rather than guarded field by field.
    @EnvironmentObject private var lifecycle: DocumentLifecycle
    @EnvironmentObject private var commands: ProjectCommands

    init(context: NSManagedObjectContext,
         documentName: String = "",
         initialPosition: LastEditPosition? = nil,
         onSelectionChange: @escaping (NSManagedObjectID?) -> Void = { _ in },
         onCaretChange: @escaping (Int) -> Void = { _ in }) {
        _viewModel = StateObject(wrappedValue: ProjectViewModel(context: context))
        _statistics = StateObject(wrappedValue: StatisticsViewModel(context: context))
        self.documentName = documentName
        self.initialPosition = initialPosition
        self.onSelectionChange = onSelectionChange
        self.onCaretChange = onCaretChange
    }

    var body: some View {
        // A closed document's window can still be laid out once more — see
        // `DocumentLifecycle`. An empty view has nothing left to fault.
        if lifecycle.isClosing {
            Color.clear
        } else {
            projectView
        }
    }

    private var projectView: some View {
        NavigationSplitView {
            ChapterSidebar(viewModel: viewModel, statistics: statistics, navigator: navigator, selection: $selection, documentName: documentName)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let chapter = selection {
                ChapterDetailView(chapter: chapter, project: viewModel.project, statistics: statistics, navigator: navigator, onCaretChange: onCaretChange)
            } else {
                ContentUnavailableView(
                    viewModel.project.kind == .pictureBook ? "No Page Selected" : "No Chapter Selected",
                    systemImage: "sidebar.left",
                    description: Text(viewModel.project.kind == .pictureBook
                        ? "Select a page from the sidebar, or add one."
                        : "Select a chapter from the sidebar, or add one.")
                )
            }
        }
        // Find & Replace in Project is an inspector beside the editor, not a
        // sheet: as a sheet it dimmed and blocked the editor, so a match it
        // jumped to couldn't be seen or edited until the sheet was closed.
        .inspector(isPresented: $commands.findReplacePresented) {
            ProjectFindReplaceView(
                navigator: navigator,
                statistics: statistics,
                selection: $selection,
                isPresented: $commands.findReplacePresented
            )
            .inspectorColumnWidth(min: 300, ideal: 360, max: 520)
        }
        .onChange(of: selection) { onSelectionChange(selection?.objectID) }
        .onReceive(NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange, object: viewModel.context
        )) { note in dropSelectionIfRemoved(by: note) }
        .onAppear(perform: applyInitialSelection)
        .onDrop(of: InklingDocumentDrop.acceptedTypes, isTargeted: nil) { providers in
            InklingDocumentDrop.openFirstInklingDocument(from: providers)
        }
    }

    /// A chapter can leave the project without going through the sidebar's
    /// Delete: undoing New Chapter, or redoing a deletion. Its editor must not
    /// stay on screen, accepting text for a chapter that no longer exists.
    private func dropSelectionIfRemoved(by note: Notification) {
        guard let chapter = selection else { return }
        let deleted = note.userInfo?[NSDeletedObjectsKey] as? Set<NSManagedObject> ?? []
        if deleted.contains(chapter) || chapter.isDeleted || chapter.managedObjectContext == nil {
            selection = nil
        }
    }

    /// On first appear, reopen the document where the user last was: select the
    /// saved chapter and ask the navigator to place the caret there once its
    /// editor is laid out. With no saved position (a never-opened file, or the
    /// saved chapter was since deleted), fall back to the first chapter.
    private func applyInitialSelection() {
        guard !didApplyInitialSelection else { return }
        didApplyInitialSelection = true

        let chapters = viewModel.project.orderedChapters
        if let position = initialPosition,
           let chapter = chapters.first(where: { $0.id == position.chapterID }) {
            selection = chapter
            navigator.target = OutlineJumpTarget(
                chapterID: position.chapterID,
                range: NSRange(location: position.caret, length: 0)
            )
        } else {
            selection = chapters.first
        }
    }
}
