import AppKit
import UniformTypeIdentifiers

/// Owns the TextKit stack for one note and keeps its live-preview attributes up to date.
final class EditorController: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
    let storage = NSTextStorage()
    let layoutManager = MarkdownLayoutManager()
    let container = NSTextContainer()
    let textView: MarkdownTextView
    let scrollView = NSScrollView()
    private let styler: MarkdownStyler
    private let undo = UndoManager()

    var onTextChange: (() -> Void)?
    var text: String { storage.string }

    /// Restyle deferred until an IME composition is committed.
    private var pendingAfterComposition = false
    /// Restyle deferred until this note is shown (fonts / appearance changed while it was in a background tab).
    private var isStale = false
    /// Latest rendering with all syntax visible, and the lines where syntax is currently shown (the caret's).
    private var rendering: NSAttributedString?
    private var visibleLines = NSRange(location: 0, length: 0)

    init(text: String, styler: MarkdownStyler) {
        self.styler = styler
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.allowsNonContiguousLayout = true
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        textView = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 400), textContainer: container)
        super.init()

        storage.setAttributedString(NSAttributedString(string: text, attributes: styler.baseAttributes))
        storage.delegate = self
        visibleLines = caretLines()
        rendering = styler.apply(to: storage, visible: visibleLines)

        textView.delegate = self
        textView.styler = styler
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 22, height: 14)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.insertionPointColor = Theme.accent
        textView.selectedTextAttributes = [.backgroundColor: Theme.accent.withAlphaComponent(0.22)]
        textView.typingAttributes = styler.baseAttributes

        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
    }

    /// Re-applies styling now if this note is on screen, otherwise when it is next shown.
    func setNeedsRestyle() {
        isStale = true
        if textView.window != nil { restyleIfNeeded() }
    }

    func restyleIfNeeded() {
        guard isStale else { return }
        guard !textView.hasMarkedText() else {
            pendingAfterComposition = true
            return
        }
        isStale = false
        textView.typingAttributes = styler.baseAttributes
        visibleLines = caretLines()
        storage.beginEditing()
        rendering = styler.apply(to: storage, visible: visibleLines)
        storage.endEditing()
        textView.needsDisplay = true
    }

    func replaceText(_ newText: String) {
        let selection = textView.selectedRange()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: newText)
        textView.setSelectedRange(NSRange(location: min(selection.location, storage.length), length: 0))
        undo.removeAllActions()
    }

    // MARK: NSTextStorageDelegate

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        // While an IME composition is open, the marked-text underline lives in the storage's attributes;
        // restyling now would erase it. Catch up once the composition is committed.
        if textView.hasMarkedText() {
            pendingAfterComposition = true
            return
        }
        pendingAfterComposition = false
        // The selection isn't updated yet: keep syntax visible on the edited lines as well.
        let text = textStorage.mutableString
        let edited = text.lineRange(for: NSRange(location: min(editedRange.location, text.length), length: 0))
        visibleLines = NSUnionRange(edited, caretLines())
        rendering = styler.apply(to: textStorage, visible: visibleLines)
    }

    /// Lines touched by the selection: Markdown syntax is shown there and hidden everywhere else.
    private func caretLines() -> NSRange {
        let text = storage.mutableString
        let sel = textView.selectedRange()
        let loc = min(sel.location, text.length)
        return text.lineRange(for: NSRange(location: loc, length: min(sel.length, text.length - loc)))
    }

    // MARK: NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        restyleAfterComposition()
        // An edit away from the caret (checkbox click, Replace All) left syntax shown on the edited lines.
        syncVisibleLines()
        onTextChange?()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        restyleAfterComposition()
        syncVisibleLines()
    }

    /// Shows syntax on the caret's lines and hides it where the caret left, without re-rendering.
    func syncVisibleLines() {
        guard !pendingAfterComposition, !textView.hasMarkedText(), let rendering else { return }
        // Revealing changes glyph widths: not while a mouse drag is selecting (text would shift under the
        // pointer — the text view calls back after mouse-up), and not in the middle of the storage's own edit.
        guard !textView.isTrackingMouse else { return }
        guard storage.editedMask.isEmpty else {
            DispatchQueue.main.async { [weak self] in self?.syncVisibleLines() }
            return
        }
        let visible = caretLines()
        guard visible != visibleLines else { return }
        let text = storage.mutableString
        let lines = text.lineRanges(in: visibleLines) + text.lineRanges(in: visible)
        storage.beginEditing()
        styler.reveal(in: storage, rendering: rendering, lines: lines, visible: visible)
        storage.endEditing()
        visibleLines = visible
    }

    /// The IME may still report marked text while it commits, so check again on the next runloop turn.
    private func restyleAfterComposition() {
        guard pendingAfterComposition else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingAfterComposition, !self.textView.hasMarkedText() else { return }
            self.pendingAfterComposition = false
            self.isStale = true
            self.restyleIfNeeded()
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textView(_ textView: NSTextView, shouldChangeTypingAttributes oldTypingAttributes: [String: Any] = [:],
                  toAttributes newTypingAttributes: [NSAttributedString.Key: Any] = [:]) -> [NSAttributedString.Key: Any] {
        styler.baseAttributes
    }
}

/// NSTextView with Markdown-aware editing: list continuation, checkbox toggling, image paste/drop.
final class MarkdownTextView: NSTextView {
    weak var styler: MarkdownStyler?
    let placeholderSeed = Int.random(in: 0..<10_000)
    var storeImage: ((Data, String) -> String?)?
    var resolveLink: ((String) -> URL?)?
    /// Right after a note is closed, ⌘Z brings it back (instead of undoing typing in this note).
    var canReopenClosedNote: (() -> Bool)?
    var reopenClosedNote: (() -> Void)?

    private func listMatch(_ line: String) -> NSTextCheckingResult? { ListDocument.match(line) }

    private func group(_ m: NSTextCheckingResult, _ name: String) -> NSRange? {
        let r = m.range(withName: name)
        return r.location == NSNotFound ? nil : r
    }

    /// The live backing string (no copy, unlike `string`).
    private var text: NSString { textStorage?.mutableString ?? "" }

    // MARK: Undo

    @objc func undo(_ sender: Any?) {
        if canReopenClosedNote?() == true {
            reopenClosedNote?()
        } else {
            undoManager?.undo()
        }
    }

    private var canUndo: Bool { canReopenClosedNote?() == true || undoManager?.canUndo == true }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(undo(_:)) ? canUndo : super.validateUserInterfaceItem(item)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(undo(_:)) ? canUndo : super.validateMenuItem(item)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        // Subpixel smoothing on a translucent background makes glyphs look bold; draw like the system does on glass.
        NSGraphicsContext.current?.cgContext.setShouldSmoothFonts(false)
        // The text view may leave its clip on the text container; the grip is drawn in the margin beside it.
        NSGraphicsContext.saveGraphicsState()
        super.draw(dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
        drawListDrag()
        guard textStorage?.length == 0, let styler else { return }
        let font = Theme.font(family: styler.family, size: styler.size + 1).adding(.italic)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.placeholderTextColor, .kern: 0.2]
        (Placeholder.text(seed: placeholderSeed) as NSString)
            .draw(at: NSPoint(x: textContainerOrigin.x, y: textContainerOrigin.y - 1), withAttributes: attrs)
    }

    // The panel always claims the active look; only draw the caret when it really has focus.
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        guard let window, NSApp.keyWindow === window else { return }
        super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
    }

    // MARK: Mouse

    private func attribute(_ key: NSAttributedString.Key, at point: NSPoint) -> (Any, NSRange)? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: p, in: textContainer)
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard rect.insetBy(dx: -4, dy: -2).contains(p) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < storage.length else { return nil }
        var range = NSRange()
        guard let value = storage.attribute(key, at: index, effectiveRange: &range) else { return nil }
        return (value, range)
    }

    /// True while `super.mouseDown` runs its tracking loop (click-drag selection).
    private(set) var isTrackingMouse = false

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let item = listItem(at: point), let grip = gripRect(forItemAt: item), grip.insetBy(dx: -4, dy: -3).contains(point) {
            trackItemDrag(from: event, item: item)
            return
        }
        if let (value, range) = attribute(.mdCheckbox, at: point), let checked = (value as? NSNumber)?.boolValue {
            breakUndoCoalescing()
            replace(NSRange(location: range.location + 1, length: 1), with: checked ? " " : "x")
            return
        }
        if event.modifierFlags.contains(.command), let (value, _) = attribute(.mdLink, at: point),
           let link = value as? String, let url = resolveLink?(link) {
            NSWorkspace.shared.open(url)
            return
        }
        isTrackingMouse = true
        super.mouseDown(with: event)
        isTrackingMouse = false
        (delegate as? EditorController)?.syncVisibleLines()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        hoveredItem = listItem(at: point)
        if let item = hoveredItem, gripRect(forItemAt: item)?.insetBy(dx: -4, dy: -3).contains(point) == true {
            NSCursor.openHand.set()
        } else if attribute(.mdCheckbox, at: point) != nil
            || (event.modifierFlags.contains(.command) && attribute(.mdLink, at: point) != nil) {
            NSCursor.pointingHand.set()
        }
    }

    // MARK: Editing helpers

    /// Replaces text through the normal editing path so it participates in undo (one undo step, one restyle).
    private func replace(_ range: NSRange, with replacement: String, select: NSRange? = nil) {
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
        if let select { setSelectedRange(select) }
    }

    private func inCodeBlock(at location: Int) -> Bool {
        guard let storage = textStorage, storage.length > 0 else { return false }
        return storage.attribute(.mdCodeBlock, at: min(location, storage.length - 1), effectiveRange: nil) != nil
    }

    /// Rewrites every line of the selection with `transform` (nil = unchanged) as a single edit, then restores
    /// a selection shifted by what changed before / inside it.
    private func rewriteSelectedLines(_ transform: (String) -> String?) -> Bool {
        rewriteLines(text.lineRanges(in: selectedRange()), transform)
    }

    /// `rewriteSelectedLines` over `lines`: the selected lines, possibly followed by more (an item's children).
    private func rewriteLines(_ lines: [NSRange], _ transform: (String) -> String?) -> Bool {
        let sel = selectedRange()
        guard let first = lines.first, let last = lines.last else { return false }
        let block = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        var output = ""
        var changed = false
        var firstDelta = 0
        var totalDelta = 0
        for (i, line) in lines.enumerated() {
            let content = text.withoutNewline(line)
            let original = text.substring(with: content)
            let newline = text.substring(with: NSRange(location: NSMaxRange(content), length: NSMaxRange(line) - NSMaxRange(content)))
            let rewritten = transform(original) ?? original
            if rewritten != original { changed = true }
            let delta = (rewritten as NSString).length - (original as NSString).length
            if i == 0 { firstDelta = delta }
            // Lines past the selection's end don't move it.
            if line.location < NSMaxRange(sel) || i == 0 { totalDelta += delta }
            output += rewritten + newline
        }
        guard changed else { return false }
        breakUndoCoalescing()
        let start = max(first.location, sel.location + firstDelta)
        replace(block, with: output, select: NSRange(location: start, length: max(0, sel.length + totalDelta - firstDelta)))
        return true
    }

    // MARK: List continuation

    override func insertNewline(_ sender: Any?) {
        let sel = selectedRange()
        guard !hasMarkedText(), sel.length == 0 else { return super.insertNewline(sender) }
        let line = text.withoutNewline(text.lineRange(for: NSRange(location: sel.location, length: 0)))
        let lineText = text.substring(with: line)

        if inCodeBlock(at: line.location) {
            let indent = String(lineText.prefix { $0 == " " || $0 == "\t" })
            insertText("\n" + indent, replacementRange: sel)
            return
        }

        guard let m = listMatch(lineText), sel.location >= line.location + m.range.length else {
            return super.insertNewline(sender)
        }
        let ns = lineText as NSString
        let indent = ns.substring(with: m.range(withName: "indent"))
        let rest = ns.substring(from: m.range.length).trimmingCharacters(in: .whitespaces)

        if rest.isEmpty {
            // Enter on an empty item: outdent, or end the list at top level.
            if !indent.isEmpty, group(m, "quote") == nil {
                _ = indentListLines(outdent: true)
            } else {
                replace(NSRange(location: line.location, length: m.range.length), with: "",
                        select: NSRange(location: line.location, length: 0))
            }
            renumberLists()
            return
        }

        var prefix = indent
        if let bullet = group(m, "bullet") {
            prefix += ns.substring(with: bullet) + " "
        } else if let num = group(m, "num"), let delim = group(m, "delim") {
            prefix += "\((Int(ns.substring(with: num)) ?? 0) + 1)" + ns.substring(with: delim) + " "
        } else {
            prefix += "> "
        }
        if group(m, "box") != nil { prefix += "[ ] " }
        insertText("\n" + prefix, replacementRange: sel)
        renumberLists()
    }

    override func insertTab(_ sender: Any?) {
        if indentListLines(outdent: false) { renumberLists() } else { super.insertTab(sender) }
    }

    override func insertBacktab(_ sender: Any?) {
        if indentListLines(outdent: true) { renumberLists() }
    }

    // MARK: Typed checkboxes

    private static let typedCheckbox = try! NSRegularExpression(
        pattern: #"^[ \t]*(?<marker>(?:[-*+]|\d{1,9}[.)])[ \t]+)?(?<box>\[(?<state>[ xX]?)\])$"#)

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        let typed = (string as? String) ?? (string as? NSAttributedString)?.string
        if typed == "]", !hasMarkedText() { convertTypedCheckbox() }
    }

    /// "[]", "[ ]" or "[x]" typed at the start of a line (or right after a list marker) becomes a task, as in
    /// Notion. The file still gets plain Markdown: "- [ ] ".
    private func convertTypedCheckbox() {
        let sel = selectedRange()
        guard sel.length == 0, !inCodeBlock(at: sel.location) else { return }
        let line = text.lineRange(for: NSRange(location: sel.location, length: 0))
        let typed = text.substring(with: NSRange(location: line.location, length: sel.location - line.location))
        guard let m = MarkdownTextView.typedCheckbox.firstMatch(in: typed, range: NSRange(location: 0, length: (typed as NSString).length)),
              let box = group(m, "box") else { return }
        let checked = group(m, "state").map { (typed as NSString).substring(with: $0).lowercased() == "x" } ?? false
        var task = (group(m, "marker") == nil ? "- " : "") + (checked ? "[x]" : "[ ]")
        // Reuse a blank that already follows instead of doubling it.
        let hasBlank = sel.location < text.length && isBlank(text.character(at: sel.location))
        if !hasBlank { task += " " }
        let start = line.location + box.location
        breakUndoCoalescing()
        replace(NSRange(location: start, length: box.length), with: task,
                select: NSRange(location: start + (task as NSString).length + (hasBlank ? 1 : 0), length: 0))
    }

    // MARK: Moving lines and list items

    /// A grip appears left of the list item under the pointer; dragging it reorders the list.
    private var hoveredItem: Int? {
        didSet { if hoveredItem != oldValue { needsDisplay = true } }
    }

    private struct ItemDrag {
        /// The dragged item's lines, in view coordinates.
        var lifted: NSRect
        /// Where it would land: the boundary line, its level and where to draw the insertion bar.
        var target: (boundary: Int, indent: Int, bar: NSRect)?
    }
    private var itemDrag: ItemDrag? {
        didSet { needsDisplay = true }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self && area.userInfo?["grip"] != nil { removeTrackingArea(area) }
        // The panel is usually not the active app's key window: track the pointer regardless.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: ["grip": true]))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        hoveredItem = nil
    }

    override func didChangeText() {
        super.didChangeText()
        hoveredItem = nil
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .option, !hasMarkedText(), event.keyCode == 126 || event.keyCode == 125 {
            moveLines(up: event.keyCode == 126)
            return
        }
        super.keyDown(with: event)
    }

    /// ⌥↑ / ⌥↓: a list item trades places with its sibling (children move along); other lines move one line.
    func moveLines(up: Bool) {
        let doc = ListDocument(string)
        let sel = selectedRange()
        let first = lineIndex(of: sel.location)
        // A selection ending right after a line break doesn't include the next line.
        let last = max(first, lineIndex(of: NSMaxRange(sel) - (sel.length > 0 ? 1 : 0)))
        let edit = first == last && doc.markers[first] != nil
            ? doc.movingItem(at: first, up: up)
            : doc.movingLines(first...last, up: up)
        guard let edit else { return }
        apply(edit, to: doc)
        scrollRangeToVisible(selectedRange())
    }

    /// Renumbers the ordered lists the selection is in (after an edit that added, removed or moved items).
    private func renumberLists() {
        let doc = ListDocument(string)
        let sel = selectedRange()
        let first = lineIndex(of: sel.location)
        let touched = doc.touchedLines(for: first...max(first, lineIndex(of: NSMaxRange(sel))))
        apply(ListEdit(lines: doc.renumbered(touching: touched), lineMap: Array(doc.lines.indices)), to: doc)
    }

    private func lineIndex(of location: Int) -> Int {
        var index = 0
        var loc = 0
        let s = text
        let end = min(location, s.length)
        while loc < end {
            let found = s.range(of: "\n", options: .literal, range: NSRange(location: loc, length: end - loc))
            guard found.location != NSNotFound else { break }
            index += 1
            loc = NSMaxRange(found)
        }
        return index
    }

    /// Writes a list edit back as one undoable change covering only the lines that differ, and carries the
    /// selection along with its lines (anchored to the line ends: edits change indents and numbers).
    private func apply(_ edit: ListEdit, to doc: ListDocument) {
        let old = doc.lines, new = edit.lines
        guard new.count == old.count, new != old else { return }
        func starts(_ lines: [String]) -> [Int] {
            var result: [Int] = []
            var loc = 0
            for line in lines {
                result.append(loc)
                loc += (line as NSString).length + 1
            }
            return result
        }
        let oldStarts = starts(old), newStarts = starts(new)
        func length(_ line: String) -> Int { (line as NSString).length }
        func moved(_ location: Int) -> Int {
            let line = lineIndex(of: location)
            let fromEnd = oldStarts[line] + length(old[line]) - location
            let target = edit.lineMap[line]
            return newStarts[target] + max(0, length(new[target]) - fromEnd)
        }
        let sel = selectedRange()
        // The end of a selection belongs to its last character's line (it may sit right after a line break,
        // at the start of a line that goes elsewhere).
        let a = moved(sel.location)
        let b = sel.length > 0 ? min(moved(NSMaxRange(sel) - 1) + 1, (new.joined(separator: "\n") as NSString).length) : a

        var head = 0
        while head < old.count, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < old.count - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        let lastChanged = old.count - 1 - tail
        let range = NSRange(location: oldStarts[head],
                            length: oldStarts[lastChanged] + length(old[lastChanged]) - oldStarts[head])
        breakUndoCoalescing()
        replace(range, with: new[head...lastChanged].joined(separator: "\n"),
                select: NSRange(location: min(a, b), length: abs(b - a)))
    }

    // MARK: Dragging list items

    /// Start of the list item line under `point` (anywhere across the view's width), if there is one.
    private func listItem(at point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: p, in: textContainer)
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        guard p.y >= fragment.minY, p.y <= fragment.maxY else { return nil }
        let line = text.lineRange(for: NSRange(location: layoutManager.characterIndexForGlyph(at: glyph), length: 0))
        guard isListItem(text.substring(with: text.withoutNewline(line))), !inCodeBlock(at: line.location) else { return nil }
        return line.location
    }

    /// x of an item's marker and the vertical centre of its first line, in view coordinates.
    private func markerPosition(forItemAt lineStart: Int) -> NSPoint? {
        guard let layoutManager, let storage = textStorage, lineStart < storage.length else { return nil }
        var marker = lineStart
        while marker < storage.length - 1, isBlank(text.character(at: marker)) { marker += 1 }
        let glyph = layoutManager.glyphIndexForCharacter(at: marker)
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let location = layoutManager.location(forGlyphAt: glyph)
        let xHeight = styler?.bodyFont.xHeight ?? 7
        return NSPoint(x: textContainerOrigin.x + fragment.minX + location.x,
                       y: textContainerOrigin.y + fragment.minY + location.y - xHeight / 2)
    }

    /// The grip left of the item whose line starts at `lineStart`, in view coordinates.
    func gripRect(forItemAt lineStart: Int) -> NSRect? {
        markerPosition(forItemAt: lineStart).map { NSRect(x: $0.x - 18, y: $0.y - 8, width: 12, height: 16) }
    }

    private func drawListDrag() {
        if let drag = itemDrag {
            Theme.accent.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: drag.lifted.insetBy(dx: -4, dy: 0), xRadius: 6, yRadius: 6).fill()
            if let bar = drag.target?.bar {
                Theme.accent.setFill()
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: 1).fill()
                NSBezierPath(ovalIn: NSRect(x: bar.minX - 3, y: bar.midY - 3, width: 6, height: 6)).fill()
            }
        } else if let item = hoveredItem, let grip = gripRect(forItemAt: item) {
            Theme.secondaryText.withAlphaComponent(0.7).setFill()
            for column in 0..<2 {
                for row in 0..<3 {
                    let dot = NSRect(x: grip.midX - 3.75 + CGFloat(column) * 5, y: grip.midY - 6.25 + CGFloat(row) * 5,
                                     width: 2.5, height: 2.5)
                    NSBezierPath(ovalIn: dot).fill()
                }
            }
        }
    }

    /// Follows the pointer from a mouse-down on an item's grip until the button is released, then moves the
    /// item (with its children) to where the insertion bar was.
    private func trackItemDrag(from event: NSEvent, item lineStart: Int) {
        let doc = ListDocument(string)
        let block = doc.block(at: lineIndex(of: lineStart))
        let removed = doc.removalRange(for: block)
        let rest = doc.removing(removed)
        let down = convert(event.locationInWindow, from: nil)
        var dragging = false
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]), next.type != .leftMouseUp {
            let point = convert(next.locationInWindow, from: nil)
            guard dragging || abs(point.x - down.x) > 3 || abs(point.y - down.y) > 3 else { continue }
            if !dragging {
                dragging = true
                hoveredItem = nil
                NSCursor.closedHand.set()
            }
            autoscroll(with: next)
            itemDrag = ItemDrag(lifted: rect(ofLines: block, in: doc), target: dropTarget(at: point, doc: doc, block: block, removed: removed, rest: rest))
        }
        let target = itemDrag?.target
        itemDrag = nil
        NSCursor.arrow.set()
        guard dragging else {
            // A plain click on the grip: put the caret in the item.
            let line = text.withoutNewline(text.lineRange(for: NSRange(location: lineStart, length: 0)))
            setSelectedRange(NSRange(location: NSMaxRange(line), length: 0))
            return
        }
        guard let target, let edit = doc.movingBlock(block, toBoundary: target.boundary, indent: target.indent) else { return }
        apply(edit, to: doc)
    }

    private func lineStart(_ index: Int, in doc: ListDocument) -> Int {
        doc.lines.prefix(index).reduce(0) { $0 + ($1 as NSString).length + 1 }
    }

    /// The area covered by `lines`, across the full text width, in view coordinates.
    private func rect(ofLines lines: Range<Int>, in doc: ListDocument) -> NSRect {
        guard let layoutManager, let textContainer, !lines.isEmpty else { return .zero }
        let start = lineStart(lines.lowerBound, in: doc)
        let end = lineStart(lines.upperBound - 1, in: doc) + (doc.lines[lines.upperBound - 1] as NSString).length
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: start, length: max(1, end - start)),
                                              actualCharacterRange: nil)
        let bounds = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
        return NSRect(x: textContainerOrigin.x, y: textContainerOrigin.y + bounds.minY,
                      width: textContainer.size.width, height: bounds.height)
    }

    /// The drop position nearest to `point`: a boundary between lines next to a list, and — where a position
    /// allows several levels (after a nested item) — the deepest level the pointer has reached.
    private func dropTarget(at point: NSPoint, doc: ListDocument, block: Range<Int>, removed: Range<Int>, rest: ListDocument)
        -> (boundary: Int, indent: Int, bar: NSRect)? {
        guard let layoutManager, let textContainer else { return nil }
        // Only the lines on screen can be dropped on.
        let visible = layoutManager.characterRange(
            forGlyphRange: layoutManager.glyphRange(forBoundingRect: visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y),
                                                    in: textContainer), actualGlyphRange: nil)
        let firstLine = lineIndex(of: visible.location), lastLine = lineIndex(of: NSMaxRange(visible))

        var best: (boundary: Int, levels: [ListDocument.DropLevel], y: CGFloat)?
        for boundary in firstLine...min(lastLine + 1, doc.lines.count)
            where boundary <= block.lowerBound || boundary >= block.upperBound {
            let levels = rest.dropLevels(at: ListDocument.boundary(boundary, without: removed))
            guard !levels.isEmpty else { continue }
            // The boundary sits under the line above it (or on top of the first line).
            let y = boundary > 0 ? rect(ofLines: (boundary - 1)..<boundary, in: doc).maxY
                                 : rect(ofLines: 0..<1, in: doc).minY
            if best == nil || abs(y - point.y) < abs(best!.y - point.y) { best = (boundary, levels, y) }
        }
        guard let best else { return nil }

        // Levels come shallowest first; each has an existing item (in `rest`) whose marker gives its x.
        func markerX(_ level: ListDocument.DropLevel) -> CGFloat {
            let original = level.reference >= removed.lowerBound ? level.reference + removed.count : level.reference
            return markerPosition(forItemAt: lineStart(original, in: doc))?.x ?? textContainerOrigin.x
        }
        let reached = best.levels.last { markerX($0) <= point.x + 18 } ?? best.levels[0]
        // Dropping an item where it already is, at its own level, would change nothing.
        guard doc.movingBlock(block, toBoundary: best.boundary, indent: reached.indent) != nil else { return nil }
        let x = markerX(reached)
        let bar = NSRect(x: x, y: best.y - 1, width: max(20, textContainerOrigin.x + textContainer.size.width - x), height: 2)
        return (best.boundary, reached.indent, bar)
    }

    /// Indents / outdents the selected list items one level, children included. Tab nests an item under the
    /// one above it (lined up with that item's text, which is what makes it a child in Markdown); ⇧Tab moves it
    /// back to its parent's level. Returns false when the selection holds no list item.
    private func indentListLines(outdent: Bool) -> Bool {
        guard !inCodeBlock(at: selectedRange().location) else { return false }
        let selected = text.lineRanges(in: selectedRange())
        guard let first = selected.first(where: { isListItem(text.substring(with: text.withoutNewline($0))) }) else {
            return false
        }
        let firstText = text.substring(with: text.withoutNewline(first))
        let base = indentWidth(firstText)
        let target: Int
        if outdent {
            guard base > 0 else { return true }
            target = parentItem(before: first.location, indent: base).map { indentWidth($0) } ?? max(0, base - 2)
        } else {
            // The first item of a list can't nest under anything.
            guard let sibling = siblingItem(before: first.location, indent: base) else { return true }
            target = contentColumn(sibling)
        }
        let delta = target - base
        guard delta != 0 else { return true }

        // The item's children (deeper lines right below the selection) move along with it.
        var lines = Array(selected.drop { $0.location < first.location })
        var next = NSMaxRange(lines.last!)
        while next < text.length {
            let line = text.lineRange(for: NSRange(location: next, length: 0))
            let content = text.substring(with: text.withoutNewline(line))
            guard !content.trimmingCharacters(in: .whitespaces).isEmpty, indentWidth(content) > base else { break }
            lines.append(line)
            next = NSMaxRange(line)
        }
        // A nested ordered item restarts at 1 (Markdown only nests "1." under text) or continues its new siblings.
        let renumbered = renumber(firstText, newIndent: target, before: first.location)

        var isFirst = true
        return rewriteLines(lines) { line in
            defer { isFirst = false }
            let width = indentWidth(line)
            guard isListItem(line) || width > base else { return nil }
            return ListDocument.reindent(isFirst ? renumbered : line, by: delta)
        }
    }

    private func isListItem(_ line: String) -> Bool { ListDocument.marker(of: line) != nil }

    private func indentWidth(_ line: String) -> Int { ListDocument.indentWidth(line) }

    /// Column where an item's text starts: its children must be indented at least this far.
    private func contentColumn(_ item: String) -> Int {
        guard let m = listMatch(item) else { return indentWidth(item) + 2 }
        let end = group(m, "box")?.location ?? m.range.length
        let prefix = (item as NSString).substring(to: end)
        return indentWidth(prefix) + prefix.drop { $0 == " " || $0 == "\t" }.count
    }

    /// Walks up from `location` through the list above it, calling `visit` with each list item line until it
    /// returns true or the list ends (a non-item line no deeper than `indent`).
    private func itemsAbove(_ location: Int, indent: Int, _ visit: (String) -> Bool) -> String? {
        var loc = location
        while loc > 0 {
            let line = text.lineRange(for: NSRange(location: loc - 1, length: 0))
            loc = line.location
            let content = text.substring(with: text.withoutNewline(line))
            if content.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if isListItem(content) {
                if visit(content) { return content }
            } else if indentWidth(content) <= indent {
                return nil
            }
        }
        return nil
    }

    /// The item above at the same level (nothing shallower in between): Tab nests under it.
    private func siblingItem(before location: Int, indent: Int) -> String? {
        var found: String?
        _ = itemsAbove(location, indent: indent) { item in
            let w = indentWidth(item)
            if w == indent { found = item }
            return w <= indent
        }
        return found
    }

    /// The nearest item above that is shallower: ⇧Tab moves to its level.
    private func parentItem(before location: Int, indent: Int) -> String? {
        itemsAbove(location, indent: indent) { indentWidth($0) < indent }
    }

    /// `line` with its ordered-list number fitted to the level it is moving to.
    private func renumber(_ line: String, newIndent: Int, before location: Int) -> String {
        guard let m = listMatch(line), let num = group(m, "num") else { return line }
        var number = 1
        if let sibling = siblingItem(before: location, indent: newIndent), let sm = listMatch(sibling),
           let snum = group(sm, "num") {
            number = (Int((sibling as NSString).substring(with: snum)) ?? 0) + 1
        }
        return (line as NSString).replacingCharacters(in: num, with: String(number))
    }

    // MARK: Formatting commands

    @objc func toggleBold(_ sender: Any?) { toggleWrap("**") }
    @objc func toggleItalic(_ sender: Any?) { toggleWrap("*") }
    @objc func toggleStrikethrough(_ sender: Any?) { toggleWrap("~~") }
    @objc func toggleInlineCode(_ sender: Any?) { toggleWrap("`") }

    private func toggleWrap(_ marker: String) {
        breakUndoCoalescing()
        let sel = selectedRange()
        let m = (marker as NSString).length
        if sel.length == 0 {
            replace(sel, with: marker + marker, select: NSRange(location: sel.location + m, length: 0))
            return
        }
        let ns = text
        // Already wrapped just outside the selection → unwrap. Runs of the marker character are counted so that
        // "*" inside "**bold**" is not mistaken for italics (italic = 1 or 3 stars, bold = 2 or 3).
        let markerChar = (marker as NSString).character(at: 0)
        var before = 0, after = 0
        while sel.location - before > 0, ns.character(at: sel.location - before - 1) == markerChar { before += 1 }
        while NSMaxRange(sel) + after < ns.length, ns.character(at: NSMaxRange(sel) + after) == markerChar { after += 1 }
        let run = min(before, after)
        let isWrapped = marker == "*" ? (run == 1 || run == 3) : run >= m
        if isWrapped {
            let inner = ns.substring(with: sel)
            replace(NSRange(location: sel.location - m, length: sel.length + m * 2), with: inner,
                    select: NSRange(location: sel.location - m, length: sel.length))
            return
        }
        let selected = ns.substring(with: sel)
        if selected.hasPrefix(marker), selected.hasSuffix(marker), sel.length >= m * 2 {
            let inner = String(selected.dropFirst(marker.count).dropLast(marker.count))
            replace(sel, with: inner, select: NSRange(location: sel.location, length: (inner as NSString).length))
            return
        }
        replace(sel, with: marker + selected + marker, select: NSRange(location: sel.location + m, length: sel.length))
    }

    /// ⌘↩: toggles the checkbox of each selected line, turning plain lines / bullets / quotes into tasks.
    @objc func toggleTask(_ sender: Any?) {
        guard !inCodeBlock(at: selectedRange().location) else { return }
        let multiline = text.lineRanges(in: selectedRange()).count > 1
        _ = rewriteSelectedLines { line in
            let ns = line as NSString
            if let m = listMatch(line) {
                if let box = group(m, "box") {
                    let checked = ns.substring(with: NSRange(location: box.location + 1, length: 1)).lowercased() == "x"
                    return ns.replacingCharacters(in: NSRange(location: box.location + 1, length: 1), with: checked ? " " : "x")
                }
                // "- foo" → "- [ ] foo", "1. foo" → "1. [ ] foo", "> foo" → "> - [ ] foo"
                let insertion = group(m, "quote") != nil ? "- [ ] " : "[ ] "
                return ns.replacingCharacters(in: NSRange(location: m.range.length, length: 0), with: insertion)
            }
            if multiline && line.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            let indent = line.prefix { $0 == " " || $0 == "\t" }.utf16.count
            return ns.replacingCharacters(in: NSRange(location: indent, length: 0), with: "- [ ] ")
        }
    }

    // MARK: Images

    private func hasImages(_ pasteboard: NSPasteboard) -> Bool {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           urls.contains(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }) {
            return true
        }
        return pasteboard.availableType(from: [.png, .tiff]) != nil && pasteboard.string(forType: .string) == nil
    }

    private func imageMarkdown(from pasteboard: NSPasteboard) -> [String] {
        guard let storeImage else { return [] }
        var paths: [String] = []
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
                      let data = try? Data(contentsOf: url) else { continue }
                if let path = storeImage(data, url.pathExtension.lowercased()) { paths.append(path) }
            }
            if !urls.isEmpty && paths.isEmpty { return [] }
        }
        if paths.isEmpty, pasteboard.string(forType: .string) == nil {
            if let png = pasteboard.data(forType: .png), let path = storeImage(png, "png") {
                paths.append(path)
            } else if let tiff = pasteboard.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]), let path = storeImage(png, "png") {
                paths.append(path)
            }
        }
        return paths.map { "![](\($0.replacingOccurrences(of: " ", with: "%20")))" }
    }

    /// Inserts image lines at `range`, each on a line of its own.
    private func insertImages(_ images: [String], replacing range: NSRange) {
        let ns = text
        let needsLeading = range.location > 0 && ns.character(at: range.location - 1) != 0x0A
        let end = NSMaxRange(range)
        let needsTrailing = end < ns.length && ns.character(at: end) != 0x0A
        let insertion = (needsLeading ? "\n" : "") + images.joined(separator: "\n") + (needsTrailing ? "\n" : "")
        replace(range, with: insertion, select: NSRange(location: range.location + (insertion as NSString).length, length: 0))
    }

    override func paste(_ sender: Any?) {
        let images = imageMarkdown(from: .general)
        if images.isEmpty {
            pasteAsPlainText(sender)
        } else {
            insertImages(images, replacing: selectedRange())
        }
    }

    // Plain-text views reject image drags up front; accept them so performDragOperation can store the image.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + [.png, .tiff, .fileURL]
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = super.draggingEntered(sender)
        return op.isEmpty && hasImages(sender.draggingPasteboard) ? .copy : op
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = super.draggingUpdated(sender)
        return op.isEmpty && hasImages(sender.draggingPasteboard) ? .copy : op
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let images = imageMarkdown(from: sender.draggingPasteboard)
        guard !images.isEmpty else { return super.performDragOperation(sender) }
        let point = convert(sender.draggingLocation, from: nil)
        insertImages(images, replacing: NSRange(location: characterIndexForInsertion(at: point), length: 0))
        return true
    }
}
