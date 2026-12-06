//
//  NativeTextView+UndoGuard.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 09.11.26.
//
//  ⌘Z and ⇧⌘Z. NSTextView leaves undo: and redo: to NSWindow, which asks the
//  first responder's undo manager; taking them here lets the coordinator check
//  the stack against the text first (`validateUndoBaseline`), and sends them to
//  the embedder's undo manager when it gave one (E-4).
//

import AppKit

extension NativeTextView {
    @objc func undo(_ sender: Any?) {
        (delegate as? NativeTextViewCoordinator)?.validateUndoBaseline(self)
        menuUndoManager?.undo()
    }

    @objc func redo(_ sender: Any?) {
        (delegate as? NativeTextViewCoordinator)?.validateUndoBaseline(self)
        menuUndoManager?.redo()
    }

    /// The menu items as NSWindow validates them: AppKit's localized titles
    /// ("Undo Typing"), enabled when there is something to undo. Nil for any
    /// other item.
    func validateUndoItem(_ item: any NSValidatedUserInterfaceItem) -> Bool? {
        switch item.action {
        case #selector(undo(_:)):
            guard let menuUndoManager else { return false }
            (item as? NSMenuItem)?.title = menuUndoManager.undoMenuItemTitle
            return menuUndoManager.canUndo
        case #selector(redo(_:)):
            guard let menuUndoManager else { return false }
            (item as? NSMenuItem)?.title = menuUndoManager.redoMenuItemTitle
            return menuUndoManager.canRedo
        default:
            return nil
        }
    }

    /// What ⌘Z, ⇧⌘Z and the Edit menu act on: the embedder's undo manager (E-4),
    /// or the text view's own. Not by overriding `undoManager`: with the
    /// embedder's, `allowsUndo` is off, which makes AppKit's answer nil, and that
    /// nil is what keeps AppKit from registering typing in it.
    var menuUndoManager: UndoManager? {
        (delegate as? NativeTextViewCoordinator)?.embedderUndoManager ?? undoManager
    }
}
