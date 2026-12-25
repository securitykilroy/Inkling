//
//  ChapterDetailView.swift
//  Inkling
//
//  Detail pane for the selected chapter: an editable title, a formatting
//  toolbar, the rich-text body editor, and an optional side panel alongside
//  it (in a resizable split) that switches between per-chapter Notes and the
//  project-wide Shelf. Both the panel's visibility and which of the two it's
//  showing are shared across windows via @AppStorage.
//

import SwiftUI
import CoreData

/// Which content the resizable side panel shows. Persisted via @AppStorage,
/// so it needs a String raw value.
enum SidePanelMode: String {
    case notes, shelf
}

struct ChapterDetailView: View {
    @ObservedObject var chapter: Chapter
    @ObservedObject var project: Project
    @ObservedObject var statistics: StatisticsViewModel
    @ObservedObject var navigator: OutlineNavigator
    /// Reports the caret's character offset in the body as it moves, so the
    /// document can remember this chapter + caret for reopening.
    var onCaretChange: (Int) -> Void = { _ in }
    @EnvironmentObject private var commands: ProjectCommands
    @StateObject private var controller = RichTextController()
    /// Drives the notes editor only for project search jumps into the notes.
    @StateObject private var notesController = RichTextController()
    @State private var laidOutPageCount = 1
    @AppStorage("showSidePanel") private var showSidePanel = true
    @AppStorage("sidePanelMode") private var sidePanelMode = SidePanelMode.notes
    @AppStorage("typewriterScrolling") private var typewriterScrolling = true

    private var isPictureBook: Bool { project.kind == .pictureBook }

    var body: some View {
        VStack(spacing: 0) {
            if isPictureBook {
                pictureBookTools
            } else {
                chapterTitleField
            }
            HStack(spacing: 12) {
                FormatToolbar(controller: controller, isPictureBook: isPictureBook)
                Spacer()
                Button { typewriterScrolling.toggle() } label: {
                    Image(systemName: "align.vertical.center.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(typewriterScrolling ? Color.accentColor : Color.secondary)
                .tooltip(typewriterScrolling
                    ? "Turn Off Typewriter Scrolling"
                    : "Turn On Typewriter Scrolling — keeps the line you're writing fixed in place as the page scrolls beneath it")
                // A toggle: VoiceOver reads the name and whether it's on.
                .accessibilityLabel("Typewriter Scrolling")
                .accessibilityValue(typewriterScrolling ? "On" : "Off")

                Button { showSidePanel.toggle() } label: {
                    Image(systemName: "sidebar.trailing")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(showSidePanel ? Color.accentColor : Color.secondary)
                .tooltip(showSidePanel ? "Hide Panel" : "Show Panel")
                .accessibilityLabel("Notes and Shelf Panel")
                .accessibilityValue(showSidePanel ? "Shown" : "Hidden")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            Divider()

            HSplitView {
                RichTextEditor(
                    data: bodyBinding,
                    documentID: chapter.objectID,
                    controller: controller,
                    presentation: .paged,
                    pageLayout: isPictureBook ? .pictureBook : .letter,
                    onTextChange: { statistics.update(chapter, text: $0) },
                    onPageCountChange: { laidOutPageCount = $0; statistics.updatePageCount(chapter, pages: $0) },
                    onCaretChange: onCaretChange,
                    fontFamilyName: project.bodyFontFamily,
                    isTypewriterScrollingEnabled: typewriterScrolling
                )
                .frame(minWidth: 360)

                if showSidePanel {
                    VStack(spacing: 0) {
                        Picker("", selection: $sidePanelMode) {
                            Text("Notes").tag(SidePanelMode.notes)
                            Text("Shelf").tag(SidePanelMode.shelf)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .padding(8)

                        Divider()

                        switch sidePanelMode {
                        case .notes:
                            NotesPanel(
                                data: notesBinding, documentID: chapter.objectID,
                                fontFamilyName: project.bodyFontFamily, controller: notesController
                            )
                        case .shelf:
                            ShelfView(project: project)
                        }
                    }
                    .frame(minWidth: 220, idealWidth: 300, maxWidth: 520)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .safeAreaInset(edge: .bottom) {
            let words = statistics.wordCount(for: chapter)
            HStack {
                Spacer()
                if isPictureBook && laidOutPageCount > 1 {
                    Label("Page overflows", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .tooltip("Move or resize content to fit before printing.")
                }
                Text(isPictureBook
                     ? "\(words) words"
                     : "\(words) words · \(laidOutPageCount) \(laidOutPageCount == 1 ? "page" : "pages")")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.bar)
            .tooltip(isPictureBook ? "Page contents must fit the square trim size." : "Pages shown in the editor; every chapter begins on a new page.")
        }
        .onAppear { applyPendingJump() }
        .onChange(of: chapter) { applyPendingJump() }
        .onChange(of: navigator.target) { applyPendingJump() }
        .onChange(of: project.bodyFontFamily, initial: true) { _, newValue in
            controller.fontFamilyName = newValue
        }
    }

    private var pictureBookTools: some View {
        HStack(spacing: 12) {
            Button {
                controller.insertSidebar()
            } label: {
                Label("Insert Text Box", systemImage: "plus")
            }
            .buttonStyle(.bordered)
            .tooltip("Insert Text Box (⇧⌘T)")

            Button {
                controller.chooseImage()
            } label: {
                Label("Insert Image", systemImage: "photo")
            }
            .buttonStyle(.bordered)

            Menu("Arrange") {
                Button("Bring Forward") { controller.moveCanvasLayer(forward: true) }
                Button("Send Backward") { controller.moveCanvasLayer(forward: false) }
            }
            .fixedSize()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    private var chapterTitleField: some View {
        ChapterTitleField(
            text: chapter.title ?? "",
            storedText: { chapter.title ?? "" },
            onEdit: { title, startsNewEdit in
                renameChapter(chapter, to: title, startingUndoStep: startsNewEdit)
            },
            onFinish: { controller.focusText() },
            wantsFocus: commands.chapterAwaitingTitle == chapter.objectID,
            didTakeFocus: { commands.chapterAwaitingTitle = nil }
        )
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    /// If the outline requested a jump into this chapter, scroll to it once the
    /// editor is showing this chapter. Deferred so the text view has loaded.
    private func applyPendingJump() {
        guard let target = navigator.target, target.chapterID == chapter.id else { return }
        if target.place == .notes {
            // The notes editor may not exist yet: show it, then wait for it.
            showSidePanel = true
            sidePanelMode = .notes
            navigator.target = nil
            revealInNotes(target.range, attemptsLeft: 20)
            return
        }
        DispatchQueue.main.async {
            switch target.place {
            case .body, .notes:
                controller.scroll(to: target.range)
            case .sidebar(let anchor, _):
                controller.revealSidebar(anchor: anchor, selecting: target.range)
            case .caption(let anchor):
                controller.revealImage(at: anchor)
            }
            navigator.target = nil
        }
    }

    /// Selects `range` in the notes once the notes editor is showing this
    /// chapter's notes. Polls briefly: the panel is created, then loads, on
    /// later passes than the one that asked for it.
    private func revealInNotes(_ range: NSRange, attemptsLeft: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if let textView = notesController.textView,
               (textView.string as NSString).length >= NSMaxRange(range) {
                notesController.scroll(to: range)
            } else if attemptsLeft > 0 {
                revealInNotes(range, attemptsLeft: attemptsLeft - 1)
            }
        }
    }

    private var bodyBinding: Binding<Data?> {
        Binding(get: { chapter.bodyData }, set: { assignRichTextIfChanged(chapter, \.bodyData, $0) })
    }

    private var notesBinding: Binding<Data?> {
        Binding(get: { chapter.notesData }, set: { assignRichTextIfChanged(chapter, \.notesData, $0) })
    }
}
