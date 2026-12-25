//
//  FormatToolbar.swift
//  Inkling
//
//  Formatting controls for the rich-text editor: paragraph style (heading
//  levels), bold, italic, and bullet list. Each control forwards to the
//  RichTextController, which applies it to the underlying NSTextView.
//

import AppKit
import SwiftUI

struct FormatToolbar: View {
    @ObservedObject var controller: RichTextController
    var isPictureBook = false

    var body: some View {
        HStack(spacing: 12) {
            if isPictureBook {
                canvasFontControls
            }
            // An inline Picker, not Buttons: a Button's `Label` image is not
            // drawn inside a menu, so the hand-rolled checkmark that used to
            // mark the current style never appeared and the menu gave no clue
            // which style the caret was in. A Picker draws the mark itself.
            Menu {
                Picker("Style", selection: styleSelection) {
                    ForEach(TextStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Label("Style", systemImage: "textformat")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Divider().frame(height: 16)

            Button { controller.toggleBold() } label: {
                Image(systemName: "bold")
            }
            .tooltip("Bold (⌘B)")
            .accessibilityLabel("Bold")

            Button { controller.toggleItalic() } label: {
                Image(systemName: "italic")
            }
            .tooltip("Italic (⌘I)")
            .accessibilityLabel("Italic")

            Button { controller.toggleBulletList() } label: {
                Image(systemName: "list.bullet")
            }
            .tooltip("Bullet List")
            .accessibilityLabel("Bullet List")

            Divider().frame(height: 16)

            if !isPictureBook {
                Menu {
                    // Same reason as the Style menu above: only a Picker marks the
                    // current choice. The selection is optional because the caret
                    // is usually not in a callout at all.
                    Picker("Callout", selection: calloutSelection) {
                        ForEach(CalloutKind.allCases) { kind in
                            Label(kind.menuLabel, systemImage: kind.symbolName)
                                .tag(CalloutKind?.some(kind))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Divider()
                    Button("Remove Callout") { controller.removeCallout() }
                        .disabled(controller.currentCallout == nil)
                } label: {
                    Label("Callout", systemImage: "text.bubble")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .tooltip("Wrap the selected paragraphs in a Note or Warning callout box")

                Button { controller.insertSidebar() } label: {
                    Image(systemName: "sidebar.squares.right")
                }
                .tooltip("Insert a floating Sidebar the text wraps around")
                .accessibilityLabel("Insert Sidebar")

                Divider().frame(height: 16)

                Button { controller.chooseImage() } label: {
                    Image(systemName: "photo.badge.plus")
                }
                .tooltip("Insert Image")
                .accessibilityLabel("Insert Image")
            }
        }
        .buttonStyle(.borderless)
        .labelStyle(.titleAndIcon)
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
            guard isPictureBook, let box = note.object as? SidebarTextView, box.isCanvasTextBox else { return }
            controller.refreshCanvasFormatting()
        }
    }

    private var canvasFontControls: some View {
        HStack(spacing: 6) {
            Menu {
                Button("System Default") { controller.setCanvasFontFamily(nil) }
                Divider()
                ForEach(Self.fontFamilies, id: \.self) { family in
                    Button(family) { controller.setCanvasFontFamily(family) }
                }
            } label: {
                Text(canvasFontLabel)
                    .lineLimit(1)
                    .frame(maxWidth: 110)
            }
            .accessibilityLabel("Font Family")

            TextField("Size", value: Binding<Double>(
                get: { Double(controller.currentCanvasFont?.pointSize ?? 12) },
                set: { controller.setCanvasFontSize($0) }
            ), format: .number.precision(.fractionLength(0...2)))
            .textFieldStyle(.roundedBorder)
            .frame(width: 49)
            .accessibilityLabel("Font Size in Points")
            .tooltip("Font size in points (1–512)")

            Text("pt")
                .foregroundStyle(.secondary)

            ColorPicker("Text Color", selection: Binding(
                get: { Color(nsColor: controller.currentCanvasColor) },
                set: { controller.setCanvasTextColor(NSColor($0)) }
            ), supportsOpacity: false)
            .labelsHidden()
            .accessibilityLabel("Text Color")
            .tooltip("Text Color")
        }
        .disabled(controller.currentCanvasFont == nil)
    }

    private var canvasFontLabel: String {
        guard let font = controller.currentCanvasFont else { return "Font" }
        guard let family = font.familyName, Self.fontFamilies.contains(family) else { return "System Default" }
        return family
    }

    private static let fontFamilies = NSFontManager.shared.availableFontFamilies
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

    /// Reads the style at the caret and applies the one the user picks.
    /// Picking the style that's already current is a no-op — SwiftUI only
    /// writes through a Picker's binding when the selection actually changes.
    private var styleSelection: Binding<TextStyle> {
        Binding(
            get: { controller.currentStyle },
            set: { controller.applyStyle($0) }
        )
    }

    /// Optional because the caret is usually not inside a callout, in which
    /// case no row is marked. Clearing goes through Remove Callout, so a nil
    /// write never reaches here.
    private var calloutSelection: Binding<CalloutKind?> {
        Binding(
            get: { controller.currentCallout },
            set: { if let kind = $0 { controller.applyCallout(kind) } }
        )
    }
}
