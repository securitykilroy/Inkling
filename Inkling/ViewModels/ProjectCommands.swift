//
//  ProjectCommands.swift
//  Inkling
//
//  Bridges AppKit menu commands into a project window's SwiftUI layer. Menu
//  items use nil targets and route through the responder chain to the active
//  `InklingDocument`; for commands that drive SwiftUI-owned UI (the Project
//  Settings sheet) or that need view-model/selection state the document can't
//  reach directly (New Chapter), the document pokes this object and the SwiftUI
//  views observe it. The document owns one instance per window and injects it
//  into the root view's environment.
//
//  This is the seam that lets SwiftUI-driven features also appear as first-class
//  menu items, instead of being reachable only through in-view controls.
//

import SwiftUI
import CoreData
import Combine

@MainActor
final class ProjectCommands: ObservableObject {
    /// Drives the Project Settings sheet. The sidebar's gear button and the
    /// Settings… menu item both raise this, so there is a single presentation.
    @Published var settingsPresented = false

    /// Drives the project-wide Find & Replace panel. The sidebar's magnifier
    /// button and the Find & Replace in Project… menu item both raise this.
    @Published var findReplacePresented = false

    /// Bumped by every Find & Replace request, so a request while the panel
    /// is already open still moves the keyboard to its Find field.
    @Published var findFocusRequests = 0

    /// Bumped by the New Chapter command. A counter rather than a flag so each
    /// invocation registers as a change — even two in a row — letting the
    /// observing view insert and select a chapter once per command.
    @Published var newChapterRequests = 0

    /// The chapter just added by New Chapter, whose title field should take
    /// the keyboard (placeholder title selected) as soon as it shows. Cleared
    /// once it has.
    @Published var chapterAwaitingTitle: NSManagedObjectID?

    func presentSettings() { settingsPresented = true }

    func presentFindReplace() {
        findReplacePresented = true
        findFocusRequests += 1
    }

    func requestNewChapter() { newChapterRequests += 1 }
}
