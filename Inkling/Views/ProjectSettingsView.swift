//
//  ProjectSettingsView.swift
//  Inkling
//
//  A sheet for editing project-level metadata (book title and author). Values
//  bind straight to the root Project managed object, so edits dirty the
//  document and flow through undo/autosave like any other change. Empty fields
//  fall back to derived defaults (the document name and the macOS account
//  name), shown here as placeholders.
//

import SwiftUI
import CoreData

struct ProjectSettingsView: View {
    @ObservedObject var project: Project
    @ObservedObject var statistics: StatisticsViewModel
    let documentName: String

    @Environment(\.dismiss) private var dismiss
    @FetchRequest(sortDescriptors: []) private var chapters: FetchedResults<Chapter>
    @FetchRequest(sortDescriptors: []) private var shelfEntries: FetchedResults<ShelfEntry>
    @State private var fontPanelController = FontPanelController()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Project Settings")
                .font(.title3.weight(.semibold))

            Form {
                TextField("Title", text: titleBinding, prompt: Text(derivedTitle))
                TextField("Subtitle", text: subtitleBinding, prompt: Text("Optional"))
                TextField("Author", text: authorBinding, prompt: Text(derivedAuthor))
                Picker("Printed Page Numbers", selection: pageNumberPositionBinding) {
                    ForEach(PageNumberPosition.allCases, id: \.self) { position in
                        Text(position.label).tag(position)
                    }
                }
            }
            .textFieldStyle(.roundedBorder)

            Text(project.kind == .pictureBook
                 ? "Page numbers appear in the bottom margin when you print or save as PDF."
                 : "Title and author appear on the printed title page. Page numbers begin after the title page and also appear when you save as PDF.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack {
                Text("Font")
                Spacer()
                Text(project.bodyFontFamily ?? "System Default")
                    .foregroundStyle(.secondary)
                if project.bodyFontFamily != nil {
                    Button("Use System Default") { applyFont(familyName: nil) }
                }
                Button("Choose Font…") { chooseFont() }
            }

            Text("Applies to the whole project — every chapter's body and notes, and everything on the Shelf, are restyled immediately, keeping their existing sizes and bold/italic formatting.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        // The Font panel is a free-floating window, so it outlives this sheet.
        // Left open it kept pointing at a controller that SwiftUI had already
        // released along with the sheet's state — the panel stayed on screen
        // and silently did nothing when the author picked a font.
        .onDisappear { fontPanelController.end() }
    }

    private func chooseFont() {
        let current = TextStyle.body.font(familyName: project.bodyFontFamily)
        fontPanelController.show(current: current) { newFont in
            applyFont(familyName: newFont.familyName)
        }
    }

    /// Written outside Core Data's undo throughout: an undo that reverted the
    /// family but not the restyled text (or the reverse) would leave the two
    /// disagreeing, and each click in the Font panel used to park a full copy
    /// of every chapter on the undo stack. See `RichTextUndoGuard`.
    private func applyFont(familyName: String?) {
        assignOutsideUndoIfChanged(project, \.bodyFontFamily, familyName)
        let results = ProjectFontStyler.restyledChapters(
            chapters.compactMap { chapter in
                guard let id = chapter.id else { return nil }
                return FontStyledChapter(id: id, bodyData: chapter.bodyData, notesData: chapter.notesData)
            },
            familyName: familyName
        )
        for chapter in chapters {
            guard let id = chapter.id, let updated = results[id] else { continue }
            assignRichTextIfChanged(chapter, \.bodyData, updated.bodyData)
            assignRichTextIfChanged(chapter, \.notesData, updated.notesData)
        }
        statistics.primeMissing(for: Array(chapters))

        for entry in shelfEntries {
            guard let attributed = RichTextCodec.decode(entry.bodyData) else { continue }
            assignRichTextIfChanged(entry, \.bodyData, RichTextCodec.dataForPersistence(
                encoded: RichTextCodec.encode(
                    ProjectFontStyler.restyled(attributed, familyName: familyName)
                ),
                previous: entry.bodyData
            ))
        }

        if let notes = RichTextCodec.decode(project.projectNotesData) {
            assignRichTextIfChanged(project, \.projectNotesData, RichTextCodec.dataForPersistence(
                encoded: RichTextCodec.encode(
                    ProjectFontStyler.restyled(notes, familyName: familyName)
                ),
                previous: project.projectNotesData
            ))
        }
    }

    private var derivedTitle: String {
        ProjectMetadata.effectiveTitle(stored: nil, documentName: documentName)
    }

    private var derivedAuthor: String {
        ProjectMetadata.effectiveAuthor(stored: nil)
    }

    private var titleBinding: Binding<String> {
        Binding(
            get: { project.title ?? "" },
            set: { assignIfChanged(project, \.title, $0) }
        )
    }

    private var subtitleBinding: Binding<String> {
        Binding(
            get: { project.subtitle ?? "" },
            set: { assignIfChanged(project, \.subtitle, $0.isEmpty ? nil : $0) }
        )
    }

    private var pageNumberPositionBinding: Binding<PageNumberPosition> {
        Binding(
            get: { project.pageNumberPosition },
            set: { assignIfChanged(project, \.pageNumberPositionRawValue, $0 == .bottomCenter ? nil : $0.rawValue) }
        )
    }

    private var authorBinding: Binding<String> {
        Binding(
            get: { project.author ?? "" },
            set: { assignIfChanged(project, \.author, $0.isEmpty ? nil : $0) }
        )
    }
}

/// Bridges the shared `NSFontPanel`/`NSFontManager` target-action pattern to a
/// closure, so a SwiftUI button can drive it without adopting the responder
/// chain. `NSFontManager.shared.target` is a single global slot, so it's
/// re-pointed at this controller only while its panel session is active.
@MainActor
final class FontPanelController: NSObject {
    private var currentFont: NSFont = TextStyle.body.font
    private var onChange: ((NSFont) -> Void)?

    func show(current: NSFont, onChange: @escaping (NSFont) -> Void) {
        self.currentFont = current
        self.onChange = onChange
        let panel = NSFontPanel.shared
        panel.setPanelFont(current, isMultiple: false)
        NSFontManager.shared.target = self
        panel.orderFront(nil)
    }

    @objc func changeFont(_ sender: NSFontManager?) {
        guard let sender else { return }
        let newFont = sender.convert(currentFont)
        currentFont = newFont
        onChange?(newFont)
    }

    /// Ends the panel session: close the panel and give up the shared target
    /// slot, but only if it is still ours — another window's session may have
    /// claimed it in the meantime, and stealing it back would break that one.
    func end() {
        onChange = nil
        guard NSFontManager.shared.target === self else { return }
        NSFontManager.shared.target = nil
        NSFontPanel.shared.orderOut(nil)
    }
}
