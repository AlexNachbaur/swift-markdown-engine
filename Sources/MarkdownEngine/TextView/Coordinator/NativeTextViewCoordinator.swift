//
//  NativeTextViewCoordinator.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//

// Keeps the editor in sync while you type, updating formatting, selections,
// links, and other editing behavior in one place.
import AppKit
import SwiftUI

/// `NSTextViewDelegate` that bridges ``NativeTextViewWrapper`` and the
/// underlying `NSTextView`.
///
/// The coordinator is created automatically by SwiftUI; embedders never
/// construct one directly. Behaviors that don't fit in the main file live
/// in extensions (Autocorrect, CodeBlocks, ExternalEdits, Find, InlineSelection,
/// Notifications, Restyling, TextDelegate, WritingTools).
public final class NativeTextViewCoordinator: NSObject, NSTextViewDelegate {
    var documentId: String?
    /// Remembered scroll offset (`bounds.origin.y`) per `documentId` — saved on
    /// switch-away, restored on switch-back. Dies with the coordinator, so an
    /// embedder that unmounts the editor supplies the two closures below instead.
    var scrollOffsets: [String: CGFloat] = [:]
    /// Embedder-owned scroll memory that outlives this coordinator. `persist` is
    /// also called from `dismantleNSView`; `restore` returning nil opens at top.
    var onPersistScrollOffset: ((String, CGFloat) -> Void)?
    var restoreScrollOffset: ((String) -> CGFloat?)?
    /// documentId whose remembered offset still has to be applied, and how many
    /// update passes it may keep trying. A remount is not a switch (SwiftUI seeds
    /// `documentId` in `makeCoordinator`) and its first pass still carries the
    /// embedder's empty buffer, so the offset can only land on a later pass. The
    /// budget bounds it: a document that really got shorter must not keep yanking.
    var pendingScrollRestoreDocumentId: String?
    var pendingScrollRestoreAttempts = 0
    /// Set when a pass keeps the restore for the next one: how long it may still
    /// fire. The pass budget is not a time bound, passes only tick when one happens.
    var pendingScrollRestoreDeadline: Date?
    /// Per-`documentId` undo manager. AppKit reuses a single `NSTextView` across
    /// all open documents, so its built-in (view-wide) undo manager would mix
    /// files together. Keying a manager on the current document gives each file
    /// its own undo stack that survives switching away and back. Vended through
    /// the `undoManager(for:)` delegate method; kept for the most recent documents
    /// (`retainUndo(for:)`).
    var undoManagers: [String: UndoManager] = [:]
    /// The embedder's undo manager (E-4), vended in place of `undoManagers`: the
    /// text view registers nothing in it and the engine never clears it.
    var embedderUndoManager: UndoManager?
    /// Documents whose undo stacks are kept, most recent last.
    var undoRecency: [String] = []
    /// The text each document's undo stack was recorded on, from the moment the
    /// engine replaces the view's text from outside (a switch, a rebuild from the
    /// binding, parking) until the stack is used again (`validateUndoBaseline`).
    var undoBaselines: [String: String] = [:]
    /// Where the selection was when a document was last left (a switch away,
    /// parking), with the text it was in. Put back when that text is shown again:
    /// a rebuild leaves the caret at the end, and the next keystroke went there.
    /// Kept and dropped with the undo stacks.
    var leftSelections: [String: (range: NSRange, text: String)] = [:]
    /// The key this editor parks under (`NativeTextViewWrapper.parkingKey`).
    var parkingKey: String?
    /// How many documents keep their undo stacks. By recency, never by the
    /// embedder's open tabs: a tab that switches to another file left the first
    /// file's stack behind, and ⌘Z did nothing on the way back.
    static let undoRetainedDocumentCount = 10
    /// Marks `documentId`'s undo stack as just used and drops the least recent
    /// stacks past `undoRetainedDocumentCount`.
    func retainUndo(for documentId: String) {
        undoRecency.removeAll { $0 == documentId }
        undoRecency.append(documentId)
        while undoRecency.count > Self.undoRetainedDocumentCount {
            let evicted = undoRecency.removeFirst()
            undoManagers[evicted]?.removeAllActions()
            undoManagers.removeValue(forKey: evicted)
            undoBaselines.removeValue(forKey: evicted)
            leftSelections.removeValue(forKey: evicted)
        }
    }

    /// Remembers the selection of the document being left. `lastSyncedText` is
    /// still its text here.
    func noteSelection(for documentId: String?, in textView: NSTextView) {
        guard let documentId else { return }
        leftSelections[documentId] = (textView.selectedRange(), lastSyncedText)
    }

    /// The selection to put back while `documentId` is rebuilt from `text`: only
    /// into the text it was left with. A switch's first pass can carry another
    /// document's text and a remount's an empty buffer; those keep it for later.
    func selectionToRestore(for documentId: String, text: String) -> NSRange? {
        guard let left = leftSelections[documentId], left.text.hasSameUTF16(as: text) else { return nil }
        leftSelections[documentId] = nil
        return left.range
    }

    /// A parked editor comes back under a new SwiftUI view: its bindings still
    /// belong to the view that was removed, and text written there is lost.
    func rebind(text: Binding<String>, isWikiLinkActive: Binding<Bool>) {
        _text = text
        _isWikiLinkActive = isWikiLinkActive
    }

    /// Records the text `documentId`'s undo stack was recorded on. The first
    /// replacement after the last edit counts; later ones keep it.
    func noteUndoBaseline(for documentId: String?, text: String) {
        let key = documentId ?? "__default__"
        if undoBaselines[key] == nil { undoBaselines[key] = text }
    }

    /// Undo for `textView`: the embedder's `manager` (E-4), in which AppKit then
    /// registers nothing, or, when nil, the engine's own per document. A switch
    /// clears the shown document's own stack: while the embedder's was in use, its
    /// text changed without it, so its ranges would undo the wrong text. Other
    /// documents' stacks keep theirs.
    func useUndoManager(_ manager: UndoManager?, for textView: NSTextView) {
        if embedderUndoManager !== manager {
            let key = documentId ?? "__default__"
            undoManagers[key]?.removeAllActions()
            undoBaselines[key] = nil
        }
        embedderUndoManager = manager
        textView.allowsUndo = manager == nil
    }

    /// Before the stack is used again (⌘Z, ⇧⌘Z, the next edit): drop it if the
    /// text was replaced from outside since it was recorded. AppKit's undo
    /// replays ranges, and over other text they corrupt it.
    func validateUndoBaseline(_ textView: NSTextView) {
        let key = documentId ?? "__default__"
        guard let baseline = undoBaselines.removeValue(forKey: key) else { return }
        if !textView.string.hasSameUTF16(as: baseline) { undoManagers[key]?.removeAllActions() }
    }

    @Binding var text: String
    @Binding var isWikiLinkActive: Bool
    var isFocused: Binding<Bool>?
    var fontName: String
    var fontSize: CGFloat
    var configuration: MarkdownEditorConfiguration = .default {
        didSet {
            subscribeToBusNotifications(replacing: oldValue.services.bus)
            subscribeToAppearanceNotification()
            // Precompiled registry for the per-keystroke parse path — deriving
            // it from the configuration on every keystroke would rebuild the
            // delimiter arrays + fingerprint string each time.
            cachedExtensionRegistry = configuration.extensionRegistry
        }
    }
    /// Memoized `configuration.extensionRegistry` (see didSet).
    var cachedExtensionRegistry: ExtensionRegistry = .empty
    /// Last `EmbeddedImageProvider.fingerprint()` value we've reflected in
    /// the textView's attributes. We cache it here because embedders that
    /// MUTATE the same provider over time (async URL fetches, etc.) would
    /// otherwise fool the wrapper's "did the embedder hand us a new
    /// fingerprint" check — re-reading the same object twice always
    /// returns the current value, regardless of when state changed.
    var lastImageFingerprint: AnyHashable?
    var lastWikiFingerprint: AnyHashable?
    /// Last HTML-block renderer state reflected in the text view: whether it is
    /// enabled, and its `fingerprint()`. See `MarkdownEditorServices.htmlBlockFingerprint`.
    var lastHTMLBlockFingerprint: AnyHashable?
    private var busObservers: [NSObjectProtocol] = []
    private var registeredAppearanceObserverName: Notification.Name?
    weak var textView: NSTextView? {
        didSet { if textView !== oldValue { observeTextStorage() } }
    }
    let sourceEdits = SourceEditTracker()
    private var textStorageObserver: NSObjectProtocol?
    private var undoObservers: [NSObjectProtocol] = []
    /// The scroll view's bounds and frame observers, removed with the editor.
    var viewportObservers: [NSObjectProtocol] = []
    private(set) weak var handle: MarkdownEditorHandle?
    private var isBindingWriteQueued = false
    /// The text was changed without being styled, by a Writing Tools session.
    var needsRebuildAfterWrite = false
    /// Whether the editor holds edits the binding doesn't have yet.
    var hasUnsyncedEdits: Bool { isBindingWriteQueued && !lastComputedStorage.hasSameUTF16(as: lastSyncedText) }
    /// Owns the scroll-away header (build, content refresh, collapse/expand,
    /// teardown). Created on first reconcile with a non-nil header.
    var headerController: ScrollingHeaderController?
    var layoutBridge: LayoutBridge?
    var layoutDelegate: MarkdownLayoutManagerDelegate?
    var onLinkClick: ((String) -> Void)?
    var onCaretRectChange: ((CGRect) -> Void)?
    var onTextMutation: ((MarkdownTextMutation) -> Void)?
    var onSourceChange: ((MarkdownSourceChange) -> Void)?
    /// Embedder hook to build the right-click menu (the engine ships none). Gets the
    /// default menu + current selection range, returns the menu to show.
    var onBuildContextMenu: ((NSMenu, NSRange) -> NSMenu)?
    var onInlineSelectionChange: ((InlineSelectionState?) -> Void)?
    var onInlinePreviewKey: ((InlinePreviewKey) -> Bool)?
    /// Directive autocomplete: published whenever the caret's completion
    /// context changes, `nil` to dismiss. Detection and commit live in
    /// `NativeTextViewCoordinator+Directives.swift`.
    var onDirectiveCompletion: ((DirectiveCompletionContext?) -> Void)?
    /// True while a completion context is published — the signal
    /// `doCommandBy` uses to route ↑/↓/↵/Esc to the embedder's picker.
    var isDirectiveCompletionActive: Bool = false
    var lastAppliedDirectiveCompletionID: UUID?
    var onCodeBlockSelectionChange: (([CodeBlockSelection]) -> Void)?
    var didInitialFormatting: Bool = false
    /// One-shot guard so `updateCodeBlockSelection` only forces a full-document layout once per document.
    var didEnsureLayoutForCurrentDocument: Bool = false
    /// True only while `rebuildTextStorageAndStyle` runs. Assigning `textView.string`
    /// and transferring the styled string both re-enter `textViewDidChangeSelection`
    /// synchronously; the rebuild already produces the full styling + selection state,
    /// so that re-entrant pass is pure waste (measured 71ms on a 346k note). Mirrors
    /// the `didEnsureLayoutForCurrentDocument` suppression pattern.
    var isRebuildingDocument = false
    var lastSyncedText: String
    var isProgrammaticEdit: Bool = false
    /// Edits made elsewhere are going in; see `+ExternalEdits`. They aren't reported.
    var isApplyingExternalEdits = false
    /// `onSourceChange` is being called. The change around it may not be over: a
    /// smart-input edit places the caret after it reports.
    var isReportingSourceChange = false
    /// What an external edit going in changes in the display text that
    /// `wikiLinkMetadata` is in, until the metadata is taken for the new text.
    var externalDisplayEdit: DisplayEditRegion?
    var isWritingToolsActive: Bool = false
    weak var wtChildWindow: NSWindow?
    var wtInitialChildOrigin: CGPoint?
    var wtInitialSelectionRange: NSRange?
    enum WTMode { case unknown, proofread, rewrite }
    var wtDetectedMode: WTMode = .unknown
    var wtUndoObserverTokens: [NSObjectProtocol] = []
    var wtPostUndoSnapshot: String?
    /// A document switch waiting for a streaming Writing Tools session to settle.
    var deferredNodeSwitch: (() -> Void)?
    var deferredNodeSwitchTimer: Timer?
    var lastAppliedInlineReplacementID: UUID?
    var activeTokenIndices: Set<Int> = []
    var previousActiveTokenIndices: Set<Int> = []
    var wikiLinkMetadata: [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata] = [:] {
        didSet { markWikiLinkMetadataCurrent() }
    }
    /// The display text `wikiLinkMetadata`'s positions are in. During a composition or a
    /// Writing Tools session the text moves on without it.
    private var wikiLinkMetadataText = ""
    var previousBacktickCount: Int = 0
    /// Backtick census baseline captured in shouldChangeTextIn: the pre-edit
    /// window count around the proposed edit, so textDidChange can update the
    /// census from the edited window alone instead of rescanning the document.
    var pendingBacktickWindow: (location: Int, oldLength: Int, oldCount: Int)?
    /// Whether the PRE-edit text around the pending edit touched a registered
    /// extension block fence — captured in shouldChangeTextIn so a DELETED
    /// fence still forces the full restyle in textDidChange.
    var pendingExtFenceTouched = false
    /// Set in shouldChangeTextIn when an edit changes list-leading syntax or a
    /// line break, which can shift every following ordered number; consumed
    /// once in textDidChange to restyle the affected ordered run.
    var pendingListStructureEdit = false
    /// Set when the storage mutated without the census bookkeeping seeing it
    /// (IME composition) — forces the next census back to a full scan.
    var backtickCensusNeedsRescan = false
    /// DEBUG-only sampling counter for verifying the incremental census.
    var backtickVerifyCounter: UInt = 0
    /// Incremental parse state for this editor (buffer + blocks + tokens
    /// evolve together under the edit descriptor).
    let parseState = DocumentParseState()
    /// Monotonic stamp for fresh ParsedDocument builds (see ParsedDocument.version).
    var parsedDocumentVersion: UInt64 = 0
    /// Single-slot memo for computeActiveTokenIndices — it runs up to three
    /// times per keystroke on identical inputs (pre-edit ask, selection
    /// change, textDidChange). Pure function of (version, selection, suppressed).
    var activeTokenMemo: (version: UInt64, selection: NSRange, suppressed: Bool, result: Set<Int>)?

    /// Display-text length after the previous textDidChange — yields the edit's
    /// length delta without retaining the previous text.
    var previousDisplayLength: Int = -1
    /// Storage form computed by the previous wiki sync, kept synchronously
    /// (unlike `lastSyncedText`, which updates via async dispatch and can lag a
    /// keystroke). This is the splice base for the incremental path.
    var lastComputedStorage: String = ""
    /// DEBUG-only sampling counter for verifying splices against full rebuilds.
    var wikiVerifyCounter: UInt = 0

    var pendingEditedRange: NSRange? = nil
    /// Exact pre-edit descriptor paired with `pendingEditedRange`. It is
    /// published only when one accepted proposal produces the change event.
    var pendingTextMutation: MarkdownTextMutation?
    /// Proposed-edit cycles since the last completed textDidChange. Exactly 1
    /// means the hoisted editedRange/lengthDelta describe a single tracked
    /// edit and incremental fast paths may trust them.
    var pendingEditCount = 0
#if DEBUG
    /// Diagnostic: whether the last completed textDidChange ran with a
    /// trusted single-edit descriptor (fast paths). Read by tests.
    var debugLastEditWasTrusted: Bool? = nil
    /// Diagnostic: how many times the whole text was rebuilt. Read by tests.
    var debugRebuildCount = 0
#endif
    var pendingPreEditActiveTokenIndices: Set<Int>? = nil
    var previousCaretLocation: Int? = nil
    /// Full previous selection — selection-revealed task syntax needs to know
    /// when the selection SPAN changed, not just its location (shift-extends
    /// keep the anchor put while newly covering lines).
    var previousSelectedRange: NSRange? = nil
    /// Drag-select suppressed a restyle; replayed on the next non-drag selection change.
    var needsRestyleAfterDrag = false
    /// Caret color resolved at the last selection change (an extension span can
    /// invert the ink under the caret). `updateNSView` re-applies it instead of
    /// resetting to `theme.bodyText`, which would stomp it on any SwiftUI pass;
    /// nil = no span, use the theme.
    var resolvedCaretColor: NSColor?

    private var focusReportGeneration = 0

    /// Defer binding writes out of SwiftUI view updates, retaining the binding
    /// through teardown. A newer responder transition supersedes a queued one.
    func reportFocusChange(_ focused: Bool) {
        focusReportGeneration &+= 1
        let generation = focusReportGeneration
        guard let isFocused else { return }
        DispatchQueue.main.async { [self] in
            guard focusReportGeneration == generation,
                  isFocused.wrappedValue != focused else { return }
            isFocused.wrappedValue = focused
        }
    }

    var cachedCodeBlockTokens: [(index: Int, token: MarkdownToken)] = []
    /// Dedupe key of the last emitted code-block selections — identical
    /// (parse version, scroll, width, active-code set) means identical output,
    /// so the second per-keystroke invocation can skip the geometry work.
    var lastCodeSelKey: (UInt64, CGFloat, CGFloat, Set<Int>)?
    var cachedParsedText: String?
    var cachedParsedDocument: ParsedDocument?
    /// Monotonic edit counter: bumped whenever the text storage can have
    /// changed. Lets `parsedDocument` return cache hits in O(1) instead of an
    /// O(doc) string compare. Any code that mutates the storage directly
    /// (bypassing shouldChangeText/textDidChange) must bump this.
    var parseGeneration: UInt64 = 0
    var cachedParseGeneration: UInt64 = .max
    var cachedParsedLength: Int = -1
    // Skip spellcheck property setters when the state wouldn't change.
    var cachedSpellingDisabled: Bool?

    // Mirrors the user's last-known preference for each spell/grammar toggle.
    // `updateAutocorrectSettings` reads these when restoring outside a
    // suppress zone, so caret movement no longer clobbers a manual "off".
    var userPrefersContinuousSpellChecking: Bool = true
    var userPrefersGrammarChecking: Bool = true
    var userPrefersAutomaticSpellingCorrection: Bool = true
    var userPrefersAutomaticQuoteSubstitution: Bool = true

    /// Fires after the user toggles a spell/grammar/auto-correction menu item.
    /// Embedders persist the returned policy (e.g. to `UserDefaults`) and feed
    /// it back via ``MarkdownEditorConfiguration/spellChecking`` on next launch.
    var onSpellCheckingPolicyChanged: ((SpellCheckingPolicy) -> Void)?

    var currentSpellCheckingPolicy: SpellCheckingPolicy {
        SpellCheckingPolicy(
            continuousSpellChecking: userPrefersContinuousSpellChecking,
            grammarChecking: userPrefersGrammarChecking,
            automaticSpellingCorrection: userPrefersAutomaticSpellingCorrection,
            automaticQuoteSubstitution: userPrefersAutomaticQuoteSubstitution
        )
    }

    /// Called from ``NativeTextView`` toggle overrides after `super` flips the
    /// underlying property. Snapshots the text view's state, refreshes the
    /// cache so the next caret move doesn't immediately overwrite it, and
    /// notifies the embedder.
    func didToggleSpellCheckingPolicy(textView: NSTextView) {
        userPrefersContinuousSpellChecking = textView.isContinuousSpellCheckingEnabled
        userPrefersGrammarChecking = textView.isGrammarCheckingEnabled
        userPrefersAutomaticSpellingCorrection = textView.isAutomaticSpellingCorrectionEnabled
        userPrefersAutomaticQuoteSubstitution = textView.isAutomaticQuoteSubstitutionEnabled
        // Invalidate the "didn't change" short-circuit so the next selection
        // update re-applies the preferences cleanly.
        cachedSpellingDisabled = nil
        onSpellCheckingPolicyChanged?(currentSpellCheckingPolicy)
    }

    struct ParsedDocument {
        let tokens: [MarkdownToken]
        /// The block list the tokens were derived from — handed to the restyle
        /// so DocumentAST.parse consumes it instead of re-deriving blocks
        /// (full buffer re-extraction + memcmp per keystroke).
        let blocks: [Block]
        let codeTokens: [MarkdownToken]
        let latexTokens: [MarkdownToken]
        let blockLatexTokens: [MarkdownToken]
        let wikiLinkTokens: [MarkdownToken]
        let imageEmbedTokens: [MarkdownToken]
        let tableTokens: [MarkdownToken]
        /// Standalone table paragraphs, computed once with the parse instead
        /// of rediscovering them from every attributed run on each resize.
        let tableParagraphRanges: [NSRange]
        /// Code-block tokens with their index into `tokens` (active-token
        /// checks need the original index) — collected in the same single
        /// classification pass instead of a per-call full-token filter.
        let codeBlockTokensWithIndices: [(index: Int, token: MarkdownToken)]
        /// Per-kind indexed token arrays for the styler's NSImage passes, built
        /// in the same single classification pass so the passes iterate small
        /// scope-sliced arrays instead of walking every document token.
        let classified: MarkdownStyler.ClassifiedStyleTokens
        /// Bumped only when a FRESH parse builds this document — cache-hit
        /// returns share the version, so (version, selection, suppressed) is
        /// an exact memo key for pure derivations like active-token indices.
        let version: UInt64
    }

    enum InlineTokenContext {
        case wikiLink(token: MarkdownToken)
        case imageEmbed(token: MarkdownToken)

        var token: MarkdownToken {
            switch self {
            case .wikiLink(let token), .imageEmbed(let token):
                return token
            }
        }

        var selectionKind: InlineSelectionKind {
            switch self {
            case .wikiLink:
                return .wikiLink
            case .imageEmbed:
                return .imageEmbed
            }
        }
    }

    var isImageEmbedActive: Bool = false

    // Inline selection geometry, image-embed activation, and inline-token
    // detection live in `NativeTextViewCoordinator+InlineSelection.swift`.

    init(text: Binding<String>,
         fontName: String,
         fontSize: CGFloat,
         isWikiLinkActive: Binding<Bool>,
         onLinkClick: ((String) -> Void)?,
         onInlineSelectionChange: ((InlineSelectionState?) -> Void)?) {
        _text = text
        self.fontName = fontName
        self.fontSize = fontSize
        _isWikiLinkActive = isWikiLinkActive
        self.onLinkClick = onLinkClick
        self.onCaretRectChange = nil
        self.onInlineSelectionChange = onInlineSelectionChange
        self.lastSyncedText = text.wrappedValue
        super.init()
        // Init + didSet share this helper so the observer tracks whichever service is current.
        subscribeToAppearanceNotification()
    }

    /// (Re)register the syntax-highlighter appearance observer; idempotent and unsubscribes on nil.
    private func subscribeToAppearanceNotification() {
        let target = configuration.services.syntaxHighlighter.appearanceDidChangeNotification
        if registeredAppearanceObserverName == target { return }
        if let current = registeredAppearanceObserverName {
            NotificationCenter.default.removeObserver(self, name: current, object: nil)
        }
        registeredAppearanceObserverName = nil
        guard let name = target else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChange(_:)),
            name: name,
            object: nil
        )
        registeredAppearanceObserverName = name
    }

    /// Subscribe to whichever bus notification names the current configuration
    /// supplies. Removes any previous subscriptions first so that swapping
    /// configurations at runtime doesn't double-fire handlers.
    private func subscribeToBusNotifications(replacing previous: MarkdownEditorBus) {
        busObservers.forEach(NotificationCenter.default.removeObserver(_:))
        busObservers.removeAll(keepingCapacity: true)

        let bus = configuration.services.bus
        let center = NotificationCenter.default

        if let name = bus.applyBoldRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleBoldNotification(notification)
            })
        }
        if let name = bus.applyItalicRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleItalicNotification(notification)
            })
        }
        if let name = bus.applyHeadingRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleHeadingNotification(notification)
            })
        }
        if let name = bus.applyHighlightRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleHighlightNotification(notification)
            })
        }
        if let name = bus.applyStrikethroughRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleStrikethroughNotification(notification)
            })
        }
        if let name = bus.applyInlineCodeRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleInlineCodeNotification(notification)
            })
        }
        if let name = bus.applyBlockquoteRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleBlockquoteNotification(notification)
            })
        }
        if let name = bus.applyUnorderedListRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleUnorderedListNotification(notification)
            })
        }
        if let name = bus.applyOrderedListRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleOrderedListNotification(notification)
            })
        }
        if let name = bus.applyLinkRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleLinkNotification(notification)
            })
        }
        if let name = bus.applyCodeBlockRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleCodeBlockNotification(notification)
            })
        }
        if let name = bus.applyHorizontalRuleRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleHorizontalRuleNotification(notification)
            })
        }
        if let name = bus.applyImageRequest {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleImageNotification(notification)
            })
        }
        if let name = bus.findScrollToRange {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleFindScrollToRange(notification)
            })
        }
        if let name = bus.findClearHighlights {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleFindClearHighlights(notification)
            })
        }
        if let name = bus.findQuery {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleFindQuery(notification)
            })
        }
        if let name = bus.replaceCurrent {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleReplaceCurrent(notification)
            })
        }
        if let name = bus.replaceAll {
            busObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                self?.handleReplaceAll(notification)
            })
        }
    }

    // Find-in-document highlight handlers live in
    // `NativeTextViewCoordinator+Find.swift`.

    /// Four passes: a remount needs two (empty buffer, then the real content) and
    /// the header's hosting view can still resolve its height after that.
    func armScrollRestore(for documentId: String) {
        pendingScrollRestoreDocumentId = documentId
        pendingScrollRestoreAttempts = 4
        pendingScrollRestoreDeadline = nil
    }

    /// Drops a restore that was kept for a later pass which never came. Without
    /// it a much later, unrelated pass would scroll the reader away, and teardown
    /// would keep refusing to save their position.
    func dropStaleScrollRestore() {
        guard let deadline = pendingScrollRestoreDeadline, Date() > deadline else { return }
        pendingScrollRestoreDocumentId = nil
        pendingScrollRestoreDeadline = nil
    }

    func wikiLinkID(for range: NSRange) -> String? {
        wikiLinkMetadata[WikiLinkService.RangeKey(range)]?.id
    }

    /// Takes the text view's text as the one `wikiLinkMetadata` is in.
    func markWikiLinkMetadataCurrent() {
        wikiLinkMetadataText = textView?.string ?? ""
        externalDisplayEdit = nil
    }

    /// `wikiLinkMetadata` with its links where they are in `displayText`, for their ids.
    /// A link in what changed is left out: only its own name can say which it is. The
    /// texts are compared rather than the edited range trusted, which reaches the end
    /// of the paragraph for some input methods. An external edit says what it changed
    /// (`externalDisplayEdit`): where text repeats, comparing can find another place.
    func wikiLinkMetadata(in displayText: String) -> [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata] {
        let told = externalDisplayEdit.flatMap {
            (wikiLinkMetadataText as NSString).length + $0.delta == (displayText as NSString).length ? $0 : nil
        }
        // Not `hasSameUTF16`: on the text storage's string that took 2 ms a keystroke.
        let changed = told ?? DisplayEditRegion.between(wikiLinkMetadataText, displayText)
        guard changed.oldLength > 0 || changed.newLength > 0 else { return wikiLinkMetadata }
        var moved: [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata] = [:]
        moved.reserveCapacity(wikiLinkMetadata.count)
        for (key, metadata) in wikiLinkMetadata {
            if let range = changed.moved(NSRange(location: key.location, length: key.length)) {
                moved[WikiLinkService.RangeKey(range)] = metadata
            }
        }
        return moved
    }

    /// Each link's id for a restyle of `storage`: the one recorded where the link is
    /// now, or else the one its name carries. By the recorded positions alone, a
    /// restyle during a composition erased the id from the text.
    func wikiLinkIDProvider(for storage: NSTextStorage?) -> (NSRange) -> String? {
        let metadata = storage.map { wikiLinkMetadata(in: $0.string) } ?? [:]
        return { range in
            if let known = metadata[WikiLinkService.RangeKey(range)] { return known.id }
            guard let storage else { return nil }
            return WikiLinkService.carriedID(ofLinkAt: range, in: storage)
        }
    }

    func storageRange(forDisplayRange range: NSRange) -> NSRange? {
        wikiLinkMetadata[WikiLinkService.RangeKey(range)]?.storageRange
    }

    func storageRange(containingDisplayLocation location: Int) -> NSRange? {
        for (key, value) in wikiLinkMetadata {
            let displayRange = NSRange(location: key.location, length: key.length)
            if NSLocationInRange(location, displayRange) {
                return value.storageRange
            }
        }
        return nil
    }

    /// Every character change passes here, whichever path made it.
    private func observeTextStorage() {
        if let textStorageObserver { NotificationCenter.default.removeObserver(textStorageObserver) }
        textStorageObserver = nil
        undoObservers.forEach(NotificationCenter.default.removeObserver(_:))
        undoObservers = [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                self?.finishUndo(by: notification.object as? UndoManager)
            }
        }
        guard let storage = textView?.textStorage else { return }
        textStorageObserver = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { [weak self] notification in
            guard let storage = notification.object as? NSTextStorage,
                  storage.editedMask.contains(.editedCharacters) else { return }
            // TextKit 2's undo replays its edits without `shouldChangeText`, so a parse
            // cached partway through one, at the final length, read as current.
            self?.parseGeneration &+= 1
            self?.sourceEdits.noteStorageEdit(
                editedRange: storage.editedRange, changeInLength: storage.changeInLength)
        }
    }

    /// With TextKit 2, AppKit's undo and redo change the text without asking
    /// `shouldChangeText` or calling `didChangeText` (measured on 26.6.2; TextKit 1
    /// does both), so the binding and the styling would miss it.
    private func finishUndo(by manager: UndoManager?) {
        guard let manager, let textView, manager === textView.undoManager,
              let edit = sourceEdits.unreportedDisplayEdit,
              !textView.hasMarkedText(), !isWritingToolsActive, !isRebuildingDocument else { return }
        pendingEditedRange = edit.range
        pendingTextMutation = nil
        // Not one tracked edit, so the fast paths that trust one stay off, and what
        // the text was before the undo is gone: restyle as if it held the most.
        pendingEditCount = 0
        pendingListStructureEdit = true
        pendingExtFenceTouched = !cachedExtensionRegistry.blockEntries.isEmpty
        backtickCensusNeedsRescan = true
        textView.didChangeText()
    }

    /// Writes the source text to the binding after the current event. The text is
    /// read when the write happens, so edits made until then are in it, and a text
    /// the binding handed over in the meantime isn't overwritten with an older one.
    func queueBindingWrite() {
        guard !isBindingWriteQueued, !lastComputedStorage.hasSameUTF16(as: lastSyncedText) else { return }
        isBindingWriteQueued = true
        let target = documentId
        DispatchQueue.main.async {
            self.isBindingWriteQueued = false
            guard self.bindingFollows(target) else {
                // Another document's edits found this write in their way.
                if target != self.documentId { self.queueBindingWrite() }
                return
            }
            let needsRebuild = self.needsRebuildAfterWrite
            self.needsRebuildAfterWrite = false
            guard !self.lastComputedStorage.hasSameUTF16(as: self.lastSyncedText) else { return }
            if needsRebuild { self.didInitialFormatting = false }
            self.lastSyncedText = self.lastComputedStorage
            self.text = self.lastComputedStorage
        }
    }

    /// Reports what led from the last reported source text to ``lastComputedStorage``,
    /// if anything.
    func reportSourceChange(origin: MarkdownSourceChange.Origin) {
        // Whatever held external edits back may have ended with this change.
        defer { MainActor.assumeIsolated { handle?.checkExternalEditsReady() } }
        let metadata = configuration.rawSourceMode ? [:] : wikiLinkMetadata
        guard bindingFollows(documentId) else {
            // What the binding won't get isn't reported either.
            sourceEdits.reset(
                source: lastComputedStorage, metadata: metadata, documentId: sourceEdits.documentId)
            return
        }
        let isStart = sourceEdits.source == nil || sourceEdits.documentId != documentId
        guard let onSourceChange else {
            sourceEdits.reset(source: lastComputedStorage, metadata: metadata, documentId: documentId)
            return
        }
        if isStart { sourceEdits.reset(source: "", metadata: [:], documentId: documentId) }
        let edits = sourceEdits.takeEdits(to: lastComputedStorage, metadata: metadata)
        if isStart || !edits.isEmpty {
            isReportingSourceChange = true
            defer { isReportingSourceChange = false }
            onSourceChange(MarkdownSourceChange(edits: edits, origin: isStart ? .start : origin))
        }
    }

    /// Reports the text a mounted editor already has, to a first handler.
    func reportSourceStart() {
        guard sourceEdits.source != nil else { return }
        sourceEdits.forget()
        reportSourceChange(origin: .start)
    }

    @MainActor
    func attach(_ handle: MarkdownEditorHandle?) {
        if self.handle !== handle { self.handle?.detach(from: self) }
        self.handle = handle
        handle?.attach(to: self)
    }

    /// The map between display and source offsets, unless an edit is still unfinished.
    var settledWikiLinkMap: WikiLinkOffsetMap? {
        guard sourceEdits.source != nil, !sourceEdits.hasUnreportedEdits,
              textView?.hasMarkedText() != true else { return nil }
        // A Writing Tools session holds the text until it ends, unless its result
        // has landed (a panel result), which is reported at once.
        if isWritingToolsActive, textView.map(writingToolsEditIsFinal) != true { return nil }
        return sourceEdits.linkMap
    }

    // Methods are split across the following extensions:
    //   - +TextDelegate    — NSTextViewDelegate hot path
    //   - +ExternalEdits   — edits made elsewhere, put in as a keystroke is
    //   - +Restyling       — restyle pipeline + parsedDocument cache
    //   - +InlineSelection — inline-token detection + image-embed activation
    //   - +CodeBlocks      — copy-button overlay
    //   - +Find            — find-in-document highlights
    //   - +Notifications   — bus + appearance bridge
    //   - +Autocorrect     — spell/grammar/quote toggles
    //   - +WritingTools    — macOS 15+ Writing Tools session

    deinit {
        NotificationCenter.default.removeObserver(self)
        busObservers.forEach(NotificationCenter.default.removeObserver(_:))
        if let textStorageObserver { NotificationCenter.default.removeObserver(textStorageObserver) }
        undoObservers.forEach(NotificationCenter.default.removeObserver(_:))
        viewportObservers.forEach(NotificationCenter.default.removeObserver(_:))
    }
}

extension NSTextView {
    func viewRect(forCharacterRange range: NSRange, using bridge: LayoutBridge?) -> CGRect? {
        guard range.location != NSNotFound,
              let bridge = bridge,
              let textContainer = textContainer else { return nil }
        var boundingRect = bridge.boundingRect(forCharacterRange: range, in: textContainer)
        let containerOrigin = textContainerOrigin
        boundingRect.origin.x += containerOrigin.x
        boundingRect.origin.y += containerOrigin.y
        // Glyph rects are text-view-local; the header band and the reading column show
        // through the container's bounds origin, and the scroll offset is in the clip
        // view's space — convert into it before subtracting the offset.
        if let scrollView = enclosingScrollView {
            boundingRect = rectInClipView(boundingRect)
            let contentOffset = scrollView.contentView.bounds.origin
            boundingRect.origin.x -= contentOffset.x
            boundingRect.origin.y -= contentOffset.y
        }
        return boundingRect
    }
}
