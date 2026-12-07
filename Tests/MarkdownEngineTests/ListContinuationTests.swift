//
//  ListContinuationTests.swift
//  MarkdownEngineTests
//
//  A list item's text can go on past its marker line: on a line indented to
//  the item's text, or on an unindented one straight after it (a lazy
//  continuation, in CommonMark's words). Those lines belong to the item, so
//  they start where the item's text does instead of at the left margin.
//

import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("List continuation lines")
struct ListContinuationParsingTests {

    private func blocks(_ text: String) -> [BlockKind] {
        BlockParser.computeBlocks(text).map(\.kind)
    }

    private func items(_ text: String) -> [ListItem] {
        for block in DocumentAST.parse(text) { if case .list(_, let items) = block { return items } }
        return []
    }

    private func range(of needle: String, in text: String) -> NSRange {
        (text as NSString).range(of: needle)
    }

    @Test("an ordered item keeps the line that continues its text")
    func orderedContinuation() {
        let text = "1. First item, which goes on\n   past the end of its source line.\n2. Second item.\n"
        #expect(blocks(text) == [.list])
        let parsed = items(text)
        #expect(parsed.count == 2)
        let secondLine = range(of: "   past the end of its source line.\n", in: text)
        #expect(parsed.first?.firstLine == NSRange(location: 0, length: secondLine.location))
        #expect(parsed.first?.range == NSRange(location: 0, length: NSMaxRange(secondLine)))
        #expect(parsed.first.map { NSMaxRange($0.contentRange) } == NSMaxRange(secondLine) - 1)
        #expect(parsed.last?.number == 2)
    }

    @Test("bullet and task items keep the lines that continue their text")
    func bulletAndTaskContinuation() {
        let bullet = "- A bullet that also\n  continues on a second line.\n"
        #expect(blocks(bullet) == [.list])
        #expect(items(bullet).count == 1)
        #expect(items(bullet).first?.range.length == (bullet as NSString).length)

        let task = "- [ ] A task that also\n      continues on a second line.\n- [x] Done.\n"
        #expect(blocks(task) == [.list])
        let parsed = items(task)
        #expect(parsed.count == 2)
        #expect(parsed.first?.checkbox != nil)
        #expect(parsed.first.map { NSMaxRange($0.range) } == range(of: "- [x]", in: task).location)
    }

    @Test("a nested item keeps its own continuation, and the parent its own")
    func nestedContinuation() {
        let text = "- Parent that\n  goes on.\n\t- Child that\n\t  goes on.\n  - Spaced child\n    going on.\n"
        let parsed = items(text)
        #expect(parsed.count == 3)
        #expect(parsed.map(\.indent) == [0, 1, 2])
        for item in parsed {
            #expect(item.range != item.firstLine, "\(item.firstLine) keeps a continuation line")
        }
    }

    @Test("an unindented line straight after an item continues it lazily")
    func lazyContinuation() {
        let text = "- An item\nlazy text\n- Next\n"
        #expect(blocks(text) == [.list])
        let parsed = items(text)
        #expect(parsed.count == 2)
        #expect(parsed.first?.range == NSRange(location: 0, length: range(of: "- Next", in: text).location))
        let inlineText = parsed.first?.inlines.contains {
            if case .text(let r) = $0 { return NSIntersectionRange(r, range(of: "lazy", in: text)).length > 0 }
            return false
        }
        #expect(inlineText == true, "the lazy line's text is parsed as the item's")
    }

    @Test("after a blank line, a line indented less than the item's text is not taken in")
    func blankLineEndsTheItem() {
        let text = "1. An item\n\n  not indented to the text\n"
        #expect(blocks(text) == [.list, .blank, .paragraph])
        #expect(items(text).first?.range == range(of: "1. An item\n", in: text))
    }

    @Test("a line that starts a block of its own ends the item")
    func blockStartEndsTheItem() {
        #expect(blocks("- a\n# Heading\n") == [.list, .heading])
        #expect(blocks("- a\n> quote\n") == [.list, .blockquote])
        #expect(blocks("- a\n---\n") == [.list, .thematicBreak])
        #expect(blocks("- a\n```\ncode\n```\n") == [.list, .fencedCode])
        #expect(blocks("- a\n| x | y |\n|---|---|\n") == [.list, .table])
    }

    @Test("an item with no text takes only a line indented past its marker")
    func emptyItem() {
        #expect(blocks("- \nnot lazy\n") == [.list, .paragraph])
        #expect(blocks("- \n  indented\n") == [.list])
        #expect(blocks("1. \n  short\n") == [.list, .paragraph])
        #expect(blocks("1. \n   indented\n") == [.list])
        // Once the item has text, the lines after it continue it lazily.
        #expect(blocks("- \n  indented\nlazy\n") == [.list])
    }

    @Test("a scope on a continuation line builds its whole item")
    func scopedContinuation() {
        let text = "- a\n- b that\n  goes on\n  and on\n- c\n"
        let scope = range(of: "  and on\n", in: text)
        var scoped: [ListItem] = []
        for block in DocumentAST.parse(text, scopedRanges: [scope]) {
            if case .list(_, let items) = block { scoped = items }
        }
        #expect(scoped.count == 1)
        #expect(scoped.first?.range == range(of: "- b that\n  goes on\n  and on\n", in: text))
    }

    /// The splice must agree with a full parse when an edit turns a line into
    /// (or out of) a continuation, including one that joins a list below.
    @Test("the incremental parse agrees with a full parse around continuation lines")
    func incrementalMatchesFull() {
        var state: UInt64 = 0x11571
        func next() -> Int {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return Int(truncatingIfNeeded: (z ^ (z >> 31)) >> 1)
        }
        let templates = ["- item", "1. ordered", "- [ ] task", "\t- nested", "   indented text",
                         "lazy text", "", "# Heading", "> quote", "- ", "  two spaces"]
        let snippets = ["\n", "\n\n", "- ", "# ", "  ", "x", "1. ", ""]
        var text = (0..<30).map { _ in templates[next() % templates.count] }.joined(separator: "\n")
        var blocks = BlockParser.computeBlocks(text)
        for step in 0..<400 {
            let ns = NSMutableString(string: text)
            let location = next() % (ns.length + 1)
            let removed = min(next() % 4, ns.length - location)
            ns.replaceCharacters(in: NSRange(location: location, length: removed),
                                 with: snippets[next() % snippets.count])
            let old = Array((text as NSString).utf16Characters)
            let new = Array((ns as NSString).utf16Characters)
            text = ns as String
            let full = BlockParser.computeBlocks(text)
            if let diff = BlockParser.scanDiff(old: old, new: new),
               let (spliced, _) = BlockParser.incrementalParse(oldChars: old, oldBlocks: blocks, newChars: new,
                                                               newNS: text as NSString, diff: diff) {
                #expect(spliced == full, "step \(step): splice diverged for \(text.debugDescription)")
                if spliced != full { return }
            }
            blocks = full
        }
    }
}

private extension NSString {
    var utf16Characters: [unichar] {
        var buffer = [unichar](repeating: 0, count: length)
        getCharacters(&buffer, range: NSRange(location: 0, length: length))
        return buffer
    }
}

@Suite("List continuation styling")
struct ListContinuationStylingTests {

    private var fontName: String { NSFont.systemFont(ofSize: 14).fontName }
    private var hiddenSize: CGFloat { MarkdownEditorConfiguration.default.markers.hiddenMarkerFontSize }

    private func style(_ text: String, caret: Int = -1, scoped: [NSRange]? = nil) -> [StyledRange] {
        MarkdownASTStyler.styleAttributes(text: text, fontName: fontName, fontSize: 14,
                                          caretLocation: caret, scopedRanges: scoped)
    }

    /// The effective paragraph style at `pos`: the last styled range setting one.
    private func paragraphStyle(in attrs: [StyledRange], at pos: Int) -> NSParagraphStyle? {
        var result: NSParagraphStyle?
        for (range, a) in attrs where NSLocationInRange(pos, range) {
            if let ps = a[.paragraphStyle] as? NSParagraphStyle { result = ps }
        }
        return result
    }

    private func font(in attrs: [StyledRange], at pos: Int) -> NSFont? {
        var result: NSFont?
        for (range, a) in attrs where NSLocationInRange(pos, range) {
            if let f = a[.font] as? NSFont { result = f }
        }
        return result
    }

    /// Ordered, bullet and task items at depth 0 and 1, each with one
    /// continuation line indented to its text (`continued`).
    static let fixtures: [(name: String, text: String, continued: String)] = [
        ("ordered", "1. First item, which goes on\n   past the end of its source line.\n2. Second item.\n",
         "past the end"),
        ("bullet", "- A bullet that also\n  continues on a second line.\n", "continues on"),
        ("task", "- [ ] A task that also\n      continues on a second line.\n", "continues on"),
        ("checked task", "- [x] A done task that\n      continues too.\n", "continues too"),
        ("nested ordered", "1. Parent\n\t1. A nested item that\n\t   goes on below.\n", "goes on below"),
        ("nested bullet", "- Parent\n\t- A nested bullet that\n\t  goes on below.\n", "goes on below"),
        ("nested task", "- Parent\n\t- [ ] A nested task that\n\t      goes on below.\n", "goes on below"),
        ("spaced nested bullet", "- Parent\n  - A nested bullet that\n    goes on below.\n", "goes on below"),
        ("lazy", "- A bullet that also\nhas a lazy line.\n", "has a lazy"),
    ]

    @Test("a continuation line gets its item's text indent, in view and edit", arguments: fixtures.indices)
    func continuationGetsTheItemIndent(_ index: Int) throws {
        let fixture = Self.fixtures[index]
        let ns = fixture.text as NSString
        let continuation = ns.range(of: fixture.continued).location
        let lineStart = ns.lineRange(for: NSRange(location: continuation, length: 0)).location
        let itemLine = ns.lineRange(for: NSRange(location: lineStart - 1, length: 0)).location
        for caret in [-1, continuation, ns.length] {
            let attrs = style(fixture.text, caret: caret)
            let item = try #require(paragraphStyle(in: attrs, at: itemLine))
            let continued = try #require(paragraphStyle(in: attrs, at: continuation), "\(fixture.name) caret \(caret)")
            #expect(continued.firstLineHeadIndent == item.headIndent, "\(fixture.name) caret \(caret)")
            #expect(continued.headIndent == item.headIndent, "\(fixture.name) caret \(caret)")
            #expect(continued.firstLineHeadIndent != item.firstLineHeadIndent, "\(fixture.name): not the item's own line")
            // The source indentation in front of the text collapses.
            for pos in lineStart..<continuation {
                #expect(font(in: attrs, at: pos)?.pointSize == hiddenSize, "\(fixture.name) indentation at \(pos)")
            }
            #expect(font(in: attrs, at: continuation)?.pointSize != hiddenSize)
        }
    }

    @Test("the numbering seed agrees with the parser on lines that open nothing",
          arguments: ["| x |", "```", "$$"])
    func numberingSeedAgreesWithTheParser(_ line: String) {
        // A lone table row, an unclosed fence or an unclosed `$$` starts no
        // block, so the parser keeps it as the first item's text: the second
        // item is the run's second, whether the restyle sees all or one line.
        let text = "1. a\n\(line)\n1. b\n"
        let ns = text as NSString
        #expect(BlockParser.computeBlocks(text).map(\.kind) == [.list])
        let second = ns.range(of: "1. b")
        for scope in [nil, [ns.lineRange(for: second)]] {
            let number = style(text, scoped: scope).compactMap { range, attrs in
                range.location == second.location ? attrs[.orderedMarker] as? String : nil
            }.first
            #expect(number == "2.", "\(line) scope \(String(describing: scope))")
        }
    }

    @Test("a scope on the continuation line alone styles it as the full pass does", arguments: fixtures.indices)
    func scopedContinuationMatchesFull(_ index: Int) throws {
        let fixture = Self.fixtures[index]
        let ns = fixture.text as NSString
        let continuation = ns.range(of: fixture.continued).location
        let line = ns.lineRange(for: NSRange(location: continuation, length: 0))
        let full = try #require(paragraphStyle(in: style(fixture.text), at: continuation))
        let scoped = try #require(paragraphStyle(in: style(fixture.text, scoped: [line]), at: continuation))
        #expect(scoped == full, "\(fixture.name)")
    }

    @Test("an ordered item's continuation doesn't break the run's numbering, scoped or not")
    func numberingRunsPastContinuations() {
        let text = "1. one\n   goes on\n1. two\nlazily\n1. three\n"
        let ns = text as NSString
        let third = ns.range(of: "1. three")
        for scope in [nil, [ns.lineRange(for: third)]] {
            let number = style(text, scoped: scope).compactMap { range, attrs in
                range.location == third.location ? attrs[.orderedMarker] as? String : nil
            }.first
            #expect(number == "3.", "scope \(String(describing: scope))")
        }
    }

    @Test("a widened restyle reaches every line of the items it touches")
    func restyleWidensToWholeItems() {
        let text = "Intro\n- a\n  more a\n  still a\n- b\n  more b\n\nAfter\n"
        let ns = text as NSString
        let blocks = BlockParser.computeBlocks(text)
        let markerLine = ns.lineRange(for: ns.range(of: "- a"))
        let widened = TextStylingService.widenToListItems([markerLine], blocks: blocks, in: ns)
        #expect(widened == [ns.range(of: "- a\n  more a\n  still a\n")])
        let lastLine = ns.lineRange(for: ns.range(of: "  more b"))
        #expect(TextStylingService.widenToListItems([lastLine], blocks: blocks, in: ns)
                == [ns.range(of: "- b\n  more b\n")])
        let prose = ns.lineRange(for: ns.range(of: "Intro"))
        #expect(TextStylingService.widenToListItems([prose], blocks: blocks, in: ns) == [prose])
    }

    @Test("an item's start asked for a line outside the list block is that line's own")
    func listItemStartOutsideTheBlock() {
        let text = "- a\n  b\n\ntail line\n"
        let ns = text as NSString
        let list = BlockParser.computeBlocks(text)[0].range
        let tail = ns.range(of: "tail line")
        // Clipping the tail's line to the block gives {0, 0}: the list's own
        // first line, which would take the tail for a continuation of `a`.
        #expect(DocumentAST.listItemStart(at: tail.location + 2, inList: list, ns) == tail.location)
        #expect(DocumentAST.listItemStart(at: ns.range(of: "  b").location, inList: list, ns) == 0)
    }

    @Test("only lines marked as continuations are found, not code or quote lines' own indent")
    func linesLeftByAListAreMarkedOnly() {
        // Styled for real, so the code and quote lines carry their own indent.
        let text = "- a\n\n```\n    indented code\n  left from the list\n```\n\n> a quote\n"
        let ns = text as NSString
        let blocks = BlockParser.computeBlocks(text)
        #expect(blocks.map(\.kind) == [.list, .blank, .fencedCode, .blank, .blockquote])
        let storage = NSMutableAttributedString(string: text)
        let everything = NSRange(location: 0, length: ns.length)
        TextStylingService.applyStyledRanges(
            MarkdownASTStyler.styleAttributes(text: text, fontName: fontName, fontSize: 14),
            paragraphs: [everything], baseAttributes: [:], to: storage)
        for line in ["    indented code", "> a quote"] {
            let style = storage.attribute(.paragraphStyle, at: ns.range(of: line).location, effectiveRange: nil)
                as? NSParagraphStyle
            #expect((style?.headIndent ?? 0) > 0 || (style?.firstLineHeadIndent ?? 0) > 0,
                    "\(line) has an indent an indent check would take")
        }
        // A line an edit (a fence typed above it) moved into the code block
        // keeps the mark its continuation styling left.
        let left = ns.lineRange(for: ns.range(of: "  left from the list"))
        storage.addAttribute(.listContinuationLine, value: true, range: NSRange(location: left.location, length: left.length - 1))
        #expect(TextStylingService.linesLeftByAList(touching: [everything], blocks: blocks, in: storage) == [left])
    }

    @Test("lines still marked as continuations are found in any block but a list")
    func linesLeftByAListInAnyBlock() {
        var configuration = MarkdownEditorConfiguration.default
        configuration.services = MarkdownEditorServices(htmlBlocks: InertHTMLBlockRenderer())
        // As an edit leaves it: a blank line put in, and the lines below it
        // still styled as the item's, now an HTML block (type 7) and below.
        let text = "- a\n\n  <span class=\"x\">\n  b\n\nplain\n  c\n- d\n  e\n"
        let ns = text as NSString
        let blocks = BlockParser.computeBlocks(text, registry: configuration.extensionRegistry)
        #expect(blocks.map(\.kind) == [.list, .blank, .htmlBlock, .blank, .paragraph, .list])
        let storage = NSMutableAttributedString(string: text)
        let marked = ["  <span", "  b", "  c", "  e"].map { ns.lineRange(for: ns.range(of: $0)) }
        for line in marked { storage.addAttribute(.listContinuationLine, value: true, range: line) }
        let everything = NSRange(location: 0, length: ns.length)
        // `  e` is still a continuation, which the list's own widening covers.
        #expect(TextStylingService.linesLeftByAList(touching: [everything], blocks: blocks, in: storage)
                == Array(marked.prefix(3)))
        let blank = ns.lineRange(for: NSRange(location: ns.range(of: "<span").location - 3, length: 0))
        #expect(TextStylingService.linesLeftByAList(touching: [blank], blocks: blocks, in: storage).isEmpty,
                "only blocks the restyle touches")
    }
}

/// Through the editor: an edit or a caret move restyles only the lines around
/// it, and the continuation lines must still follow their item.
@Suite("List continuation editing")
@MainActor
struct ListContinuationEditingTests {

    private final class Editor {
        let textView = NativeTextView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coordinator: NativeTextViewCoordinator
        private var text: String

        init(_ text: String, configuration: MarkdownEditorConfiguration = .default) {
            _ = NSApplication.shared
            self.text = text
            var box = text
            coordinator = NativeTextViewWrapper(
                text: Binding(get: { box }, set: { box = $0 }), configuration: configuration, documentId: "A"
            ).makeCoordinator()
            textView.configuration = configuration
            textView.isEditable = true
            textView.delegate = coordinator
            coordinator.textView = textView
            coordinator.rebuildTextStorageAndStyle(textView, from: text)
        }

        func type(_ text: String, at location: Int) {
            textView.setSelectedRange(NSRange(location: location, length: 0))
            textView.insertText(text, replacementRange: NSRange(location: location, length: 0))
        }

        /// An edit that skips smart input, as a deletion or paste would make it.
        func edit(_ range: NSRange, _ replacement: String) {
            guard textView.shouldChangeText(in: range, replacementString: replacement) else { return }
            textView.textStorage?.replaceCharacters(in: range, with: replacement)
            textView.didChangeText()
        }

        func find(_ text: String) -> Int { (textView.string as NSString).range(of: text).location }

        /// Per character: the paragraph indents and the font size.
        private func snapshot() -> [String] {
            guard let storage = textView.textStorage else { return [] }
            return (0..<storage.length).map { at in
                let style = storage.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle
                let font = storage.attribute(.font, at: at, effectiveRange: nil) as? NSFont
                return "\(at): \(style?.firstLineHeadIndent ?? -1)/\(style?.headIndent ?? -1) \(font?.pointSize ?? -1)"
            }
        }

        /// What the edit's own restyle left equals what restyling the whole
        /// document gives.
        func expectMatchesFullRestyle(_ comment: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let incremental = snapshot()
            let length = (textView.string as NSString).length
            coordinator.restyleTextView(textView, paragraphCandidates: [NSRange(location: 0, length: length)])
            let full = snapshot()
            for (left, right) in zip(incremental, full) where left != right {
                Issue.record("\(comment): \(left) after the edit, \(right) restyled whole",
                             sourceLocation: sourceLocation)
                return
            }
        }

        func style(at location: Int) -> NSParagraphStyle? {
            guard let storage = textView.textStorage, location < storage.length else { return nil }
            return storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle
        }

        /// Every continuation line of the item on the line holding `itemText`
        /// starts at that item's hanging indent.
        func expectContinuationsFollow(_ itemText: String, _ continued: [String], _ comment: String,
                                       sourceLocation: SourceLocation = #_sourceLocation) {
            let item = style(at: find(itemText))
            #expect(item != nil, "\(comment)", sourceLocation: sourceLocation)
            for line in continued {
                let style = style(at: find(line))
                #expect(style?.firstLineHeadIndent == item?.headIndent,
                        "\(comment): \(line) at \(String(describing: style?.firstLineHeadIndent)), item text at \(String(describing: item?.headIndent))",
                        sourceLocation: sourceLocation)
            }
        }
    }

    @Test("typing, Tab and Return keep the continuation lines under their item")
    func editsKeepTheIndent() {
        let editor = Editor("Intro\n\n- A bullet that\n  goes on\n  and on\n\nAfter\n")
        editor.expectContinuationsFollow("A bullet", ["goes on", "and on"], "opened")
        editor.type("x", at: editor.find("and on") + 4)
        editor.expectContinuationsFollow("A bullet", ["goes on", "and xon"], "typed in a continuation")
        // Tab on the item line nests it: a wider indent for all of its lines,
        // including the one two lines below that the edit's own scope misses.
        let before = editor.style(at: editor.find("A bullet"))?.headIndent
        editor.type("\t", at: editor.find("A bullet"))
        #expect(editor.textView.string.contains("\t- A bullet"))
        #expect(editor.style(at: editor.find("A bullet"))?.headIndent != before)
        editor.expectContinuationsFollow("A bullet", ["goes on", "and xon"], "indented with Tab")
        // Return at the end of a continuation line starts a plain line, which
        // continues the item lazily as soon as it has text.
        editor.type("\n", at: editor.find("and xon") + 7)
        editor.type("lazy", at: editor.find("and xon") + 8)
        editor.expectContinuationsFollow("A bullet", ["goes on", "and xon", "lazy"], "a lazy line typed")
    }

    @Test("a caret in a task's box moves its continuation lines with the revealed syntax")
    func caretRevealKeepsTheIndent() {
        let editor = Editor("Intro\n\n- [ ] A task that\n      goes on\n      and on\n\nAfter\n")
        editor.expectContinuationsFollow("A task", ["goes on", "and on"], "opened")
        let hidden = editor.style(at: editor.find("A task"))?.headIndent
        editor.textView.setSelectedRange(NSRange(location: editor.find("[ ]") + 1, length: 0))
        #expect(editor.style(at: editor.find("A task"))?.headIndent != hidden, "the box's syntax shows")
        editor.expectContinuationsFollow("A task", ["goes on", "and on"], "caret in the box")
        editor.textView.setSelectedRange(NSRange(location: editor.find("After"), length: 0))
        #expect(editor.style(at: editor.find("A task"))?.headIndent == hidden)
        editor.expectContinuationsFollow("A task", ["goes on", "and on"], "caret away again")
    }

    /// Enough lines that some sit past the lines next to any one edit.
    private static let leaving = "Intro\n\n- a item\n  b line\n  c line\n  d line\n  e line\n\nAfter\n"

    @Test("a blank line put in above continuation lines resets all of them")
    func blankLineLeavesTheList() {
        let editor = Editor(Self.leaving)
        editor.type("\n", at: editor.find("  b line"))
        #expect(editor.textView.string.contains("a item\n\n  b line"))
        editor.expectMatchesFullRestyle("blank line above b")
        #expect(editor.style(at: editor.find("d line"))?.headIndent == 0)
    }

    @Test("deleting the item's marker resets every line that continued it")
    func deletedMarkerLeavesTheList() {
        let editor = Editor(Self.leaving)
        editor.edit(NSRange(location: editor.find("- a item"), length: 2), "")
        #expect(editor.textView.string.contains("\na item\n  b line"))
        editor.expectMatchesFullRestyle("marker deleted")
        #expect(editor.style(at: editor.find("d line"))?.headIndent == 0)
    }

    @Test("a continuation line turned into a heading resets the lines below it")
    func headingSplitsTheList() {
        let editor = Editor(Self.leaving)
        editor.type("# ", at: editor.find("c line"))
        #expect(editor.textView.string.contains("  # c line"))
        editor.expectMatchesFullRestyle("heading in the middle")
        #expect(editor.style(at: editor.find("e line"))?.headIndent == 0)
    }

    @Test("continuation lines a typed fence takes into a code block are reset")
    func fenceTakesTheLinesIntoCode() {
        // The closing fence is a lazy continuation while nothing opens it.
        let editor = Editor("Intro\n\n- a item\n  b line\n  c line\n  d line\n  e line\n```\n\nAfter\n")
        editor.type("\n", at: editor.find("  b line"))
        editor.type("```", at: editor.find("  b line") - 1)
        #expect(editor.textView.string.contains("- a item\n```\n  b line"))
        let kinds = BlockParser.computeBlocks(editor.textView.string).map(\.kind)
        #expect(kinds == [.paragraph, .blank, .list, .fencedCode, .blank, .paragraph], "\(kinds)")
        editor.expectMatchesFullRestyle("fence typed above b")
        #expect(editor.textView.textStorage?.attribute(.listContinuationLine, at: editor.find("e line"),
                                                       effectiveRange: nil) == nil)
    }

    /// The owner's decision (emdee-app#109), not a bug: leaving a list with
    /// Return on an empty item removes its marker, and the next line typed
    /// there is a lazy continuation of the item above, as CommonMark reads it.
    @Test("text typed after leaving a list with Return joins the item above, by decision")
    func textAfterLeavingAListJoinsTheItem() {
        let editor = Editor("- a\n")
        editor.type("\n", at: 3)
        #expect(editor.textView.string == "- a\n- \n")
        editor.type("\n", at: 6)
        #expect(editor.textView.string == "- a\n\n")
        editor.type("Hello", at: editor.textView.selectedRange().location)
        #expect(editor.textView.string == "- a\nHello\n")
        let items = DocumentAST.parse(editor.textView.string).flatMap { block -> [ListItem] in
            if case .list(_, let items) = block { return items }
            return []
        }
        #expect(items.count == 1)
        #expect(items.first?.range == NSRange(location: 0, length: 10))
        editor.expectContinuationsFollow("- a", ["Hello"], "typed after leaving")
    }

    @Test("lines that leave a list as an HTML block are reset too")
    func htmlBlockLeavesTheList() {
        var configuration = MarkdownEditorConfiguration.default
        configuration.services = MarkdownEditorServices(htmlBlocks: InertHTMLBlockRenderer())
        let text = "Intro\n\n- a item\n  <span class=\"x\">\n  b line\n  c line\n  d line\n\nAfter\n"
        // A complete tag on its own line (type 7) doesn't interrupt the
        // item's text, so it is a continuation until a blank line comes.
        #expect(BlockParser.computeBlocks(text, registry: configuration.extensionRegistry).map(\.kind)
                == [.paragraph, .blank, .list, .blank, .paragraph])
        let editor = Editor(text, configuration: configuration)
        editor.type("\n", at: editor.find("  <span"))
        let kinds = BlockParser.computeBlocks(editor.textView.string, registry: configuration.extensionRegistry)
            .map(\.kind)
        #expect(kinds == [.paragraph, .blank, .list, .blank, .htmlBlock, .blank, .paragraph],
                "\(kinds) for \(editor.textView.string.debugDescription)")
        editor.expectMatchesFullRestyle("blank line above an HTML line")
        #expect(editor.style(at: editor.find("d line"))?.headIndent == 0)
    }
}

/// Turns HTML blocks on without drawing anything.
private struct InertHTMLBlockRenderer: HTMLBlockRenderer {
    let isEnabled = true

    @MainActor
    func makeView(for block: HTMLBlockContent, heightDidChange: @escaping @MainActor (CGFloat) -> Void) -> NSView {
        NSView()
    }

    @MainActor
    func update(_ view: NSView, for block: HTMLBlockContent) {}
}

/// What TextKit lays out: the continuation's first character sits where the
/// item's own wrapped lines start, under the item's text.
@Suite("List continuation layout")
@MainActor
struct ListContinuationLayoutTests {

    /// Narrow enough that every fixture's item line wraps.
    private func layOut(_ text: String, caret: Int) -> NativeTextView {
        let stack = HeightBehaviorStack(viewport: NSSize(width: 130, height: 800))
        let tv = stack.textView
        tv.string = text
        let bridge = tv.textLayoutManager.map { LayoutBridge($0) }
        tv.layoutBridge = bridge
        let (font, style) = TextStylingService.makeBaseFontAndStyle(
            fontName: "Helvetica", fontSize: 15, configuration: .default
        )
        TextStylingService.restyle(
            textView: tv,
            layoutBridge: bridge,
            paragraphCandidates: [NSRange(location: 0, length: (text as NSString).length)],
            baseFont: font,
            paragraphStyle: style,
            caretLocation: caret,
            activeTokenIndices: [],
            wikiLinkIDProvider: { _ in nil }
        )
        return tv
    }

    /// Each visual line, in layout order: the document offset of its first
    /// character and the x it is drawn at.
    private func lines(in tv: NSTextView) throws -> [(start: Int, x: CGFloat)] {
        let tlm = try #require(tv.textLayoutManager)
        let tcm = try #require(tlm.textContentManager)
        var result: [(Int, CGFloat)] = []
        tlm.enumerateTextLayoutFragments(from: tcm.documentRange.location, options: [.ensuresLayout]) { fragment in
            let paragraphStart = tcm.offset(from: tcm.documentRange.location, to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments where line.characterRange.length > 0 {
                // TextKit puts a first-line indent in the fragment's frame or
                // in the line's origin, depending on the paragraph: add both.
                let x = fragment.layoutFragmentFrame.minX + line.typographicBounds.minX
                    + line.locationForCharacter(at: line.characterRange.location).x
                result.append((paragraphStart + line.characterRange.location, x))
            }
            return true
        }
        return result
    }

    /// The x at which the character at `offset` is drawn.
    private func x(of offset: Int, in tv: NSTextView) throws -> CGFloat {
        let tlm = try #require(tv.textLayoutManager)
        let tcm = try #require(tlm.textContentManager)
        var result: CGFloat?
        tlm.enumerateTextLayoutFragments(from: tcm.documentRange.location, options: [.ensuresLayout]) { fragment in
            let paragraphStart = tcm.offset(from: tcm.documentRange.location, to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments {
                let local = offset - paragraphStart
                guard NSLocationInRange(local, line.characterRange) else { continue }
                result = fragment.layoutFragmentFrame.minX + line.typographicBounds.minX
                    + line.locationForCharacter(at: local).x
                return false
            }
            return true
        }
        return try #require(result)
    }

    /// A nested item indented with spaces starts its text after those spaces
    /// at their natural width, while its hanging indent counts a level per two
    /// spaces, so its wrapped lines (and its continuations) start right of its
    /// first line's text. That is the item line's own geometry, not this fix's.
    private static let wrapsRightOfItsText: Set<String> = ["spaced nested bullet"]

    @Test("the continuation starts where the item's wrapped lines do, in view and edit",
          arguments: ListContinuationStylingTests.fixtures.indices)
    func continuationStartsUnderTheText(_ index: Int) throws {
        let fixture = ListContinuationStylingTests.fixtures[index]
        let ns = fixture.text as NSString
        let continuation = ns.range(of: fixture.continued).location
        let lineStart = ns.lineRange(for: NSRange(location: continuation, length: 0)).location
        let itemLine = ns.lineRange(for: NSRange(location: lineStart - 1, length: 0))
        let items = DocumentAST.parse(fixture.text).flatMap { block -> [ListItem] in
            if case .list(_, let items) = block { return items }
            return []
        }
        let item = try #require(items.first { $0.firstLine == itemLine })
        for caret in [-1, continuation] {
            let tv = layOut(fixture.text, caret: caret)
            let wrapped = try #require(lines(in: tv).first {
                $0.start > item.contentRange.location && $0.start < NSMaxRange(itemLine)
            }, "\(fixture.name): the item line wraps")
            let continued = try x(of: continuation, in: tv)
            #expect(abs(continued - wrapped.x) < 0.25,
                    "\(fixture.name) caret \(caret): wrapped line at \(wrapped.x), continuation at \(continued)")
            guard !Self.wrapsRightOfItsText.contains(fixture.name) else { continue }
            // The hanging indent is measured with the font's string width,
            // which can differ from the laid-out marker by a fraction of a point.
            let text = try x(of: item.contentRange.location, in: tv)
            #expect(abs(continued - text) < 1,
                    "\(fixture.name) caret \(caret): text at \(text), continuation at \(continued)")
        }
    }
}
