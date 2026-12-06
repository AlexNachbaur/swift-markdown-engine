//
//  NativeTextViewCoordinator+ExternalEdits.swift
//  MarkdownEngine
//
//  Edits made elsewhere, such as another person's merged in by the embedder, put
//  into the text view the way a keystroke is, without becoming one: no undo entry,
//  no smart input, and not reported back. The caret, the selection and the text on
//  screen stay where they were.
//

import AppKit

extension NativeTextViewCoordinator {

    /// Whether external edits can go in now: the editor has reported its text, and
    /// no composition, Writing Tools session, rebuild, document switch or edit of the
    /// engine's own is under way. A Writing Tools session whose panel result has
    /// landed holds nothing, and may linger.
    var canApplyExternalEdits: Bool {
        guard let textView, textView.textStorage != nil, sourceEdits.source != nil else { return false }
        return !sourceEdits.hasUnreportedEdits && sourceEdits.documentId == documentId
            && !textView.hasMarkedText() && (!isWritingToolsActive || writingToolsEditIsFinal(textView))
            && !isRebuildingDocument && !isApplyingExternalEdits && !isProgrammaticEdit
            && !isReportingSourceChange && bindingFollows(documentId)
    }

    /// Applies `edits`, in the source text as last reported; see
    /// ``MarkdownEditorHandle/applyExternalEdits(_:)``.
    func applyExternalEdits(_ edits: [MarkdownSourceEdit]) -> MarkdownExternalEditsResult {
        guard canApplyExternalEdits, let textView, let storage = textView.textStorage,
              let source = sourceEdits.source else { return .deferred }
        guard Self.fit(edits, length: (source as NSString).length) else { return .invalid }
        guard !edits.isEmpty else { return .applied }
        // Edits deferred while these went in can go in now.
        defer { MainActor.assumeIsolated { handle?.checkExternalEditsReady() } }

        // All worked out in the text as it is, before any goes in: the engine can
        // write more than it is given (a link under its target's current name),
        // which would move where the next one belongs.
        let replacements = displayReplacements(for: edits, in: storage.mutableString)
        // A restore still to land puts the reader back; typing, or scrolling to keep
        // the text on screen, would call it off.
        let pendingRestore = pendingScrollRestoreDocumentId
        let restoring = pendingRestore != nil
            || (textView.enclosingScrollView as? ClampedScrollView)?.hasPendingScrollRestore == true
        let anchor = restoring ? nil : screenAnchor(in: textView)
        var selection = textView.selectedRanges.map(\.rangeValue)
        let expected = NSMutableString(string: source)
        for edit in edits { expected.replaceCharacters(in: edit.range, with: edit.replacement) }
        // A local edit after this one mustn't join the undo group of one before it.
        textView.breakUndoCoalescing()
        isApplyingExternalEdits = true
        // Last first, so each range is the same in the text as it is by then.
        for replacement in replacements {
            for move in replacement.moves { selection = selection.map(move.carrying) }
            apply(replacement, to: textView, storage: storage, selection: selection)
            sourceEdits.reset(
                source: lastComputedStorage, metadata: configuration.rawSourceMode ? [:] : wikiLinkMetadata,
                documentId: documentId)
        }
        isApplyingExternalEdits = false
        pendingScrollRestoreDocumentId = pendingRestore
        switch anchor {
        case .caret(let above):
            keep(line: (textView.selectedRange().location, above), in: textView)
        case .top(let offset, let above):
            let moved = replacements.flatMap(\.moves).reduce(offset) { $1.carrying($0) }
            keep(line: (moved, above), in: textView)
        case nil:
            break
        }
        // The engine can write a text that isn't the one it was given, for a link
        // shown under its target's current name or one with no name, whose id the
        // text view can't hold. A mirror has the edits as given, so it is told.
        if !lastComputedStorage.hasSameUTF16(as: expected as String) {
            sourceEdits.reset(source: expected as String, metadata: [:], documentId: documentId)
            reportSourceChange(origin: .editor)
        }
        return .applied
    }

    /// Whether `edits` are within a text of `length`, and last first without
    /// overlapping, as a ``MarkdownSourceChange``'s are.
    static func fit(_ edits: [MarkdownSourceEdit], length: Int) -> Bool {
        var limit = length
        for edit in edits {
            let range = edit.range
            guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
                  range.length <= limit, range.location <= limit - range.length else { return false }
            limit = range.location
        }
        return true
    }

    /// What `edits` change in `display`, last first: for each run of lines they
    /// touch, the least that makes it show the edited source text.
    private func displayReplacements(for edits: [MarkdownSourceEdit], in display: NSString) -> [DisplayReplacement] {
        if configuration.rawSourceMode {
            return edits.map { edit in
                DisplayReplacement(
                    range: edit.range, text: edit.replacement, links: [],
                    moves: [DisplayEditRegion(
                        start: edit.range.location, oldLength: edit.range.length,
                        newLength: (edit.replacement as NSString).length)])
            }
        }
        let source = (sourceEdits.source ?? "") as NSString
        // A link never crosses a line, so whole lines are the same lines in both
        // forms: the line an edit starts on, and the one it ends on, which a deleted
        // line break joins on. Edits on the same lines go in together.
        var groups: [(lines: NSRange, edits: [MarkdownSourceEdit])] = []
        for edit in edits {
            let lines = NSUnionRange(
                Self.line(at: edit.range.location, in: source), Self.line(at: NSMaxRange(edit.range), in: source))
            if let last = groups.last, NSMaxRange(lines) > last.lines.location {
                groups[groups.count - 1] = (NSUnionRange(lines, last.lines), last.edits + [edit])
            } else {
                groups.append((lines, [edit]))
            }
        }
        let map = sourceEdits.linkMap
        let services = configuration.services
        return groups.compactMap { group in
            let shown = map.displayRange(forSourceRange: group.lines)
            guard NSMaxRange(shown) <= display.length else { return nil }
            let edited = NSMutableString(string: source.substring(with: group.lines))
            var touched: NSRange?
            for edit in group.edits {
                edited.replaceCharacters(
                    in: NSRange(location: edit.range.location - group.lines.location, length: edit.range.length),
                    with: edit.replacement)
                let place = map.displayRange(forSourceRange: edit.range)
                touched = touched.map { NSUnionRange($0, place) } ?? place
            }
            guard let touched else { return nil }
            let new = WikiLinkService.makeDisplayState(from: edited as String) { services.wikiLinks.name(forID: $0) }
            let oldLinks = wikiLinkMetadata.compactMap { key, value -> DisplayReplacement.Link? in
                guard key.location >= shown.location, key.location + key.length <= NSMaxRange(shown) else { return nil }
                return DisplayReplacement.Link(
                    range: NSRange(location: key.location - shown.location, length: key.length), id: value.id)
            }
            let newLinks = new.metadata.map { key, value in
                DisplayReplacement.Link(range: NSRange(location: key.location, length: key.length), id: value.id)
            }
            let old = display.substring(with: shown)
            guard var replacement = DisplayReplacement.between(
                old, oldLinks, new.display, newLinks, at: shown.location,
                touching: NSRange(location: touched.location - shown.location, length: touched.length))
            else { return nil }
            if let moves = Self.moves(of: group.edits, lines: group.lines, map: map, old: old, at: shown.location,
                                      new: new.display, newMap: WikiLinkOffsetMap(new.metadata)) {
                replacement.moves = moves
            }
            return replacement
        }
    }

    /// How the display text of `lines` (`old`, at `location`) became `new`, last
    /// first, for carrying the caret, the selection and the text on screen: each
    /// edit where it was, and between edits what changed there, which is only a
    /// link's id shown or hidden by a link an edit formed or broke. Between two
    /// edits, nothing else moves. `nil` if the edits don't line up in both texts.
    private static func moves(
        of edits: [MarkdownSourceEdit], lines: NSRange, map: WikiLinkOffsetMap, old: String, at location: Int,
        new: String, newMap: WikiLinkOffsetMap
    ) -> [DisplayEditRegion]? {
        let oldUnits = old.utf16Units
        let newUnits = new.utf16Units
        var moves: [DisplayEditRegion] = []
        var oldAt = 0
        var newAt = 0
        var earlier = 0
        func between(to oldEnd: Int, _ newEnd: Int) {
            // Almost always the same.
            if oldEnd - oldAt == newEnd - newAt, oldUnits[oldAt..<oldEnd].elementsEqual(newUnits[newAt..<newEnd]) {
                return
            }
            let changes = SourceTextDiff.edits(
                from: oldUnits, NSRange(location: oldAt, length: oldEnd - oldAt),
                to: newUnits, NSRange(location: newAt, length: newEnd - newAt))
            moves += changes.reversed().map {
                DisplayEditRegion(
                    start: location + $0.range.location, oldLength: $0.range.length,
                    newLength: ($0.replacement as NSString).length)
            }
        }
        for edit in edits.reversed() {
            let was = map.displayRange(forSourceRange: edit.range)
            let length = (edit.replacement as NSString).length
            let put = newMap.displayRange(forSourceRange: NSRange(
                location: edit.range.location - lines.location + earlier, length: length))
            let from = was.location - location
            guard from >= oldAt, put.location >= newAt, NSMaxRange(put) <= newUnits.count else { return nil }
            between(to: from, put.location)
            moves.append(DisplayEditRegion(start: was.location, oldLength: was.length, newLength: put.length))
            oldAt = from + was.length
            newAt = NSMaxRange(put)
            earlier += length - edit.range.length
        }
        guard oldAt <= oldUnits.count else { return nil }
        between(to: oldUnits.count, newUnits.count)
        return moves.reversed()
    }

    /// The line around `location`, with its line break. Only `\n` and `\r` end one
    /// here, as only they end a link; `NSString.lineRange` also ends one at U+2028.
    static func line(at location: Int, in text: NSString) -> NSRange {
        let breaks = CharacterSet(charactersIn: "\n\r")
        // Between the two halves of `\r\n` is inside the break.
        let inBreak = location > 0 && location < text.length
            && text.character(at: location - 1) == 0x0D && text.character(at: location) == 0x0A
        let before = text.rangeOfCharacter(
            from: breaks, options: .backwards, range: NSRange(location: 0, length: inBreak ? location - 1 : location))
        let start = before.location == NSNotFound ? 0 : NSMaxRange(before)
        let after = text.rangeOfCharacter(
            from: breaks, options: [], range: NSRange(location: location, length: text.length - location))
        guard after.location != NSNotFound else { return NSRange(location: start, length: text.length - start) }
        var end = NSMaxRange(after)
        if text.character(at: after.location) == 0x0D, end < text.length, text.character(at: end) == 0x0A { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    /// Puts `replacement` in, through the delegate's bookkeeping for one keystroke,
    /// with the selection where it now belongs before the change is processed, as
    /// AppKit leaves it when typing.
    private func apply(
        _ replacement: DisplayReplacement, to textView: NSTextView, storage: NSTextStorage, selection: [NSRange]
    ) {
        // As a smart-input interceptor's edit: the change is this cycle's one tracked
        // edit, and no smart input runs. Not through the text view's own
        // `shouldChangeText`, which registers undo and refuses in view mode.
        isProgrammaticEdit = true
        pendingEditCount = 0
        defer { isProgrammaticEdit = false }
        _ = self.textView(textView, shouldChangeTextIn: replacement.range, replacementString: replacement.text)
        // AppKit's undo replays fixed ranges, which another person's edit moves: the
        // stack is dropped before it is used again, as after any text from outside.
        // The embedder's undo (E-4) is its own to keep.
        if embedderUndoManager == nil, let undo = textView.undoManager, undo.canUndo || undo.canRedo {
            noteUndoBaseline(for: documentId, text: textView.string)
        }
        let (font, paragraphStyle) = TextStylingService.makeBaseFontAndStyle(
            fontName: fontName, fontSize: fontSize, layoutBridge: layoutBridge, configuration: configuration)
        // Plain, so no link's id comes along from the text it is put next to.
        let text = NSMutableAttributedString(string: replacement.text, attributes: [
            .font: font, .foregroundColor: configuration.theme.bodyText, .paragraphStyle: paragraphStyle,
        ])
        for link in replacement.links {
            if let id = DisplayReplacement.id(link.id), let name = replacement.name(of: link) {
                text.addAttribute(.wikiLinkID, value: id, range: name)
            }
        }
        // The links' records are moved by what this replaces, all of whose links take
        // their ids from their names: a link that reads as it did may have another id,
        // and comparing texts can find the change elsewhere where text repeats.
        externalDisplayEdit = DisplayEditRegion(
            start: replacement.range.location, oldLength: replacement.range.length, newLength: text.length)
        defer { externalDisplayEdit = nil }
        storage.replaceCharacters(in: replacement.range, with: text)
        // Never between a character and an accent or other mark put in after it.
        let characters = storage.mutableString
        func whole(_ offset: Int) -> Int {
            guard offset > 0, offset < characters.length else { return min(offset, characters.length) }
            let character = characters.rangeOfComposedCharacterSequence(at: offset)
            return character.location < offset ? NSMaxRange(character) : offset
        }
        textView.setSelectedRanges(
            selection.map { range in
                let location = whole(range.location)
                return NSValue(range: NSRange(location: location, length: max(0, whole(NSMaxRange(range)) - location)))
            },
            affinity: .downstream, stillSelecting: false)
        textView.didChangeText()
    }

    // MARK: - What is on screen

    /// The line that stays where it is on screen while others' edits go in.
    private enum ScreenAnchor {
        /// The caret's line, or the line a selection starts on, how far above the
        /// top of the visible text it starts.
        case caret(above: CGFloat)
        /// The first line at the top of the visible text: where its text starts,
        /// and how far above the top its line starts.
        case top(offset: Int, above: CGFloat)
    }

    /// While editing with the caret on screen, its line: someone typing there
    /// keeps their place when lines go in above it on screen. Otherwise the line
    /// at the top. An editor that fits its content shows all of it, so its caret
    /// always reads as on screen; the scroll view around it does the scrolling.
    private func screenAnchor(in textView: NSTextView) -> ScreenAnchor? {
        guard let scrollView = textView.enclosingScrollView else { return nil }
        let clip = scrollView.contentView.bounds
        let top = clip.minY + scrollView.contentInsets.top
        let fitsContent = (scrollView as? ClampedScrollView)?.fitsContent == true
        if textView.isEditable, !fitsContent, let line = lineFrame(at: textView.selectedRange().location, in: textView),
           line.maxY > top, line.minY < clip.maxY {
            return .caret(above: top - line.minY)
        }
        return visibleLine(in: textView).map { .top(offset: $0.offset, above: $0.above) }
    }

    /// The first line at the top of the visible text: where its text starts, and
    /// how far above the top its line starts.
    private func visibleLine(in textView: NSTextView) -> (offset: Int, above: CGFloat)? {
        guard let scrollView = textView.enclosingScrollView, let layout = textView.textLayoutManager,
              let content = layout.textContentManager else { return nil }
        let top = scrollView.contentView.bounds.minY + scrollView.contentInsets.top
        let start = layout.textViewportLayoutController.viewportRange?.location ?? layout.documentRange.location
        var line: (offset: Int, above: CGFloat)?
        layout.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            let frame = textView.rectInClipView(fragment.layoutFragmentFrame.offsetBy(
                dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y))
            guard frame.maxY > top else { return true }
            let fragmentOffset = content.offset(from: layout.documentRange.location, to: fragment.rangeInElement.location)
            let visible = fragment.textLineFragments.first { frame.minY + $0.typographicBounds.maxY > top }
                ?? fragment.textLineFragments.first
            let lineTop = frame.minY + (visible?.typographicBounds.minY ?? 0)
            line = (fragmentOffset + (visible?.characterRange.location ?? 0), top - lineTop)
            return false
        }
        return line
    }

    /// Where the line holding `offset` is, in the clip view. The end of the text
    /// has no fragment of its own, and after a line break it is a line of its
    /// own: the caret's place there stands for it.
    private func lineFrame(at offset: Int, in textView: NSTextView) -> CGRect? {
        guard let layout = textView.textLayoutManager, let content = layout.textContentManager else { return nil }
        let origin = textView.textContainerOrigin
        if offset >= textView.textStorage?.length ?? 0 {
            var caret: CGRect?
            layout.ensureLayout(for: NSTextRange(location: layout.documentRange.endLocation))
            layout.enumerateTextSegments(
                in: NSTextRange(location: layout.documentRange.endLocation), type: .standard, options: []
            ) { _, frame, _, _ in
                caret = textView.rectInClipView(frame.offsetBy(dx: origin.x, dy: origin.y))
                return false
            }
            return caret
        }
        guard let location = content.location(layout.documentRange.location, offsetBy: offset) else { return nil }
        var line: CGRect?
        layout.enumerateTextLayoutFragments(from: location, options: [.ensuresLayout]) { fragment in
            let frame = textView.rectInClipView(fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y))
            let inFragment = content.offset(from: fragment.rangeInElement.location, to: location)
            let lineFragment = fragment.textLineFragments.first { NSLocationInRange(inFragment, $0.characterRange) }
                ?? fragment.textLineFragments.last
            let bounds = lineFragment?.typographicBounds ?? CGRect(origin: .zero, size: frame.size)
            line = CGRect(x: frame.minX, y: frame.minY + bounds.minY, width: frame.width, height: bounds.height)
            return false
        }
        return line
    }

    /// Scrolls so that the line holding `line.offset` starts `line.above` above
    /// the top of the visible text, where it was before the edits.
    private func keep(line: (offset: Int, above: CGFloat), in textView: NSTextView) {
        guard let scrollView = textView.enclosingScrollView,
              let frame = lineFrame(at: line.offset, in: textView) else { return }
        let clip = scrollView.contentView
        let target = frame.minY + line.above - scrollView.contentInsets.top
        if abs(clip.bounds.origin.y - target) > 0.5 {
            (scrollView as? ClampedScrollView)?.cancelPendingScrollRestore()
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: target))
            scrollView.reflectScrolledClipView(clip)
            (scrollView as? ClampedScrollView)?.clampToInsets()
        }
    }
}

/// A replacement in the display text, with the links it puts there and where it
/// moves the text around the edit.
struct DisplayReplacement {
    let range: NSRange
    let text: String
    /// The links in `text`, where they are in it.
    let links: [Link]
    /// What the edits themselves changed, last first, for carrying the caret, the
    /// selection and the text on screen: `range` can be wider, to hold whole links
    /// and what lies between edits.
    var moves: [DisplayEditRegion]

    /// A link in a display text, and its id.
    struct Link {
        let range: NSRange
        let id: String?
    }

    /// Where the name of `link` is in `text`.
    func name(of link: Link) -> NSRange? {
        let opening = (text as NSString).character(at: link.range.location) == 0x21 ? 3 : 2 // '!'
        let name = NSRange(location: link.range.location + opening, length: link.range.length - opening - 2)
        return name.length > 0 ? name : nil
    }


    /// The least of `old`, at `location` in the display text, to replace to make it
    /// `new`. It holds `touching`, where the edits were, so text the edits didn't
    /// change keeps its place even where it repeats; and it is widened to whole
    /// links where a link starts or ends in it, or a link reads the same with
    /// another id.
    static func between(
        _ old: String, _ oldLinks: [Link], _ new: String, _ newLinks: [Link], at location: Int, touching: NSRange
    ) -> Self? {
        let oldText = old as NSString
        let newText = new as NSString
        var prefix = min(DisplayEditRegion.between(old, new).start, touching.location)
        // What the two end with alike, in what the prefix leaves of the shorter.
        var suffix = 0
        let limit = min(oldText.length - NSMaxRange(touching), min(oldText.length, newText.length) - prefix)
        while suffix < limit,
              oldText.character(at: oldText.length - suffix - 1) == newText.character(at: newText.length - suffix - 1) {
            suffix += 1
        }
        // Never half a surrogate pair.
        func whole() -> Bool {
            var settled = true
            if prefix > 0, UTF16.isLeadSurrogate(oldText.character(at: prefix - 1)) {
                prefix -= 1
                settled = false
            }
            if suffix > 0, UTF16.isTrailSurrogate(oldText.character(at: oldText.length - suffix)) {
                suffix -= 1
                settled = false
            }
            return settled
        }
        _ = whole()
        let moved = DisplayEditRegion(
            start: location + prefix, oldLength: oldText.length - prefix - suffix,
            newLength: newText.length - prefix - suffix)
        // Links where the texts are alike, by where they start: in the shared end
        // they are as far from the end in both.
        let oldByStart = Dictionary(oldLinks.map { ($0.range.location, $0) }, uniquingKeysWith: { first, _ in first })
        let newByStart = Dictionary(newLinks.map { ($0.range.location, $0) }, uniquingKeysWith: { first, _ in first })
        var settled = false
        while !settled {
            settled = true
            func widen(to start: Int, _ end: Int, in length: Int) {
                if start < prefix, end > prefix {
                    prefix = start
                    settled = false
                }
                if start < length - suffix, end > length - suffix {
                    suffix = length - end
                    settled = false
                }
            }
            for link in oldLinks { widen(to: link.range.location, NSMaxRange(link.range), in: oldText.length) }
            for link in newLinks { widen(to: link.range.location, NSMaxRange(link.range), in: newText.length) }
            // A link left out of the replacement keeps the id it has; one whose id
            // changes, or that only one text has there, goes in.
            let shift = newText.length - oldText.length
            for link in oldLinks {
                let inPrefix = NSMaxRange(link.range) <= prefix
                guard inPrefix || link.range.location >= oldText.length - suffix else { continue }
                let counterpart = newByStart[inPrefix ? link.range.location : link.range.location + shift]
                guard counterpart?.range.length != link.range.length || Self.id(counterpart?.id) != Self.id(link.id)
                else { continue }
                if inPrefix { prefix = link.range.location } else { suffix = oldText.length - NSMaxRange(link.range) }
                settled = false
            }
            for link in newLinks {
                let inPrefix = NSMaxRange(link.range) <= prefix
                guard inPrefix || link.range.location >= newText.length - suffix else { continue }
                let counterpart = oldByStart[inPrefix ? link.range.location : link.range.location - shift]
                guard counterpart?.range.length != link.range.length || Self.id(counterpart?.id) != Self.id(link.id)
                else { continue }
                if inPrefix { prefix = link.range.location } else { suffix = newText.length - NSMaxRange(link.range) }
                settled = false
            }
            if !whole() { settled = false }
        }
        let range = NSRange(location: prefix, length: oldText.length - prefix - suffix)
        let replaced = NSRange(location: prefix, length: newText.length - prefix - suffix)
        guard range.length > 0 || replaced.length > 0 else { return nil }
        let links = newLinks.compactMap { link -> Link? in
            guard link.range.location >= replaced.location, NSMaxRange(link.range) <= NSMaxRange(replaced) else {
                return nil
            }
            return Link(range: NSRange(location: link.range.location - prefix, length: link.range.length), id: link.id)
        }
        return Self(
            range: NSRange(location: location + range.location, length: range.length),
            text: newText.substring(with: replaced), links: links, moves: [moved])
    }

    /// An empty id is no id.
    static func id(_ id: String?) -> String? {
        id.flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension DisplayEditRegion {
    /// Where an offset in the text before is now: where it was up to the start, at
    /// the start if the edit took it, and moved by the change in length after it.
    func carrying(_ offset: Int) -> Int {
        if offset <= start { return offset }
        return offset >= start + oldLength ? offset + delta : start
    }

    /// Where a selection in the text before is now. Text put in at either end is
    /// left out; one end the edit took goes to the start, the other to the end of
    /// what the edit put there.
    func carrying(_ range: NSRange) -> NSRange {
        guard range.length > 0 else { return NSRange(location: carrying(range.location), length: 0) }
        let location = range.location == start && oldLength == 0 ? range.location + delta : carrying(range.location)
        let end = NSMaxRange(range)
        let newEnd = end <= start ? end : end >= start + oldLength ? end + delta : start + newLength
        return NSRange(location: location, length: max(0, newEnd - location))
    }
}
