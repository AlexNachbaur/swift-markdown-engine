//
//  MarkdownEditorHandle.swift
//  MarkdownEngine
//

import AppKit

/// What ``MarkdownEditorHandle/applyExternalEdits(_:)`` did.
public enum MarkdownExternalEditsResult: Equatable, Sendable {
    /// The edits are in the text.
    case applied
    /// Nothing changed, because no editor is mounted or a composition, a Writing
    /// Tools session, a rebuild or a document switch is under way.
    /// ``MarkdownEditorHandle/onExternalEditsReady`` is called once that is over.
    case deferred
    /// Nothing changed, because the edits don't fit the source text: a range is out
    /// of bounds, or the edits overlap or aren't last first.
    case invalid
}

/// An embedder's reference to a mounted editor.
///
/// Create one, keep it as long as the host view, and pass it to one
/// ``NativeTextViewWrapper``. It refers to the editor only while that is mounted,
/// and to the new one after a remount.
@MainActor
public final class MarkdownEditorHandle {
    private(set) weak var coordinator: NativeTextViewCoordinator?

    /// A handle that refers to no editor yet.
    public init() {}

    /// The editor's text view, or `nil` while no editor is mounted.
    public var textView: NSTextView? { coordinator?.textView }

    /// The source text as of the last ``MarkdownSourceChange``, or `nil` while no
    /// editor is mounted. The `text` binding follows it a moment later.
    public var sourceText: String? { coordinator?.sourceEdits.source }

    /// The source range of a range in the text view. Both are in UTF-16 units and
    /// differ after and inside `[[Name|<id>]]` links, which the text view shows as
    /// `[[Name]]`. `nil` while no editor is mounted, while a composition or Writing
    /// Tools session is unfinished, or if the range is out of bounds.
    public func sourceRange(forDisplayRange range: NSRange) -> NSRange? {
        guard let map = coordinator?.settledWikiLinkMap,
              let length = coordinator?.textView?.textStorage?.length,
              range.location != NSNotFound, range.location >= 0, range.length >= 0,
              range.length <= length, range.location <= length - range.length else { return nil }
        return map.sourceRange(forDisplayRange: range)
    }

    /// The text view's range for a source range; the inverse of
    /// ``sourceRange(forDisplayRange:)``. A position inside a link's hidden
    /// `|<id>` lands at the end of its name.
    public func displayRange(forSourceRange range: NSRange) -> NSRange? {
        guard let map = coordinator?.settledWikiLinkMap,
              let length = coordinator?.sourceEdits.source?.utf16.count,
              range.location != NSNotFound, range.location >= 0, range.length >= 0,
              range.length <= length, range.location <= length - range.length else { return nil }
        return map.displayRange(forSourceRange: range)
    }

    /// Puts edits made elsewhere into the source text, such as another person's,
    /// merged in by the embedder. They are applied as a keystroke is, but with no
    /// undo entry and no smart input, and aren't reported back as a
    /// ``MarkdownSourceChange``. The caret and the selection stay with their text.
    /// While editing with the caret on screen, its line (a selection's first) stays
    /// where it is on screen; otherwise the line at the top does. It works in view
    /// mode too.
    ///
    /// The edits are in the source text as ``sourceText`` holds it, ordered as a
    /// ``MarkdownSourceChange``'s are. If the text the editor ends up with differs
    /// from the edited source text (a link shown under its target's current name is
    /// written under it), the difference is reported as an `editor` change before
    /// this returns, so a mirror stays equal to ``sourceText``.
    @discardableResult
    public func applyExternalEdits(_ edits: [MarkdownSourceEdit]) -> MarkdownExternalEditsResult {
        guard let coordinator else {
            waitsForExternalEdits = true
            return .deferred
        }
        let result = coordinator.applyExternalEdits(edits)
        if result == .deferred { waitsForExternalEdits = true }
        return result
    }

    /// Called once edits that ``applyExternalEdits(_:)`` deferred can be applied.
    /// By then the source text may have changed, so they are to be worked out again.
    public var onExternalEditsReady: (() -> Void)?

    /// ``applyExternalEdits(_:)`` deferred edits, and ``onExternalEditsReady`` is due.
    private var waitsForExternalEdits = false
    private var isReadinessCheckQueued = false

    /// Calls ``onExternalEditsReady`` if edits are waiting and can be applied, after
    /// the current event: whatever kept them out may be ending around the caller.
    func checkExternalEditsReady() {
        guard waitsForExternalEdits, !isReadinessCheckQueued else { return }
        isReadinessCheckQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isReadinessCheckQueued = false
            guard waitsForExternalEdits, coordinator?.canApplyExternalEdits == true else { return }
            waitsForExternalEdits = false
            onExternalEditsReady?()
        }
    }

    func attach(to coordinator: NativeTextViewCoordinator) {
        guard self.coordinator !== coordinator else { return }
        self.coordinator = coordinator
        checkExternalEditsReady()
    }

    /// Only if it still refers to `coordinator`: a remount can attach the new
    /// editor before the old one is dismantled.
    func detach(from coordinator: NativeTextViewCoordinator) {
        if self.coordinator === coordinator { self.coordinator = nil }
    }
}
