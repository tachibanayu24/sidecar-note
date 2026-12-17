import Foundation

/// The marker of a list item line ("- ", "3. ", "- [ ] ").
struct ListMarker: Equatable {
    /// Leading whitespace in columns.
    var indent: Int
    /// Ordered items: the number, its place in the line (UTF-16) and the delimiter after it.
    var number: Int?
    var numberRange: NSRange?
    var delimiter: String?

    var isOrdered: Bool { number != nil }

    /// Whether two items can belong to one list: CommonMark starts a new list when the kind or delimiter changes.
    func continues(_ other: ListMarker) -> Bool {
        indent == other.indent && isOrdered == other.isOrdered && delimiter == other.delimiter
    }
}

/// The lines of a note after a list edit, and where each old line went.
struct ListEdit: Equatable {
    var lines: [String]
    var lineMap: [Int]
}

/// A note as lines, with what the list commands need to know about them: which lines are list items, which
/// lines belong to an item, and how to move items around. Pure text in, pure text out.
struct ListDocument {
    let lines: [String]
    /// The marker of each list item line; nil for other lines and inside fenced code.
    let markers: [ListMarker?]
    /// For lines of fenced code (fence lines included): the line the fence opens on. A fence can open on an
    /// item's own line ("- ```sh"); that line is the item, not code.
    private let codeOpener: [Int?]

    static let prefix = try! NSRegularExpression(
        pattern: #"^(?<indent>[ \t]*)(?:(?<quote>>[ \t]?)|(?:(?<bullet>[-*+])|(?<num>\d{1,9})(?<delim>[.)]))[ \t]+(?<box>\[[ xX]\](?:[ \t]+|$))?)"#)

    init(_ text: String) {
        self.init(lines: text.components(separatedBy: "\n"))
    }

    init(lines: [String]) {
        self.lines = lines
        var markers: [ListMarker?] = []
        var codeOpener: [Int?] = []
        var fence: (character: Character, length: Int, opener: Int)?
        for (i, line) in lines.enumerated() {
            if let open = fence {
                markers.append(nil)
                codeOpener.append(open.opener)
                // Closed by a line of at least as many of the same character and nothing else.
                let body = ListDocument.unindented(line).filter { $0 != " " && $0 != "\t" && $0 != "\r" }
                if body.count >= open.length, body.allSatisfy({ $0 == open.character }) { fence = nil }
                continue
            }
            let marker = ListDocument.marker(of: line)
            var content = ListDocument.unindented(line)
            if marker != nil, let m = ListDocument.match(line) {
                content = ListDocument.unindented((line as NSString).substring(from: m.range.length))
            }
            if let start = ListDocument.fence(startingIn: content) {
                fence = (start.character, start.length, i)
                markers.append(marker)
                codeOpener.append(marker == nil ? i : nil)
            } else {
                markers.append(marker)
                codeOpener.append(nil)
            }
        }
        self.markers = markers
        self.codeOpener = codeOpener
    }

    var text: String { lines.joined(separator: "\n") }

    /// Where line `index` starts in the text (UTF-16); `lines.count` gives the position after the last line.
    func start(ofLine index: Int) -> Int {
        lines.prefix(index).reduce(0) { $0 + ($1 as NSString).length + 1 }
    }

    // MARK: Lines

    static func match(_ line: String) -> NSTextCheckingResult? {
        prefix.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
    }

    /// The marker of a list item line; nil for anything else (quotes included).
    static func marker(of line: String) -> ListMarker? {
        guard let m = match(line), m.range(withName: "quote").location == NSNotFound else { return nil }
        var marker = ListMarker(indent: indentWidth(line))
        let num = m.range(withName: "num")
        if num.location != NSNotFound {
            let ns = line as NSString
            marker.number = Int(ns.substring(with: num)) ?? 0
            marker.numberRange = num
            marker.delimiter = ns.substring(with: m.range(withName: "delim"))
        }
        return marker
    }

    private static func isIndent(_ c: Character) -> Bool { c == " " || c == "\t" }

    private static func unindented(_ line: String) -> Substring { line.drop(while: isIndent) }

    /// The code fence `text` starts with: three or more backticks or tildes (a backtick fence's info string
    /// has no backticks, which also tells it from inline code).
    private static func fence(startingIn text: Substring) -> (character: Character, length: Int)? {
        guard let character = text.first, character == "`" || character == "~" else { return nil }
        let run = text.prefix { $0 == character }
        guard run.count >= 3, !(character == "`" && text.dropFirst(run.count).contains("`")) else { return nil }
        return (character, run.count)
    }

    /// Leading whitespace in columns (tabs stop every 4, as in CommonMark).
    static func indentWidth(_ line: String) -> Int {
        var width = 0
        for c in line {
            if c == " " { width += 1 } else if c == "\t" { width += 4 - width % 4 } else { break }
        }
        return width
    }

    /// `line` moved `delta` columns in or out. Indents written with tabs come back as spaces — except in
    /// code (`keepingTabs`), where the tabs are content: there only leading spaces are added or taken away.
    static func reindent(_ line: String, by delta: Int, keepingTabs: Bool = false) -> String {
        guard delta != 0 else { return line }
        if keepingTabs {
            if delta > 0 { return String(repeating: " ", count: delta) + line }
            return String(line.dropFirst(min(-delta, line.prefix { $0 == " " }.count)))
        }
        return String(repeating: " ", count: max(0, indentWidth(line) + delta)) + unindented(line)
    }

    private static func setNumber(_ number: Int, in line: String) -> String {
        guard let range = marker(of: line)?.numberRange else { return line }
        return (line as NSString).replacingCharacters(in: range, with: String(number))
    }

    func isBlank(_ i: Int) -> Bool {
        lines[i].allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }

    private func isCode(_ i: Int) -> Bool { codeOpener[i] != nil }

    private func indent(_ i: Int) -> Int { ListDocument.indentWidth(lines[i]) }

    /// A line that starts a block of its own even right under a paragraph: heading, quote, rule.
    private func interruptsParagraph(_ i: Int) -> Bool {
        let text = ListDocument.unindented(lines[i])
        if text.hasPrefix("#") || text.hasPrefix(">") { return true }
        let marks = text.filter { !$0.isWhitespace }
        return marks.count >= 3 && (marks.allSatisfy { $0 == "-" } || marks.allSatisfy { $0 == "*" } || marks.allSatisfy { $0 == "_" })
    }

    /// Text that continues the paragraph above it without being indented into it ("lazy continuation").
    private func continuesParagraph(_ i: Int) -> Bool {
        i > 0 && markers[i] == nil && !isCode(i) && !isBlank(i) && !isBlank(i - 1) && !isCode(i - 1)
            && !interruptsParagraph(i) && !interruptsParagraph(i - 1)
    }

    private func nextNonBlank(from i: Int) -> Int {
        var k = i
        while k < lines.count, isBlank(k) { k += 1 }
        return k
    }

    // MARK: Structure

    /// An item with everything that belongs to it: the deeper lines below (also past blank lines), fenced
    /// code that opens inside it, and text continuing its paragraphs.
    func block(at i: Int) -> Range<Int> {
        let base = indent(i)
        var end = i + 1
        while end < lines.count {
            if let opener = codeOpener[end] {
                // Its own fence line must be indented into the item; the rest of the code follows its opener.
                guard opener == end ? indent(end) > base : opener >= i else { break }
                end += 1
            } else if isBlank(end) {
                let next = nextNonBlank(from: end)
                guard next < lines.count, indent(next) > base, codeOpener[next].map({ $0 == next }) ?? true else { break }
                end = next
            } else if indent(end) > base || continuesParagraph(end) {
                end += 1
            } else {
                break
            }
        }
        return i..<end
    }

    /// The nearest item above `i` that satisfies `wanted`, within the same list: the walk stops at the first
    /// shallower item and at whatever ends the list.
    private func itemAbove(_ i: Int, indent base: Int, where wanted: (ListMarker) -> Bool) -> Int? {
        var k = i - 1
        while k >= 0 {
            defer { k -= 1 }
            if let opener = codeOpener[k] {
                // Code belongs to an item when its fence is indented into it (or opens on the item's line).
                if opener == k, indent(k) <= base { return nil }
                continue
            }
            if isBlank(k) { continue }
            if let m = markers[k] {
                if wanted(m) { return k }
                if m.indent < base { return nil }
            } else if indent(k) <= base, !continuesParagraph(k) {
                return nil
            }
        }
        return nil
    }

    func previousSibling(of i: Int) -> Int? {
        let base = indent(i)
        return itemAbove(i, indent: base) { $0.indent == base }
    }

    func parent(of i: Int) -> Int? {
        let base = indent(i)
        return itemAbove(i, indent: base) { $0.indent < base }
    }

    /// The item after `i`'s block at the same level (blank lines between them allowed).
    func nextSibling(of i: Int) -> Int? {
        let k = nextNonBlank(from: block(at: i).upperBound)
        guard k < lines.count, let m = markers[k], m.indent == indent(i) else { return nil }
        return k
    }

    /// Whether the item above `i` in its list continues the same numbering.
    private func followsOrderedSibling(_ i: Int) -> Bool {
        guard let m = markers[i], m.isOrdered, let p = previousSibling(of: i), let pm = markers[p] else { return false }
        return pm.continues(m)
    }

    // MARK: Moving

    /// ⌥↑ / ⌥↓ on a list item: it trades places with the sibling above / below, children included.
    func movingItem(at i: Int, up: Bool) -> ListEdit? {
        guard markers[i] != nil else { return nil }
        guard let first = up ? previousSibling(of: i) : i, let second = up ? i : nextSibling(of: i) else { return nil }
        let a = block(at: first), b = block(at: second)
        // Only the blank lines of a loose list may sit between the two.
        guard a.upperBound <= b.lowerBound, (a.upperBound..<b.lowerBound).allSatisfy(isBlank) else { return nil }
        let gap = a.upperBound..<b.lowerBound

        var swapped = Array(lines[b]) + Array(lines[gap]) + Array(lines[a])
        // The list keeps the number it started with.
        if let ma = markers[first], let mb = markers[second], let number = ma.number, mb.continues(ma) {
            swapped[0] = ListDocument.setNumber(number, in: swapped[0])
        }
        var out = lines
        out.replaceSubrange(a.lowerBound..<b.upperBound, with: swapped)
        var map = Array(lines.indices)
        for k in b { map[k] = a.lowerBound + (k - b.lowerBound) }
        for k in gap { map[k] = a.lowerBound + b.count + (k - gap.lowerBound) }
        for k in a { map[k] = a.lowerBound + b.count + gap.count + (k - a.lowerBound) }
        let touched = [a.lowerBound, a.lowerBound + b.count + gap.count]
        return ListEdit(lines: ListDocument(lines: out).renumbered(touching: touched), lineMap: map)
    }

    /// ⌥↑ / ⌥↓ anywhere else (plain text, several selected lines): the lines trade places with the line
    /// above / below. Numbered items among them are renumbered, the list keeping its first number.
    func movingLines(_ range: ClosedRange<Int>, up: Bool) -> ListEdit? {
        var out = lines
        var map = Array(lines.indices)
        // The line that jumps over the selection, and the first line of what ends up on top.
        let jumping: Int, top: Int
        if up {
            guard range.lowerBound > 0 else { return nil }
            jumping = range.lowerBound - 1
            top = range.lowerBound
            out.insert(out.remove(at: jumping), at: range.upperBound)
            for k in range { map[k] = k - 1 }
            map[jumping] = range.upperBound
        } else {
            // The empty last "line" is just the end of the note.
            jumping = range.upperBound + 1
            guard jumping < lines.count, !(jumping == lines.count - 1 && lines[jumping].isEmpty) else { return nil }
            top = jumping
            out.insert(out.remove(at: jumping), at: range.lowerBound)
            for k in range { map[k] = k + 1 }
            map[jumping] = range.lowerBound
        }
        let upper = min(jumping, range.lowerBound)
        if let was = markers[upper], let now = markers[top], let number = was.number, now.continues(was) {
            out[upper] = ListDocument.setNumber(number, in: out[upper])
        }
        let touched = Array(upper...min(max(jumping, range.upperBound) + 1, lines.count - 1))
        return ListEdit(lines: ListDocument(lines: out).renumbered(touching: touched), lineMap: map)
    }

    /// A level a dragged item can take at a drop position, and an existing item at that level.
    struct DropLevel: Equatable {
        var indent: Int
        var reference: Int
    }

    /// The levels an item dropped before line `b` can take, shallowest first; empty when `b` is not a place
    /// between list items. Meant for the note with the dragged block taken out (`removing`).
    func dropLevels(at b: Int) -> [DropLevel] {
        let next = b < lines.count ? markers[b].map { DropLevel(indent: $0.indent, reference: b) } : nil
        // The item the position is under: the nearest one above whose block reaches down to it.
        var above: Int?
        var k = b - 1
        while k >= 0 {
            if markers[k] != nil {
                if block(at: k).upperBound >= b { above = k }
                break
            }
            k -= 1
        }
        guard var item = above, let aboveIndent = markers[item]?.indent else { return next.map { [$0] } ?? [] }
        // Before a child of the item above, the only place is as that child's sibling.
        if let next, next.indent > aboveIndent { return [next] }
        var levels = [DropLevel(indent: aboveIndent, reference: item)]
        while let p = parent(of: item), let m = markers[p] {
            levels.append(DropLevel(indent: m.indent, reference: p))
            item = p
        }
        // Text or code below the position still belongs to one of these items: dropping here would hand it
        // to the dropped item.
        if next == nil, b < lines.count, levels.contains(where: { block(at: $0.reference).contains(b) }) { return [] }
        if let next {
            levels.removeAll { $0.indent <= next.indent }
            levels.append(next)
        }
        return levels.sorted { $0.indent < $1.indent }
    }

    /// What leaves with a dragged block: the block and, in a loose list, the blank lines that set it apart
    /// from the next item of its list (or, for the last item, from the one before).
    func removalRange(for dragged: Range<Int>) -> Range<Int> {
        let i = dragged.lowerBound
        guard let item = markers[i] else { return dragged }
        if let next = nextSibling(of: i), next > dragged.upperBound, markers[next]?.continues(item) == true {
            return i..<next
        }
        var before = i
        while before > 0, isBlank(before - 1) { before -= 1 }
        if before < i, let previous = previousSibling(of: i), markers[previous]?.continues(item) == true,
           self.block(at: previous).upperBound == before {
            return before..<dragged.upperBound
        }
        return dragged
    }

    func removing(_ range: Range<Int>) -> ListDocument {
        var rest = lines
        rest.removeSubrange(range)
        return ListDocument(lines: rest)
    }

    /// Line boundary `b` of this note as a boundary of the note without `removed`.
    static func boundary(_ b: Int, without removed: Range<Int>) -> Int {
        b <= removed.lowerBound ? b : max(removed.lowerBound, b - removed.count)
    }

    /// Drag and drop: `block` (an item with all that belongs to it) lands before line `b` at `indent`.
    /// Ordered lists on both ends are renumbered and keep the number they started with.
    func movingBlock(_ block: Range<Int>, toBoundary b: Int, indent target: Int) -> ListEdit? {
        guard let first = markers[block.lowerBound], b <= block.lowerBound || b >= block.upperBound, b <= lines.count
        else { return nil }
        let removed = removalRange(for: block)
        let at = ListDocument.boundary(b, without: removed)
        let delta = target - first.indent
        guard delta != 0 || at != removed.lowerBound else { return nil }
        let gapBefore = removed.lowerBound..<block.lowerBound, gapAfter = block.upperBound..<removed.upperBound
        let gap = Array(lines[gapBefore]) + Array(lines[gapAfter])

        var rest = lines
        rest.removeSubrange(removed)
        let restDoc = ListDocument(lines: rest)
        // Where the block was: the item that followed it takes over the start of the numbering.
        let follower = restDoc.nextNonBlank(from: removed.lowerBound)
        if let number = first.number, !followsOrderedSibling(block.lowerBound), follower < rest.count,
           let fm = restDoc.markers[follower], fm.continues(first) {
            rest[follower] = ListDocument.setNumber(number, in: rest[follower])
        }

        let moved = block.map { ListDocument.reindent(lines[$0], by: delta, keepingTabs: isCode($0)) }
        // The blank lines go between the block and its new neighbour: below it, or above it at a list's end.
        let gapFirst = !gap.isEmpty && !(at < rest.count && !restDoc.isBlank(at)) && at > 0 && !restDoc.isBlank(at - 1)
        let start = gapFirst ? at + gap.count : at
        var out = rest
        out.insert(contentsOf: gapFirst ? gap + moved : moved + gap, at: at)

        // Where it lands: in front of an ordered list it takes that list's first number.
        let landed = ListDocument(lines: out)
        let after = landed.nextNonBlank(from: start + block.count)
        if let item = landed.markers[start], item.isOrdered, !landed.followsOrderedSibling(start), after < out.count,
           let next = landed.markers[after], let number = next.number, next.continues(item) {
            out[start] = ListDocument.setNumber(number, in: out[start])
        }

        let gapStart = gapFirst ? at : at + block.count
        let map = lines.indices.map { i -> Int in
            if block.contains(i) { return start + (i - block.lowerBound) }
            if gapBefore.contains(i) { return gapStart + (i - gapBefore.lowerBound) }
            if gapAfter.contains(i) { return gapStart + gapBefore.count + (i - gapAfter.lowerBound) }
            let r = i < removed.lowerBound ? i : i - removed.count
            return r < at ? r : r + removed.count
        }
        let touched = [start, after, follower < at ? follower : follower + removed.count].filter { $0 < out.count }
        return ListEdit(lines: ListDocument(lines: out).renumbered(touching: touched), lineMap: map)
    }

    // MARK: Numbering

    /// The lines after `range` that an edit to `range` may have left misnumbered: up to the next item.
    func touchedLines(for range: ClosedRange<Int>) -> [Int] {
        var last = range.upperBound
        if markers[last] != nil { last = block(at: last).upperBound - 1 }
        return Array(range.lowerBound...min(nextNonBlank(from: last + 1), lines.count - 1))
    }

    /// The lines with every ordered list that has an item among `touched` numbered consecutively from its
    /// first item's number. Other lists are left as written. When a number gets wider or narrower ("9." →
    /// "10."), what belongs to the item moves along, so that it stays inside the item.
    func renumbered(touching touched: [Int]) -> [String] {
        struct Level {
            var marker: ListMarker
            var next: Int
            var run: Int
        }
        let touched = Set(touched)
        var stack: [Level] = []
        var expected: [(line: Int, run: Int, number: Int)] = []
        var touchedRuns = Set<Int>()
        var runs = 0
        var afterBlank = false

        for i in lines.indices {
            if let opener = codeOpener[i] {
                // A fence that is not indented into an item ends that item's list.
                if opener == i {
                    let width = indent(i)
                    while let top = stack.last, top.marker.indent >= width { stack.removeLast() }
                }
                continue
            }
            if isBlank(i) {
                afterBlank = true
                continue
            }
            defer { afterBlank = false }
            let width = indent(i)
            guard let m = markers[i] else {
                // So does text after a blank line, and any block that needs none (heading, quote, rule).
                if afterBlank || interruptsParagraph(i) {
                    while let top = stack.last, top.marker.indent >= width { stack.removeLast() }
                }
                continue
            }
            while let top = stack.last, top.marker.indent > width { stack.removeLast() }
            if let top = stack.last, top.marker.continues(m) {
                if m.isOrdered {
                    expected.append((i, top.run, top.next))
                    stack[stack.count - 1].next += 1
                }
            } else {
                if stack.last?.marker.indent == width { stack.removeLast() }
                runs += 1
                stack.append(Level(marker: m, next: (m.number ?? 0) + 1, run: runs))
                if let number = m.number { expected.append((i, runs, number)) }
            }
            if touched.contains(i), let run = stack.last?.run { touchedRuns.insert(run) }
        }

        var out = lines
        for e in expected where touchedRuns.contains(e.run) && markers[e.line]?.number != e.number {
            out[e.line] = ListDocument.setNumber(e.number, in: out[e.line])
            let delta = String(e.number).count - (markers[e.line]?.numberRange?.length ?? 0)
            guard delta != 0 else { continue }
            for k in block(at: e.line).dropFirst() where !isBlank(k) && (isCode(k) || indent(k) > indent(e.line)) {
                out[k] = ListDocument.reindent(out[k], by: delta, keepingTabs: isCode(k))
            }
        }
        return out
    }
}
