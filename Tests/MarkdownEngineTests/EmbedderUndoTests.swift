//
//  EmbedderUndoTests.swift
//  MarkdownEngineTests
//
//  E-4: an undo manager the embedder supplies takes the engine's place. The text
//  view registers nothing in it, the engine never clears it, and ⌘Z goes to it.
//

import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("An embedder's undo")
struct EmbedderUndoTests {

    private typealias Editor = MarkdownSourceChangeTests.Editor

    /// Counts what reaches it, and keeps one action of its own so that a clear would show.
    private final class EmbedderUndo: UndoManager {
        var undos = 0
        var redos = 0
        private(set) var registrations = 0

        func keepOne() {
            groupsByEvent = false
            beginUndoGrouping()
            registerUndo(withTarget: self) { _ in }
            endUndoGrouping()
            registrations = 0
        }

        override func registerUndo(withTarget target: Any, selector: Selector, object anObject: Any?) {
            registrations += 1
            super.registerUndo(withTarget: target, selector: selector, object: anObject)
        }

        override func prepare(withInvocationTarget target: Any) -> Any {
            registrations += 1
            return super.prepare(withInvocationTarget: target)
        }

        override func undo() { undos += 1 }
        override func redo() { redos += 1 }
    }

    private func edit(_ location: Int, _ length: Int, _ replacement: String) -> MarkdownSourceEdit {
        MarkdownSourceEdit(range: NSRange(location: location, length: length), replacement: replacement)
    }

    @Test("It is the text view's, typing registers nothing in it, and ⌘Z and ⇧⌘Z go to it")
    func takesThePlace() {
        let editor = Editor("hello")
        let window = editor.neverShownWindow()
        defer { window.contentView = nil }
        let undo = EmbedderUndo()
        editor.coordinator.useUndoManager(undo, for: editor.textView)
        #expect(editor.textView.menuUndoManager === undo)
        #expect(!editor.textView.allowsUndo)

        editor.type(" world", at: 5)
        editor.textView.breakUndoCoalescing()
        #expect(undo.registrations == 0)
        #expect(!undo.canUndo)
        #expect(editor.changes.last?.origin == .editor, "the edit still reaches the embedder")

        editor.textView.undo(nil)
        editor.textView.redo(nil)
        #expect(undo.undos == 1)
        #expect(undo.redos == 1)
        #expect(editor.source == "hello world", "the engine undoes nothing itself")
        editor.expectInStep()
    }

    @Test("Edits from elsewhere leave it as it was, and the engine never clears it")
    func keptAcrossRemoteEdits() {
        let editor = Editor("hello")
        let window = editor.neverShownWindow()
        defer { window.contentView = nil }
        let undo = EmbedderUndo()
        undo.keepOne()
        editor.coordinator.useUndoManager(undo, for: editor.textView)
        #expect(editor.remote([edit(5, 0, " world")]) == .applied)
        editor.coordinator.validateUndoBaseline(editor.textView)
        editor.type("!", at: 11)
        editor.textView.undo(nil)
        #expect(undo.canUndo, "still holding its own action")
        #expect(undo.registrations == 0)
        editor.expectInStep()
    }

    @Test("Switching to it or back clears the engine's own stack, whose ranges the text left behind")
    func switchingClearsOwn() throws {
        let editor = Editor("hello")
        let window = editor.neverShownWindow()
        defer { window.contentView = nil }
        let own = try #require(editor.textView.undoManager)
        editor.type("!", at: 5)
        editor.textView.breakUndoCoalescing()
        #expect(own.canUndo)
        let embedder = EmbedderUndo()
        editor.coordinator.useUndoManager(embedder, for: editor.textView)
        #expect(!own.canUndo)
        // Something in the engine's stack again, from before the switch back.
        own.groupsByEvent = false
        own.beginUndoGrouping()
        own.registerUndo(withTarget: embedder) { _ in }
        own.endUndoGrouping()
        editor.coordinator.useUndoManager(embedder, for: editor.textView)
        #expect(own.canUndo, "the same manager again is no switch")
        editor.coordinator.useUndoManager(nil, for: editor.textView)
        #expect(!own.canUndo)
    }

    @Test("A switch clears only the shown document's stack")
    func switchKeepsOtherDocuments() {
        let editor = Editor("hello")
        let other = UndoManager()
        other.groupsByEvent = false
        other.beginUndoGrouping()
        other.registerUndo(withTarget: other) { _ in }
        other.endUndoGrouping()
        editor.coordinator.undoManagers["B"] = other
        editor.coordinator.useUndoManager(EmbedderUndo(), for: editor.textView)
        #expect(other.canUndo)
    }

    @Test("Without it, the engine's own undo per document is back")
    func givenBack() throws {
        let editor = Editor("hello")
        let window = editor.neverShownWindow()
        defer { window.contentView = nil }
        let own = try #require(editor.textView.undoManager)
        let embedder = EmbedderUndo()
        editor.coordinator.useUndoManager(embedder, for: editor.textView)
        #expect(editor.textView.menuUndoManager === embedder)
        editor.coordinator.useUndoManager(nil, for: editor.textView)
        #expect(editor.textView.menuUndoManager === own)
        #expect(editor.textView.allowsUndo)
        editor.type("!", at: 5)
        editor.textView.breakUndoCoalescing()
        #expect(own.canUndo)
        editor.textView.undo(nil)
        #expect(editor.source == "hello")
        editor.expectInStep()
    }
}
