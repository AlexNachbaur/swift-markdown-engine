//
//  ExternalEditsViewportTests.swift
//  MarkdownEngineTests
//
//  Another person's edits above and below what is on screen leave the same text
//  at the top of it, in view mode and while editing. In a window, off screen.
//

import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("External edits keep what is on screen", .serialized)
struct ExternalEditsViewportTests {

    private static let document: String = {
        var parts: [String] = []
        for index in 0..<400 {
            if index % 12 == 0 { parts.append("## Bed \(index / 12)") }
            parts.append("Paragraph \(index): the **ferns** along the north fence need dividing, and the *moss* between the stepping stones has spread toward the [[Shed|s-\(index)]].")
            if index % 25 == 3 { parts.append("- divide ferns\n- rake moss\n- [ ] order compost") }
            if index % 40 == 7 { parts.append("```swift\nlet bed = \(index)\n```") }
        }
        return parts.joined(separator: "\n\n") + "\n"
    }()

    @MainActor
    private final class Document {
        var text: String
        init(_ text: String) { self.text = text }
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for subview in view.subviews {
            if let found = descendant(type, in: subview) { return found }
        }
        return nil
    }

    /// The character at the top left of the visible text, and how far below the
    /// top its line starts.
    private func topCharacter(_ textView: NSTextView, _ scrollView: NSScrollView) throws -> (offset: Int, below: CGFloat) {
        let clip = scrollView.contentView
        let top = clip.bounds.minY + scrollView.contentInsets.top + 1
        let point = textView.convert(NSPoint(x: textView.textContainerOrigin.x + 2, y: top), from: clip)
        let offset = textView.characterIndexForInsertion(at: point)
        let layout = try #require(textView.textLayoutManager)
        let content = try #require(layout.textContentManager)
        let location = try #require(content.location(layout.documentRange.location, offsetBy: offset))
        var line = CGRect.null
        layout.enumerateTextSegments(in: NSTextRange(location: location), type: .standard, options: []) { _, frame, _, _ in
            line = frame
            return false
        }
        let lineTop = textView.rectInClipView(line.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)).minY
        return (offset, lineTop - (top - 1))
    }

    @Test("Fifty lines above and fifty below leave the same text at the top", arguments: [false, true])
    func linesAboveAndBelow(isEditable: Bool) async throws {
        _ = NSApplication.shared
        let document = Document(Self.document)
        let handle = MarkdownEditorHandle()
        let host = NSHostingView(rootView: NativeTextViewWrapper(
            text: Binding(get: { document.text }, set: { document.text = $0 }),
            isEditable: isEditable, handle: handle
        ))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let scrollView = try #require(descendant(NSScrollView.self, in: host))
        let textView = try #require(handle.textView)
        let coordinator = try #require(handle.coordinator)
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: (scrollView.documentView?.frame.height ?? 0) / 2))
        scrollView.reflectScrolledClipView(clip)
        try await Task.sleep(nanoseconds: 300_000_000)
        if isEditable {
            let caret = try topCharacter(textView, scrollView).offset + 40
            textView.setSelectedRange(NSRange(location: caret, length: 0))
        }
        let caret = textView.selectedRange()
        let before = try topCharacter(textView, scrollView)
        let rebuilds = coordinator.debugRebuildCount

        // Above: well before the top, where nothing is laid out on screen.
        var above = 0
        for line in 0..<50 {
            let text = "Remote line \(line) with **bold** and a [[Link|r-\(line)]]\n\n"
            let at = (handle.sourceText as NSString?)?.range(of: "Paragraph 40:").location ?? 0
            #expect(handle.applyExternalEdits([MarkdownSourceEdit(range: NSRange(location: at, length: 0), replacement: text)]) == .applied)
            above += (text.replacingOccurrences(of: "|r-\(line)", with: "") as NSString).length
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // Below: well after the bottom.
        for line in 0..<50 {
            let at = (handle.sourceText as NSString?)?.range(of: "Paragraph 380:").location ?? 0
            #expect(handle.applyExternalEdits([MarkdownSourceEdit(range: NSRange(location: at, length: 0), replacement: "Below \(line)\n\n")]) == .applied)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        let after = try topCharacter(textView, scrollView)
        #expect(after.offset == before.offset + above, "top character \(before.offset) became \(after.offset), \(above) put in above")
        #expect(abs(after.below - before.below) <= 1, "its line moved from \(before.below) to \(after.below)")
        if isEditable {
            #expect(textView.selectedRange() == NSRange(location: caret.location + above, length: 0))
        }
        #expect(coordinator.debugRebuildCount == rebuilds)
        #expect(document.text.hasSameUTF16(as: handle.sourceText ?? ""))
    }

    /// S9's timings, opt-in with `MDE_PERF=1`: a duration depends on the machine.
    /// Measured with optimization on, `MD_PERF=0 MDE_PERF=1 swift test -Xswiftc -O`
    /// (a release build leaves out the `DEBUG` members other tests read). The same
    /// edits typed locally are timed too, for comparison; only external ones are
    /// held to S9.
    @Test("A remote keystroke takes under 4 ms at p95 at 50,000 characters, 16 ms at 350,000",
          .enabled(if: ProcessInfo.processInfo.environment["MDE_PERF"] != nil),
          arguments: [(50_000, 4.0), (350_000, 16.0)])
    func timing(length: Int, limit: Double) async throws {
        _ = NSApplication.shared
        // Prose, with a link and some bold in one paragraph of four.
        var paragraphs: [String] = []
        var size = 0
        var index = 0
        while size < length {
            let paragraph = index % 12 == 0
                ? "## Section \(index)"
                : "Paragraph \(index) is ordinary prose about the garden: the ferns along the north fence need dividing before the frost, the moss between the stepping stones has spread toward the shed, and the compost wants turning"
                    + (index % 4 == 0
                        ? ", as the **notes** in [[Garden Log|g-\(index)]] say."
                        : ". Nothing else needs doing this week, though the gate still sticks in wet weather.")
            paragraphs.append(paragraph)
            size += (paragraph as NSString).length + 2
            index += 1
        }
        let document = Document(paragraphs.joined(separator: "\n\n"))
        let handle = MarkdownEditorHandle()
        let host = NSHostingView(rootView: NativeTextViewWrapper(
            text: Binding(get: { document.text }, set: { document.text = $0 }), handle: handle))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let textView = try #require(handle.textView)
        textView.setSelectedRange(NSRange(location: 2_000, length: 0))

        var state: UInt64 = 9
        func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(max(1, bound)))
        }
        /// 300 keystrokes at random places, a third of them deletions: p50 and p95, in ms.
        func time(local: Bool) async throws -> (p50: Double, p95: Double) {
            var durations: [Double] = []
            for step in 0..<300 {
                let source = (handle.sourceText ?? "") as NSString
                let at = source.rangeOfComposedCharacterSequence(at: next(source.length - 1)).location
                let edit = step % 3 == 0
                    ? MarkdownSourceEdit(range: source.rangeOfComposedCharacterSequence(at: at), replacement: "")
                    : MarkdownSourceEdit(range: NSRange(location: at, length: 0), replacement: ["a", " ", "é", "\n"][next(4)])
                let display = handle.displayRange(forSourceRange: edit.range) ?? edit.range
                if local { textView.setSelectedRange(display) }
                let start = DispatchTime.now().uptimeNanoseconds
                if local {
                    textView.insertText(edit.replacement, replacementRange: display)
                } else {
                    #expect(handle.applyExternalEdits([edit]) == .applied)
                }
                durations.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                if step % 10 == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
            }
            let sorted = durations.sorted()
            return (sorted[sorted.count / 2], sorted[sorted.count * 95 / 100])
        }
        let external = try await time(local: false)
        let typed = try await time(local: true)
        print("S9 \(length) characters: external p50 \(external.p50) ms, p95 \(external.p95) ms;"
            + " typed p50 \(typed.p50) ms, p95 \(typed.p95) ms")
        #expect(external.p95 < limit)
    }
}
