import AppKit
import SwiftUI

/// Dev builds only (`SidecarNoteDev.selftest`): exercises the editor, styler and store in-process — no windows,
/// keyboard or focus involved — and appends PASS / FAIL lines to /tmp/sidecar-dev.log.
@MainActor
enum DevSelfTest {
    private static var failures = 0

    static func run() {
        failures = 0
        log("---- self-test \(Date())")
        syntaxFollowsCaret()
        listEditing()
        tasks()
        typedCheckboxes()
        movingLines()
        draggingItems()
        draggingInTheEditor()
        numbering()
        sourceMapCalibration()
        listRendering()
        closeAndReopen()
        blankNotesAreDiscarded()
        legacyEncodingIsKept()
        panelPlacement()
        tabBarDragsWindow()
        linkPolicy()
        clickingLinks()
        remoteImagePolicy()
        remoteImageLoading()
        deepNesting()
        // Some checks run on the next runloop turn (after deferred restyles); report once they're in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            log(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        }
    }

    // MARK: Cases

    private static func syntaxFollowsCaret() {
        let editor = EditorController(text: "a **b** c\nnext line", styler: styler())
        editor.textView.setSelectedRange(NSRange(location: 14, length: 0))   // caret on line 2
        check("syntax hidden off the caret line", fontSize(editor, at: 2) < 1)
        editor.textView.setSelectedRange(NSRange(location: 3, length: 0))    // caret on line 1
        check("syntax shown on the caret line", fontSize(editor, at: 2) > 1)
        editor.textView.setSelectedRange(NSRange(location: 14, length: 0))
        check("syntax hidden again after leaving", fontSize(editor, at: 2) < 1)
        check("bold text itself never hidden", fontSize(editor, at: 4) > 1)

        // Wherever the caret starts, its line shows syntax from the first frame.
        let fresh = EditorController(text: "**x**\n**more**", styler: styler())
        let caret = fresh.textView.selectedRange().location
        let caretLine = (fresh.text as NSString).lineRange(for: NSRange(location: min(caret, fresh.text.utf16.count), length: 0))
        let otherLine = caretLine.location == 0 ? 6 : 0
        log("(fresh editor caret at \(caret))")
        check("syntax visible on the caret line right after opening", fontSize(fresh, at: caretLine.location) > 1)
        check("and hidden on the other line", fontSize(fresh, at: otherLine) < 1)

        // An edit away from the caret (like a checkbox click) must not leave syntax shown on the lines between.
        let far = EditorController(text: "**a**\nb\n**c** [ ] x", styler: styler())
        far.textView.setSelectedRange(NSRange(location: 1, length: 0))
        let tv = far.textView
        let box = (far.text as NSString).range(of: " ]").location
        if tv.shouldChangeText(in: NSRange(location: box, length: 1), replacementString: "x") {
            tv.textStorage?.replaceCharacters(in: NSRange(location: box, length: 1), with: "x")
            tv.didChangeText()
        }
        DispatchQueue.main.async {
            let c = (far.text as NSString).range(of: "**c").location
            check("edit away from the caret keeps other lines' syntax hidden", fontSize(far, at: c) < 1)
            check("caret line keeps its syntax", fontSize(far, at: 0) > 1)
        }
    }

    private static func listEditing() {
        let editor = EditorController(text: "- item", styler: styler())
        let tv = editor.textView
        tv.setSelectedRange(NSRange(location: 6, length: 0))
        tv.insertNewline(nil)
        check("Return continues a list", editor.text == "- item\n- ")
        tv.insertNewline(nil)
        check("Return on an empty item ends the list", editor.text == "- item\n")

        let indent = EditorController(text: "- a\n- b\n- c", styler: styler())
        indent.textView.setSelectedRange(NSRange(location: 4, length: 7))
        indent.textView.insertTab(nil)
        check("Tab nests every selected item under the one above", indent.text == "- a\n  - b\n  - c")
        check("selection follows the indent", indent.textView.selectedRange() == NSRange(location: 6, length: 9))
        indent.textView.insertBacktab(nil)
        check("⇧Tab outdents", indent.text == "- a\n- b\n- c")

        let firstItem = EditorController(text: "- a\n- b", styler: styler())
        firstItem.textView.setSelectedRange(NSRange(location: 3, length: 0))
        firstItem.textView.insertTab(nil)
        check("the first item has nothing to nest under", firstItem.text == "- a\n- b")

        let children = EditorController(text: "- a\n- b\n  - c\n- d", styler: styler())
        children.textView.setSelectedRange(NSRange(location: 7, length: 0))
        children.textView.insertTab(nil)
        check("Tab takes the item's children along", children.text == "- a\n  - b\n    - c\n- d")
        check("caret stays after the text", children.textView.selectedRange().location == 9)
        children.textView.insertBacktab(nil)
        check("⇧Tab brings them back", children.text == "- a\n- b\n  - c\n- d")

        let numbered = EditorController(text: "1. a\n2. b", styler: styler())
        numbered.textView.setSelectedRange(NSRange(location: 10, length: 0))
        numbered.textView.insertTab(nil)
        check("Tab nests a numbered item under the text and restarts at 1", numbered.text == "1. a\n   1. b")
        numbered.textView.insertBacktab(nil)
        check("⇧Tab continues the outer numbering", numbered.text == "1. a\n2. b")

        let emptyNested = EditorController(text: "- a\n  - b", styler: styler())
        emptyNested.textView.setSelectedRange(NSRange(location: 10, length: 0))
        emptyNested.textView.insertNewline(nil)
        check("Return continues a nested list", emptyNested.text == "- a\n  - b\n  - ")
        emptyNested.textView.insertNewline(nil)
        check("Return on an empty nested item outdents it", emptyNested.text == "- a\n  - b\n- ")

        let ordered = EditorController(text: "1. one", styler: styler())
        ordered.textView.setSelectedRange(NSRange(location: 6, length: 0))
        ordered.textView.insertNewline(nil)
        check("Return numbers the next item", ordered.text == "1. one\n2. ")
    }

    private static func tasks() {
        let editor = EditorController(text: "hello", styler: styler())
        let tv = editor.textView
        // Real key presses are separate events, each its own undo group; reproduce that here.
        let undo = editor.undoManager(for: tv)
        undo?.groupsByEvent = false
        func step(_ action: () -> Void) {
            undo?.beginUndoGrouping()
            action()
            undo?.endUndoGrouping()
        }
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        step { tv.toggleTask(nil) }
        check("⌘↩ turns a line into a task", editor.text == "- [ ] hello")
        step { tv.toggleTask(nil) }
        check("⌘↩ checks the task", editor.text == "- [x] hello")
        undo?.undo()
        check("undo reverts one ⌘↩", editor.text == "- [ ] hello")

        let quote = EditorController(text: "> note", styler: styler())
        quote.textView.setSelectedRange(NSRange(location: 6, length: 0))
        quote.textView.toggleTask(nil)
        check("⌘↩ on a quote", quote.text == "> - [ ] note")

        let bold = EditorController(text: "**word**", styler: styler())
        bold.textView.setSelectedRange(NSRange(location: 2, length: 4))
        bold.textView.toggleItalic(nil)
        check("⌘I inside bold adds italics instead of breaking it", bold.text == "***word***")
    }

    private static func typedCheckboxes() {
        func typing(_ keys: String, into text: String = "", at location: Int? = nil) -> EditorController {
            let editor = EditorController(text: text, styler: styler())
            editor.textView.setSelectedRange(NSRange(location: location ?? (text as NSString).length, length: 0))
            for key in keys { editor.textView.insertText(String(key), replacementRange: editor.textView.selectedRange()) }
            return editor
        }
        let plain = typing("[]")
        check("[] at the start of a line becomes a task", plain.text == "- [ ] ")
        check("the caret lands after the checkbox", plain.textView.selectedRange() == NSRange(location: 6, length: 0))
        check("and it is drawn as a checkbox", plain.storage.attribute(.mdCheckbox, at: 2, effectiveRange: nil) != nil)
        check("[ ] too", typing("[ ]").text == "- [ ] ")
        check("[x] becomes a checked task", typing("[x]").text == "- [x] ")
        check("[] after a bullet keeps the bullet", typing("[]", into: "- ").text == "- [ ] ")
        check("[] after a number keeps the number", typing("[]", into: "1. ").text == "1. [ ] ")
        check("[] in an indented line keeps the indent", typing("[]", into: "- a\n  ").text == "- a\n  - [ ] ")
        check("[] in front of text doesn't double the blank", typing("[]", into: " milk", at: 0).text == "- [ ] milk")
        check("[] in the middle of a line stays as typed", typing("[]", into: "see ").text == "see []")
        check("[link] stays as typed", typing("[a]").text == "[a]")
        check("[] in a code block stays as typed", typing("[]", into: "```\n").text == "```\n[]")
    }

    private static func movingLines() {
        func moved(_ text: String, caretIn needle: String, up: Bool) -> EditorController {
            let editor = EditorController(text: text, styler: styler())
            let at = (text as NSString).range(of: needle)
            editor.textView.setSelectedRange(NSRange(location: NSMaxRange(at), length: 0))
            editor.textView.moveLines(up: up)
            return editor
        }
        let up = moved("- a\n- b\n- c", caretIn: "b", up: true)
        check("⌥↑ moves an item above its sibling", up.text == "- b\n- a\n- c")
        check("the caret stays in the item", up.textView.selectedRange() == NSRange(location: 3, length: 0))
        check("⌥↓ moves it below", moved("- a\n- b\n- c", caretIn: "b", up: false).text == "- a\n- c\n- b")
        check("an item takes its children along", moved("- a\n- b\n  - c\n- d", caretIn: "b", up: false).text == "- a\n- d\n- b\n  - c")
        check("and jumps over a sibling's children", moved("- a\n  - x\n- b", caretIn: "b", up: true).text == "- b\n- a\n  - x")
        check("the first item stays put", moved("- a\n- b", caretIn: "a", up: true).text == "- a\n- b")
        check("a nested item doesn't leave its parent", moved("- a\n  - b\n- c", caretIn: "b", up: true).text == "- a\n  - b\n- c")
        check("moving a numbered item renumbers the list", moved("1. a\n2. b\n3. c", caretIn: "c", up: true).text == "1. a\n2. c\n3. b")
        check("the list keeps its first number", moved("5. a\n6. b", caretIn: "b", up: true).text == "5. b\n6. a")
        check("a loose list keeps its blank lines", moved("- a\n\n- b", caretIn: "b", up: true).text == "- b\n\n- a")
        check("plain lines move one line", moved("x\ny\nz", caretIn: "y", up: true).text == "y\nx\nz")
        check("the last line doesn't move past the end", moved("x\ny\n", caretIn: "y", up: false).text == "x\ny\n")
        check("lines with emoji keep their characters", moved("- 😀\n- 😃", caretIn: "😃", up: true).text == "- 😃\n- 😀")

        let undone = moved("1. a\n2. b", caretIn: "b", up: true)
        undone.undoManager(for: undone.textView)?.undo()
        check("undo puts a moved item back", undone.text == "1. a\n2. b")

        let lineEnd = EditorController(text: "a\nb\nc\nd", styler: styler())
        lineEnd.textView.setSelectedRange(NSRange(location: 2, length: 2))   // "b\n", as after a triple click
        lineEnd.textView.moveLines(up: false)
        check("a selection ending after a line break stays on its line", lineEnd.text == "a\nc\nb\nd"
            && lineEnd.textView.selectedRange() == NSRange(location: 4, length: 2))
        let several = EditorController(text: "1. a\n2. b\n3. c", styler: styler())
        several.textView.setSelectedRange(NSRange(location: 5, length: 9))   // items b and c
        several.textView.moveLines(up: true)
        check("several numbered items moved together are renumbered", several.text == "1. b\n2. c\n3. a")

        let selection = EditorController(text: "a\nb\nc\nd", styler: styler())
        selection.textView.setSelectedRange(NSRange(location: 2, length: 3))   // "b\nc"
        selection.textView.moveLines(up: false)
        check("selected lines move together", selection.text == "a\nd\nb\nc"
            && selection.textView.selectedRange() == NSRange(location: 4, length: 3))
    }

    private static func draggingItems() {
        func drop(_ text: String, line: Int, before boundary: Int, indent: Int) -> String? {
            let doc = ListDocument(text)
            return doc.movingBlock(doc.block(at: line), toBoundary: boundary, indent: indent)?.lines.joined(separator: "\n")
        }
        func levels(_ text: String, dragging line: Int, at boundary: Int) -> [Int] {
            let doc = ListDocument(text)
            let removed = doc.removalRange(for: doc.block(at: line))
            return doc.removing(removed).dropLevels(at: ListDocument.boundary(boundary, without: removed)).map(\.indent)
        }
        check("an item dropped at the top becomes the first", drop("- a\n- b\n- c", line: 2, before: 0, indent: 0) == "- c\n- a\n- b")
        check("an item dropped at the end becomes the last", drop("- a\n- b\n- c", line: 0, before: 3, indent: 0) == "- b\n- c\n- a")
        check("its children are dropped with it", drop("- a\n- b\n  - c\n- d", line: 1, before: 4, indent: 0) == "- a\n- d\n- b\n  - c")
        check("dropped among nested items it takes their level", drop("- a\n  - b\n- c", line: 2, before: 2, indent: 2) == "- a\n  - b\n  - c")
        check("dropped out of a nested list it loses the indent, children too",
              drop("- a\n  - b\n    - c\n- d", line: 1, before: 4, indent: 0) == "- a\n- d\n- b\n  - c")
        check("dropping an item where it is changes nothing", drop("- a\n- b", line: 0, before: 1, indent: 0) == nil)
        check("an item can't be dropped inside itself", drop("- a\n  - b\n  - c", line: 0, before: 2, indent: 0) == nil)
        check("numbered: the first item dropped at the end", drop("1. a\n2. b\n3. c", line: 0, before: 3, indent: 0) == "1. b\n2. c\n3. a")
        check("numbered: the last item dropped at the top", drop("1. a\n2. b\n3. c", line: 2, before: 0, indent: 0) == "1. c\n2. a\n3. b")
        check("numbered: both lists are renumbered", drop("1. a\n2. b\n3. c\n\ntext\n\n1. x\n2. y", line: 1, before: 7, indent: 0)
            == "1. a\n2. c\n\ntext\n\n1. x\n2. b\n3. y")
        check("a bullet keeps its marker in a numbered list", drop("1. a\n2. b\n\n- x", line: 3, before: 1, indent: 0) == "1. a\n- x\n2. b\n")

        check("after a nested item: its level or any ancestor's", levels("- a\n  - b\n- c", dragging: 2, at: 2) == [0, 2])
        check("before a child: only that child's level", levels("- a\n  - b\n- c", dragging: 2, at: 1) == [2])
        check("between siblings: their level", levels("- a\n- b\n- c", dragging: 2, at: 1) == [0])
        check("no drop next to plain text", levels("- a\n\ntext\nmore", dragging: 0, at: 2).isEmpty)
        check("fenced code is not a list", ListDocument("```\n- a\n```\n- b").markers.map { $0 != nil } == [false, false, false, true])
        check("a longer fence is closed only by one as long",
              ListDocument("````md\n```\n1. z\n```\n````\n1. a").markers.map { $0 != nil } == [false, false, false, false, false, true])
        check("a fence may open on an item's own line",
              ListDocument("- ```sh\n  1. no\n  ```\n\n1. a\n1. b").markers.map { $0 != nil } == [true, false, false, false, true, true])

        // An item is dragged with everything that belongs to it.
        check("an item's fenced code moves with it, tabs intact",
              drop("- x\n- build\n  ```make\n  all:\n  \tgcc\n\n  y\n  ```\n- z", line: 1, before: 0, indent: 0)
                == "- build\n  ```make\n  all:\n  \tgcc\n\n  y\n  ```\n- x\n- z")
        check("so do its later paragraphs", drop("- a\n\n  more about a\n- b", line: 0, before: 4, indent: 0) == "- b\n- a\n\n  more about a")
        check("and text continuing its paragraph", drop("- a\nwrapped\n- b", line: 0, before: 3, indent: 0) == "- b\n- a\nwrapped")
        check("tabs in an item's own indent survive a move at the same level", drop("- x\n- a\n\t- b", line: 1, before: 0, indent: 0) == "- a\n\t- b\n- x")
        check("no drop between an item and its own content", levels("- x\n  ```\n  code\n  ```\n- y", dragging: 4, at: 1).isEmpty
            && levels("- x\n  more about x\n- y\n- z", dragging: 3, at: 1).isEmpty)
        check("but after that content", levels("- x\n  ```\n  code\n  ```\n- y\n- z", dragging: 5, at: 4) == [0])

        // Loose lists: the blank line that sets an item apart travels with it.
        check("loose: the first item dropped at the end", drop("1. a\n\n2. b\n\n3. c", line: 0, before: 5, indent: 0) == "1. b\n\n2. c\n\n3. a")
        check("loose: a middle item dropped at the top", drop("1. a\n\n2. b\n\n3. c", line: 2, before: 0, indent: 0) == "1. b\n\n2. a\n\n3. c")
        check("loose: the last item dropped at the top", drop("- a\n\n- b\n\n- c", line: 4, before: 0, indent: 0) == "- c\n\n- a\n\n- b")
    }

    /// Drives the editor's own drag loop with events posted to this app's queue (nothing leaves the process),
    /// and saves what the grip and the insertion bar look like to /tmp for a visual check.
    private static func draggingInTheEditor() {
        let editor = EditorController(text: "- a\n  - b\n- c\n\n1. x\n2. y", styler: styler())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 190), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        guard let content = window.contentView, let layoutManager = editor.textView.layoutManager else { return }
        editor.scrollView.frame = content.bounds
        content.addSubview(editor.scrollView)
        let tv = editor.textView
        layoutManager.ensureLayout(for: editor.container)
        let c = (editor.text as NSString).range(of: "- c").location
        guard let grip = tv.gripRect(forItemAt: c), let first = tv.gripRect(forItemAt: 0) else {
            check("list items have a grip", false)
            return
        }
        func event(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: tv.convert(point, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        let start = NSPoint(x: grip.midX, y: grip.midY), end = NSPoint(x: first.midX, y: first.minY - 1)
        guard let move = event(.mouseMoved, at: start), let down = event(.leftMouseDown, at: start),
              let drag = event(.leftMouseDragged, at: end), let up = event(.leftMouseUp, at: end) else { return }

        tv.mouseMoved(with: move)
        snapshot(content, to: "/tmp/sidecar-dev-grip.png")
        // The drag is waiting in the queue when the loop starts; the timer fires inside the loop, once it
        // has taken the drag in: a picture, then the release.
        NSApp.postEvent(drag, atStart: false)
        nonisolated(unsafe) let release = up
        let timer = Timer(timeInterval: 0.1, repeats: false) { _ in
            MainActor.assumeIsolated { snapshot(content, to: "/tmp/sidecar-dev-drop.png") }
            NSApp.postEvent(release, atStart: false)
        }
        RunLoop.main.add(timer, forMode: .common)
        tv.mouseDown(with: down)
        check("dragging an item's grip above the first item moves it there", editor.text == "- c\n- a\n  - b\n\n1. x\n2. y")
        editor.scrollView.removeFromSuperview()
    }

    private static func snapshot(_ view: NSView, to path: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        // Light text on a dark ground, as on dark glass.
        view.appearance = NSAppearance(named: .darkAqua)
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor(white: 0.16, alpha: 1).setFill()
            NSRect(origin: .zero, size: rep.size).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private static func numbering() {
        func typing(_ text: String, caretAfter needle: String, _ action: (MarkdownTextView) -> Void) -> String {
            let editor = EditorController(text: text, styler: styler())
            editor.textView.setSelectedRange(NSRange(location: NSMaxRange((text as NSString).range(of: needle)), length: 0))
            action(editor.textView)
            return editor.text
        }
        check("Return in the middle of a numbered list renumbers the rest",
              typing("1. a\n2. b\n3. c", caretAfter: "a") { $0.insertNewline(nil) } == "1. a\n2. \n3. b\n4. c")
        check("Tab renumbers the items left behind",
              typing("1. a\n2. b\n3. c", caretAfter: "b") { $0.insertTab(nil) } == "1. a\n   1. b\n2. c")
        check("⇧Tab renumbers the list it joins",
              typing("1. a\n   1. b\n2. c", caretAfter: "b") { $0.insertBacktab(nil) } == "1. a\n2. b\n3. c")
        check("nested numbering is independent",
              typing("1. a\n   1. x\n   2. y\n2. b", caretAfter: "a") { $0.insertNewline(nil) } == "1. a\n2. \n   1. x\n   2. y\n3. b")
        check("other lists keep their numbers as written",
              typing("1. x\n1. y\n\ntext\n\n1. a\n2. b", caretAfter: "a") { $0.insertNewline(nil) } == "1. x\n1. y\n\ntext\n\n1. a\n2. \n3. b")
        check("a list that doesn't start at 1 keeps its start",
              typing("7. a\n8. b", caretAfter: "a") { $0.insertNewline(nil) } == "7. a\n8. \n9. b")
        check("a fence ends the list above it",
              typing("1. a\n\n```sh\nmake\n```\n\n1. other\n1. list", caretAfter: "a") { $0.insertNewline(nil) }
                == "1. a\n2. \n\n```sh\nmake\n```\n\n1. other\n1. list")
        check("so do a quote and a rule", typing("1. a\n> q\n1. x\n1. y\n---\n1. z\n1. w", caretAfter: "a") { $0.insertNewline(nil) }
            == "1. a\n2. \n> q\n1. x\n1. y\n---\n1. z\n1. w")
        check("Tab in a loose list renumbers the items left behind",
              typing("1. a\n\n2. b\n\n3. c", caretAfter: "b") { $0.insertTab(nil) } == "1. a\n\n   1. b\n\n2. c")
        let nine = (1...9).map { "\($0). i\($0)" }.joined(separator: "\n") + "\n   - child\n   ```\n   \tcode\n   ```"
        check("a number growing wider takes the item's children and code along",
              typing(nine, caretAfter: "i1") { $0.insertNewline(nil) }.hasSuffix("10. i9\n    - child\n    ```\n    \tcode\n    ```"))
        check("numbers in fenced code are left alone",
              typing("1. a\n```\n1. z\n1. z\n```", caretAfter: "a") { $0.insertNewline(nil) } == "1. a\n2. \n```\n1. z\n1. z\n```")
    }

    private static func sourceMapCalibration() {
        // A lazy continuation line with an escape: bold / code must land on the right characters.
        let text = "- a\nx **b** \\* `d`"
        let out = styler().render(text)
        let ns = text as NSString
        let b = ns.range(of: "b", options: .backwards).location
        let d = ns.range(of: "d").location
        let boldFont = out.attribute(.font, at: b, effectiveRange: nil) as? NSFont
        check("bold on a continuation line", boldFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        check("inline code on a continuation line", out.attribute(.mdInlineCode, at: d, effectiveRange: nil) != nil)
        let emoji = styler().render("😀 **x**")
        let x = ("😀 **x**" as NSString).range(of: "x").location
        let emojiFont = emoji.attribute(.font, at: x, effectiveRange: nil) as? NSFont
        check("bold after an emoji (surrogate pair)", emojiFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)
    }

    private static func listRendering() {
        let s = styler()
        func font(_ text: String, at index: Int) -> CGFloat {
            (s.render(text).attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
        }
        func indent(_ text: String, line: Int) -> CGFloat {
            let ns = text as NSString
            let start = ns.lineRanges(in: NSRange(location: 0, length: ns.length))[line].location
            return (s.render(text).attribute(.paragraphStyle, at: start, effectiveRange: nil) as? NSParagraphStyle)?
                .firstLineHeadIndent ?? -1
        }
        // "- a\n  - " in CommonMark is a setext heading "a"; while typing a list it must stay an item.
        check("an empty nested item doesn't turn the line above into a heading", font("- a\n  - ", at: 2) == s.size)
        check("nor does a lone marker under a paragraph", font("text\n- ", at: 0) == s.size)
        check("a lone marker under a paragraph is a list item", s.render("text\n- ").attribute(.mdBullet, at: 5, effectiveRange: nil) != nil)
        check("the empty nested item is drawn as a nested bullet", indent("- a\n  - ", line: 1) > 0)
        check("a nested item numbered 2 still nests", indent("1. a\n   2. b", line: 1) > 0)
        let one = indent("- a\n  - b\n    - c", line: 1), two = indent("- a\n  - b\n    - c", line: 2)
        check("nesting is indented by a full step per level", one >= s.size * 1.4 && abs(two - one * 2) < 0.5)
        check("top-level items aren't indented", indent("- a\n  - b", line: 0) == 0)
        let wrapped = "- a\n  - b\n    more"
        check("an item's continuation lines align with its text", indent(wrapped, line: 2) > indent(wrapped, line: 1))
        check("setext headings still work", font("Title\n===", at: 0) > s.size)
    }

    private static func closeAndReopen() {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        write("alpha", to: folder.appendingPathComponent("A.md"))
        write("beta", to: folder.appendingPathComponent("B.md"))
        let store = NoteStore(folder: folder)
        guard store.notes.count == 2, let a = store.notes.first(where: { $0.fileName == "A.md" }),
              let b = store.notes.first(where: { $0.fileName == "B.md" }) else {
            check("store loads notes", false)
            return
        }
        let result = store.close(a)
        check("close sends the file to the Trash", result == .reopenable && !exists(a.url))
        check("⌘Z can reopen after closing", store.canReopen)
        store.reopenLastClosed()
        check("reopen restores the note and its file", store.notes.contains { $0 === a } && exists(a.url)
            && store.selected === a)

        _ = store.close(a)
        let trashed = store.debugLastTrashedURL
        b.editor.textView.setSelectedRange(NSRange(location: 4, length: 0))
        b.editor.textView.insertText("!", replacementRange: NSRange(location: 4, length: 0))
        check("editing any note makes ⌘Z undo text again", !store.canReopen)
        if let trashed { try? FileManager.default.removeItem(at: trashed) }   // don't leave test files in the Trash

        // ⌘W → ⌘T → ⌘Z: the reopened note replaces the blank one instead of leaving an "Untitled" tab.
        write("gamma", to: folder.appendingPathComponent("C.md"))
        let store2 = NoteStore(folder: folder)
        guard let c = store2.notes.first(where: { $0.fileName == "C.md" }) else { return }
        _ = store2.close(c)
        let cTrashed = store2.debugLastTrashedURL
        let blank = store2.newNote()
        // Another file took C's name meanwhile: the reopened note must not overwrite it.
        write("other", to: c.url)
        store2.reopenLastClosed()
        check("reopen drops the blank note that was selected", !store2.notes.contains { $0 === blank })
        let other = try? String(contentsOf: folder.appendingPathComponent("C.md"), encoding: .utf8)
        check("reopen never overwrites a file that took the name", other == "other" && exists(c.url) && c.url.lastPathComponent != "C.md")
        _ = cTrashed
    }

    private static func blankNotesAreDiscarded() {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        write("keep", to: folder.appendingPathComponent("K.md"))
        let store = NoteStore(folder: folder)
        guard let keep = store.notes.first else { return }
        let blank = store.newNote()
        check("new note is selected", store.selected === blank && store.notes.count == 2)
        store.select(keep)
        check("leaving a blank note discards it", store.notes.count == 1 && !store.notes.contains { $0 === blank })
        let blank2 = store.newNote()
        store.discardSelectedIfBlank()
        check("hiding with a blank note discards it", !store.notes.contains { $0 === blank2 } && store.selected === keep)
    }

    private static func legacyEncodingIsKept() {
        let folder = tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("S.md")
        try? "日本語のメモ".data(using: .shiftJIS)?.write(to: url)
        let store = NoteStore(folder: folder)
        guard let note = store.notes.first else {
            check("Shift_JIS note loads", false)
            return
        }
        check("Shift_JIS note loads", note.editor.text == "日本語のメモ")
        note.editor.textView.insertText("です", replacementRange: NSRange(location: 6, length: 0))
        note.save()
        let data = (try? Data(contentsOf: url)) ?? Data()
        check("saved back as Shift_JIS", String(data: data, encoding: .shiftJIS) == "日本語のメモです"
            && String(data: data, encoding: .utf8) == nil)
    }

    private static func panelPlacement() {
        let laptop = DisplayInfo(id: "A", frame: NSRect(x: 0, y: 0, width: 1512, height: 982),
                                 visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949))
        let wide = DisplayInfo(id: "B", frame: NSRect(x: 1512, y: 0, width: 3440, height: 1440),
                               visibleFrame: NSRect(x: 1512, y: 0, width: 3440, height: 1410))

        let frame = NSRect(x: 100, y: 300, width: 500, height: 600)
        let left = PanelPlacement(frame: frame, in: laptop.visibleFrame)
        check("a placement reproduces its frame", left.frame(in: laptop.visibleFrame) == frame)
        let moved = left.frame(in: wide.visibleFrame)
        check("a panel on the left keeps its distance to the left and top edges",
              !left.anchorsRight && moved.minX == wide.visibleFrame.minX + 100 && moved.maxY == wide.visibleFrame.maxY - 49)
        let right = PanelPlacement(frame: NSRect(x: 4400, y: 100, width: 500, height: 600), in: wide.visibleFrame)
        check("a panel on the right keeps its distance to the right edge",
              right.anchorsRight && right.frame(in: laptop.visibleFrame).maxX == laptop.visibleFrame.maxX - 52)
        let huge = PanelPlacement(frame: NSRect(x: 1600, y: 0, width: 3000, height: 1400), in: wide.visibleFrame)
        let fitted = huge.frame(in: laptop.visibleFrame)
        check("a panel larger than the display is fitted into it", laptop.visibleFrame.contains(fitted)
            && fitted.size == laptop.visibleFrame.size)
        let astray = PanelPlacement(width: 400, height: 500, anchorsRight: false, sideMargin: -300, topMargin: -80)
        check("a panel left partly off screen comes back whole", laptop.visibleFrame.contains(astray.frame(in: laptop.visibleFrame)))

        // Each display remembers its own placement.
        let suite = "sidecar-selftest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PanelPlacementStore(defaults: defaults)
        check("first launch: at the right edge", PanelPlacementStore.resolve(store.saved, on: laptop) == .initial(in: laptop.visibleFrame))
        store.save(left, on: laptop)
        store.save(right, on: wide)
        check("the external display brings back its own placement", PanelPlacementStore.resolve(store.saved, on: wide) == right)
        check("and the built-in one its own", PanelPlacementStore.resolve(store.saved, on: laptop) == left)
        let other = DisplayInfo(id: "C", frame: NSRect(x: 0, y: 0, width: 1920, height: 1080),
                                visibleFrame: NSRect(x: 0, y: 0, width: 1920, height: 1050))
        check("a new display starts from the placement used last", PanelPlacementStore.resolve(store.saved, on: other) == right)
        let scaled = DisplayInfo(id: "A", frame: NSRect(x: 0, y: 0, width: 1800, height: 1169),
                                 visibleFrame: NSRect(x: 0, y: 0, width: 1800, height: 1136))
        check("at another resolution a display starts from its own placement, not another display's",
              PanelPlacementStore.displayKey(scaled) != PanelPlacementStore.displayKey(laptop)
                && PanelPlacementStore.resolve(store.saved, on: scaled) == left)

        // Sliding out towards the nearer side edge.
        let hiddenLeft = PanelPlacement.offscreenFrame(for: frame, on: laptop.frame, others: [])
        check("a panel on the left slides out to the left", hiddenLeft.maxX < laptop.frame.minX && hiddenLeft.minY == frame.minY)
        let rightFrame = NSRect(x: 1000, y: 300, width: 440, height: 580)
        check("a panel on the right slides out to the right",
              PanelPlacement.offscreenFrame(for: rightFrame, on: laptop.frame, others: []).minX > laptop.frame.maxX)
        let short = PanelPlacement.offscreenFrame(for: rightFrame, on: laptop.frame, others: [wide.frame])
        check("towards a neighbouring display the slide stays short", short.minX == rightFrame.minX + 36)
        check("away from it the slide is full", PanelPlacement.offscreenFrame(for: frame, on: laptop.frame, others: [wide.frame]) == hiddenLeft)

        // Snapping while dragging.
        let area = laptop.visibleFrame
        let near = PanelPlacement.snapped(NSRect(x: 3, y: 400, width: 440, height: 500), in: area)
        check("near the left edge the panel snaps to it", near.minX == area.minX + PanelPlacement.edgeMargin && near.minY == 400)
        let corner = PanelPlacement.snapped(NSRect(x: 1070, y: 445, width: 440, height: 500), in: area)
        check("near a corner it snaps to both edges", corner.maxX == area.maxX - PanelPlacement.edgeMargin
            && corner.maxY == area.maxY - PanelPlacement.edgeMargin)
        let free = NSRect(x: 300, y: 200, width: 440, height: 500)
        check("away from the edges it stays where it is dropped", PanelPlacement.dragged(free, in: area, snapping: true) == free)
        let high = NSRect(x: 300, y: 700, width: 440, height: 500)
        check("the top never goes under the menu bar", PanelPlacement.dragged(high, in: area, snapping: true).maxY == area.maxY)
        check("not even when placed freely", PanelPlacement.dragged(high, in: area, snapping: false).maxY == area.maxY
            && PanelPlacement.dragged(free, in: area, snapping: false) == free)
    }

    /// The part of the tab bar the tabs leave empty must reach the window-drag view, not the tabs' scroll view.
    private static func tabBarDragsWindow() {
        let folder = tempFolder()
        write("one", to: folder.appendingPathComponent("A.md"))
        write("two", to: folder.appendingPathComponent("B.md"))
        let store = NoteStore(folder: folder)
        let host = NSHostingView(rootView: TabBar(store: store, onClose: { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 44), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            host.layoutSubtreeIfNeeded()
            func hit(_ x: CGFloat) -> NSView? { host.hitTest(NSPoint(x: x, y: 20)) }
            check("the empty part of the tab bar drags the window", hit(400) is WindowDragArea.DragView)
            check("a tab does not", hit(40) != nil && !(hit(40) is WindowDragArea.DragView))
            window.contentView = nil
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static func linkPolicy() {
        let base = tempFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let folder = base.appendingPathComponent("Notes"), outside = base.appendingPathComponent("Notes2")
        for dir in ["Notes/assets", "Notes/X.app", "Notes/dir.md", "Notes2"] {
            try? fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        for name in ["A b.md", "assets/i.PNG", "run.command", "run.sh", "page.html", "plain", "exec.md"] {
            write("x", to: folder.appendingPathComponent(name))
        }
        write("x", to: outside.appendingPathComponent("o.md"))
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("exec.md").path)
        func link(_ name: String, to target: URL) {
            try? fm.createSymbolicLink(at: folder.appendingPathComponent(name), withDestinationURL: target)
        }
        link("app.md", to: folder.appendingPathComponent("X.app"))
        link("out.md", to: outside.appendingPathComponent("o.md"))
        link("outdir", to: outside)
        link("in.md", to: folder.appendingPathComponent("A b.md"))
        if let data = try? folder.appendingPathComponent("X.app").bookmarkData(options: .suitableForBookmarkFile) {
            try? URL.writeBookmarkData(data, to: folder.appendingPathComponent("alias.md"))
        }

        func action(_ link: String) -> LinkAction { LinkPolicy.action(for: link, in: folder) }
        func opens(_ link: String, _ name: String) -> Bool {
            if case .open(let url) = action(link) { return url.isFileURL && url.path.hasSuffix("/Notes/" + name) }
            return false
        }
        func reveals(_ link: String, _ name: String) -> Bool {
            if case .reveal(let url) = action(link) { return url.path.hasSuffix(name) }
            return false
        }
        for link in ["https://example.com/a?b#c", "HTTP://example.com", "mailto:a@example.com"] {
            check("opens \(link)", action(link) == .open(URL(string: link)!))
        }
        check("opens a note next to it", opens("A%20b.md", "A b.md") && opens("A b.md", "A b.md"))
        check("opens an image in assets", opens("assets/i.PNG", "assets/i.PNG"))
        check("opens a note by file URL", opens(folder.appendingPathComponent("A b.md").absoluteString, "A b.md"))
        check("opens a note through a link that stays inside", opens("in.md", "A b.md") && opens("assets/../A b.md", "A b.md"))
        for name in ["X.app", "run.command", "run.sh", "page.html", "plain", "exec.md", "dir.md", "alias.md"] {
            check("only reveals \(name)", reveals(name, "/Notes/" + name)
                && reveals(folder.appendingPathComponent(name).absoluteString, "/Notes/" + name))
        }
        check("only reveals what a symbolic link disguises", reveals("app.md", "/Notes/X.app"))
        for link in ["../Notes2/o.md", "%2E%2E/Notes2/o.md", "out.md", "outdir/o.md", "assets/../../Notes2/o.md",
                     outside.appendingPathComponent("o.md").absoluteString,
                     folder.absoluteString + "/../Notes2/o.md"] {
            check("only reveals a file outside the folder (\(link.suffix(20)))", reveals(link, "/Notes2/o.md"))
        }
        for link in ["smb://host/share", "x-apple.systempreferences:", "javascript:alert(1)", "ftp://host/a.md",
                     "file://host/a.md", "missing.md", "//host/a.md"] {
            check("refuses \(link)", action(link) == .refuse)
        }
    }

    private static func clickingLinks() {
        let editor = EditorController(text: "\n[label](smb://host/share)", styler: styler())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 190), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        guard let content = window.contentView else { return }
        editor.scrollView.frame = content.bounds
        content.addSubview(editor.scrollView)
        defer { editor.scrollView.removeFromSuperview() }
        editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        editor.layoutManager.ensureLayout(for: editor.container)
        let glyph = editor.layoutManager.glyphIndexForCharacter(at: 3)
        let rect = editor.layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: editor.container)
        let origin = editor.textView.textContainerOrigin
        var clicked: [String] = []
        editor.textView.openLink = { clicked.append($0) }
        let point = NSPoint(x: rect.midX + origin.x, y: rect.midY + origin.y)
        guard let down = NSEvent.mouseEvent(with: .leftMouseDown, location: editor.textView.convert(point, to: nil),
                                            modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                            clickCount: 1, pressure: 1) else { return }
        editor.textView.mouseDown(with: down)
        check("⌘-click hands the link's target over", clicked == ["smb://host/share"])
    }

    private static func remoteImagePolicy() {
        func allows(_ url: String, _ addresses: [RemoteImagePolicy.Address] = [[93, 184, 216, 34]]) -> Bool {
            RemoteImagePolicy.allows(URL(string: url)!) { _ in addresses }
        }
        check("images: public HTTPS host", allows("https://example.com/a.png"))
        check("images: not over HTTP", !allows("http://example.com/a.png"))
        check("images: not from local names", !allows("https://localhost/a") && !allows("https://a.localhost./a")
            && !allows("https://printer.local/a"))
        check("images: not from a host that doesn't resolve", !allows("https://example.com/a.png", []))
        check("images: every address must be public", !allows("https://example.com/a", [[93, 184, 216, 34], [10, 0, 0, 1]]))
        // Literal addresses go through the system's own parser, no lookup involved.
        for host in ["127.0.0.1", "127.1", "2130706433", "0x7f000001", "0.0.0.0", "10.1.2.3", "172.16.0.1", "172.31.255.1",
                     "192.168.1.1", "169.254.169.254", "100.64.0.1", "224.0.0.1", "[::1]", "[::]", "[fe80::1]", "[fd00::1]",
                     "[ff02::1]", "[::ffff:127.0.0.1]", "[::ffff:192.168.1.1]", "[64:ff9b::10.0.0.1]", "[2002:7f00:1::]"] {
            check("images: not from \(host)", !RemoteImagePolicy.allows(URL(string: "https://\(host)/a.png")!))
        }
        for host in ["1.1.1.1", "172.32.0.1", "192.169.0.1", "[2606:4700::1111]", "[::ffff:1.1.1.1]"] {
            check("images: allowed from \(host)", RemoteImagePolicy.allows(URL(string: "https://\(host)/a.png")!))
        }
    }

    /// Answers requests in-process: nothing reaches the network.
    private final class StubServer: URLProtocol {
        nonisolated(unsafe) static var requested: [String] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let client, let url = request.url else { return }
            StubServer.requested.append(url.absoluteString)
            func respond(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
                HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            }
            if url.path.hasPrefix("/to/") {
                let target = URL(string: "https://\(url.lastPathComponent)/ok")!
                client.urlProtocol(self, wasRedirectedTo: URLRequest(url: target),
                                   redirectResponse: respond(302, ["Location": target.absoluteString]))
                return
            }
            let tooLarge = RemoteImageLoader.maxBytes + 1
            let headers = url.path == "/announced" ? ["Content-Length": "\(tooLarge)"] : [:]
            client.urlProtocol(self, didReceive: respond(200, headers), cacheStoragePolicy: .allowed)
            client.urlProtocol(self, didLoad: Data(count: url.path == "/endless" ? tooLarge : 3))
            client.urlProtocolDidFinishLoading(self)
        }
    }

    private static func remoteImageLoading() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        let loader = RemoteImageLoader(configuration: configuration) { url in
            RemoteImagePolicy.allows(url) { $0 == "inside.test" ? [[10, 0, 0, 1]] : [[93, 184, 216, 34]] }
        }
        func load(_ url: String) -> Int? {
            nonisolated(unsafe) var size: Int?
            let done = DispatchSemaphore(value: 0)
            loader.load(URL(string: url)!) { data in
                size = data?.count
                done.signal()
            }
            if done.wait(timeout: .now() + 5) == .timedOut { check("images: \(url) finishes", false) }
            return size
        }
        StubServer.requested = []
        check("images: fetched from a public host", load("https://img.test/ok") == 3)
        check("images: redirect to a public host followed", load("https://img.test/to/cdn.test") == 3)
        check("images: refused host", load("https://inside.test/ok") == nil)
        check("images: redirect to a refused host", load("https://img.test/to/inside.test") == nil)
        check("images: a refused host is never contacted", !StubServer.requested.contains { $0.contains("//inside.test") }
            && StubServer.requested.count == 4)
        check("images: too large by its header", load("https://img.test/announced") == nil)
        check("images: too large without saying so", load("https://img.test/endless") == nil)
    }

    private static func deepNesting() {
        func isPlain(_ out: NSAttributedString, _ at: Int) -> Bool {
            out.attribute(.mdQuote, at: at, effectiveRange: nil) == nil && out.attribute(.mdMarker, at: at, effectiveRange: nil) == nil
        }
        func isBold(_ out: NSAttributedString, _ at: Int) -> Bool {
            (out.attribute(.font, at: at, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true
        }
        let few = styler().render(String(repeating: ">", count: 50) + " a")
        check("50 nested quotes are still styled", few.attribute(.mdQuote, at: 0, effectiveRange: nil) != nil)
        let reference = styler().render("[label][id]\n\n" + String(repeating: ">", count: 200) + " a\n\n[id]: https://example.com\n\nb")
        check("a link definition after a block nested too deep still counts",
              reference.attribute(.mdLink, at: 1, effectiveRange: nil) as? String == "https://example.com" && isPlain(reference, 13))
        for depth in [3_000, 10_000, 50_000] {
            func times(_ s: String) -> String { String(repeating: s, count: depth) }
            let staircase = (0..<depth / 50).map { String(repeating: " ", count: $0 * 2) + "- a" }.joined(separator: "\n")
            let cases = [
                "quotes": times(">") + " a", "spaced quotes": times("> ") + "a", "quotes in lists": times("- > ") + "a",
                "list markers": times("- ") + "a", "nested list": staircase,
                "emphasis": times("*a ") + times("a*"), "strong": times("**") + "a" + times("**"),
                "leading blanks": times(" ") + "- a", "images": times("![") + "a" + times("](b)"), "links": times("[") + "a" + times("](b)"),
            ]
            for (name, text) in cases.sorted(by: { $0.key < $1.key }) {
                log("rendering \(depth) \(name)")   // the last line in the log if this crashes
                let started = Date()
                let note = "**x**\n\n" + text + "\n\n**y**"
                let out = styler().render(note)
                let time = Date().timeIntervalSince(started)
                check("\(depth) \(name): neighbours styled (\(Int(time * 1000)) ms)",
                      isBold(out, 2) && isBold(out, (note as NSString).length - 3))
                if name == "quotes" { check("\(depth) quotes stay plain", isPlain(out, 7)) }
            }
            // The way it reaches the app: a file in the notes folder, opened, laid out and edited.
            let folder = tempFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            write(times(">") + " a", to: folder.appendingPathComponent("deep.md"))
            let started = Date()
            let store = NoteStore(folder: folder)
            guard let editor = store.notes.first?.editor else { return check("the deep note loads", false) }
            editor.layoutManager.ensureLayout(for: editor.container)
            editor.textView.insertText("b", replacementRange: NSRange(location: depth, length: 0))
            check("a note with \(depth) quotes opens and can be edited (\(Int(Date().timeIntervalSince(started) * 1000)) ms)",
                  editor.text.hasSuffix("b a"))
        }
    }

    // MARK: Helpers

    private static func styler() -> MarkdownStyler { MarkdownStyler() }

    private static func fontSize(_ editor: EditorController, at index: Int) -> CGFloat {
        (editor.storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
    }

    private static func tempFolder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sidecar-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func write(_ text: String, to url: URL) {
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private static func check(_ name: String, _ ok: Bool) {
        if !ok { failures += 1 }
        log("\(ok ? "PASS" : "FAIL") \(name)")
    }

    private static func log(_ message: String) {
        DevLog.write("[selftest] " + message)
    }
}
