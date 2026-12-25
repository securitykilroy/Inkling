//
//  ImageInspectorView.swift
//  Inkling
//
//  Nonmodal controls for the selected manuscript image.
//

import SwiftUI

struct ImageInspectorView: View {
    @State private var caption: String
    @State private var followsText: Bool
    @State private var rotation: Double
    @State private var imageWidth: Double
    let allowsTextFlow: Bool
    let allowsRotation: Bool
    let onApply: (String, Bool, Double, Double) -> Void
    let onRemoveCaption: () -> Void

    init(
        caption: String?,
        followsText: Bool,
        allowsTextFlow: Bool = true,
        rotationDegrees: Double? = nil,
        widthInches: Double = 0,
        onApply: @escaping (String, Bool, Double, Double) -> Void,
        onRemoveCaption: @escaping () -> Void
    ) {
        _caption = State(initialValue: caption ?? "")
        _followsText = State(initialValue: followsText)
        _rotation = State(initialValue: rotationDegrees ?? 0)
        _imageWidth = State(initialValue: widthInches)
        allowsRotation = rotationDegrees != nil
        self.allowsTextFlow = allowsTextFlow
        self.onApply = onApply
        self.onRemoveCaption = onRemoveCaption
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Image Settings")
                .font(.headline)

            Text("Caption")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $caption)
                .font(.body)
                .frame(minHeight: 76)
                .accessibilityLabel("Image caption")
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(.separator, lineWidth: 1)
                }

            if allowsTextFlow {
                Toggle("Follow text as the document changes", isOn: $followsText)
                    .accessibilityHint("Turn off to lock the image to its current page")
            }

            if allowsRotation {
                HStack {
                    Text("Image Width (in)")
                    TextField("Image Width (in)", value: $imageWidth, format: .number.precision(.fractionLength(0...2)))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .tooltip("Sets the width before rotation and keeps the image proportions.")
                }
                HStack {
                    TextField("Rotation (°)", value: $rotation, format: .number)
                        .textFieldStyle(.roundedBorder)
                    Button("−90°") { rotation = ImageRotation.normalized(rotation - 90) }
                        .accessibilityLabel("Rotate 90 degrees counterclockwise")
                    Button("+90°") { rotation = ImageRotation.normalized(rotation + 90) }
                        .accessibilityLabel("Rotate 90 degrees clockwise")
                }
            }

            HStack {
                Button("Remove Caption") {
                    caption = ""
                    onRemoveCaption()
                }
                .disabled(ImageCaption.normalized(caption) == nil)

                Spacer()

                Button("Apply") {
                    onApply(caption, followsText, rotation, imageWidth)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}
