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
    let markers: [ListMarker?]
    private let isCode: [Bool]

    static let prefix = try! NSRegularExpression(
        pattern: #"^(?<indent>[ \t]*)(?:(?<quote>>[ \t]?)|(?:(?<bullet>[-*+])|(?<num>\d{1,9})(?<delim>[.)]))[ \t]+(?<box>\[[ xX]\](?:[ \t]+|$))?)"#)

    init(_ text: String) {
        self.init(lines: text.components(separatedBy: "\n"))
    }

    init(lines: [String]) {
        self.lines = lines
        var markers: [ListMarker?] = []
        var isCode: [Bool] = []
        var fence: String?
        for line in lines {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            if let open = fence {
                isCode.append(true)
                markers.append(nil)
                if trimmed.hasPrefix(open) { fence = nil }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                isCode.append(true)
                markers.append(nil)
            } else {
                isCode.append(false)
                markers.append(ListDocument.marker(of: line))
            }
        }
        self.markers = markers
        self.isCode = isCode
    }

    var text: String { lines.joined(separator: "\n") }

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

    /// Leading whitespace in columns (tabs stop every 4, as in CommonMark).
    static func indentWidth(_ line: String) -> Int {
        var width = 0
        for c in line {
            if c == " " { width += 1 } else if c == "\t" { width += 4 - width % 4 } else { break }
        }
        return width
    }

    /// `line` moved `delta` columns in or out.
    static func reindent(_ line: String, by delta: Int) -> String {
        String(repeating: " ", count: max(0, indentWidth(line) + delta)) + line.drop { $0 == " " || $0 == "\t" }
    }

    private static func setNumber(_ number: Int, in line: String) -> String {
        guard let range = marker(of: line)?.numberRange else { return line }
        return (line as NSString).replacingCharacters(in: range, with: String(number))
    }

    func isBlank(_ i: Int) -> Bool {
        lines[i].allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }

    private func indent(_ i: Int) -> Int { ListDocument.indentWidth(lines[i]) }

    // MARK: Structure

    /// An item with everything under it: the deeper lines right below.
    func block(at i: Int) -> Range<Int> {
        let base = indent(i)
        var end = i + 1
        while end < lines.count, !isBlank(end), indent(end) > base { end += 1 }
        return i..<end
    }

    /// The nearest item above `i` that satisfies `wanted`, within the same list: the walk stops at the first
    /// shallower item and at text that ends the list.
    private func itemAbove(_ i: Int, indent base: Int, where wanted: (ListMarker) -> Bool) -> Int? {
        var k = i - 1
        while k >= 0 {
            defer { k -= 1 }
            if isBlank(k) { continue }
            if let m = markers[k] {
                if wanted(m) { return k }
                if m.indent < base { return nil }
            } else if indent(k) <= base {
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
        var k = block(at: i).upperBound
        while k < lines.count, isBlank(k) { k += 1 }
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

    /// ⌥↑ / ⌥↓ anywhere else: the lines trade places with the line above / below.
    func movingLines(_ range: ClosedRange<Int>, up: Bool) -> ListEdit? {
        var out = lines
        var map = Array(lines.indices)
        if up {
            guard range.lowerBound > 0 else { return nil }
            out.insert(out.remove(at: range.lowerBound - 1), at: range.upperBound)
            for k in range { map[k] = k - 1 }
            map[range.lowerBound - 1] = range.upperBound
        } else {
            // The empty last "line" is just the end of the note.
            let next = range.upperBound + 1
            guard next < lines.count, !(next == lines.count - 1 && lines[next].isEmpty) else { return nil }
            out.insert(out.remove(at: next), at: range.lowerBound)
            for k in range { map[k] = k + 1 }
            map[next] = range.lowerBound
        }
        return ListEdit(lines: out, lineMap: map)
    }

    /// A level a dragged item can take at a drop position, and an existing item at that level.
    struct DropLevel: Equatable {
        var indent: Int
        var reference: Int
    }

    /// The levels an item dropped before line `b` can take, shallowest first; empty when `b` is not next to
    /// a list. Meant for the note with the dragged block taken out (`removing`).
    func dropLevels(at b: Int) -> [DropLevel] {
        let next = b < lines.count ? markers[b].map { DropLevel(indent: $0.indent, reference: b) } : nil
        // The item the drop position is under: the line above, or the item that line belongs to.
        var above: Int?
        var k = b - 1
        while k >= 0, !isBlank(k), !isCode[k] {
            if markers[k] != nil {
                above = k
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
        if let next {
            levels.removeAll { $0.indent <= next.indent }
            levels.append(next)
        }
        return levels.sorted { $0.indent < $1.indent }
    }

    func removing(_ block: Range<Int>) -> ListDocument {
        var rest = lines
        rest.removeSubrange(block)
        return ListDocument(lines: rest)
    }

    /// Drag and drop: `block` (an item with its children) lands before line `b` at `indent`. Ordered lists
    /// on both ends are renumbered and keep the number they started with.
    func movingBlock(_ block: Range<Int>, toBoundary b: Int, indent target: Int) -> ListEdit? {
        guard let first = markers[block.lowerBound], b <= block.lowerBound || b >= block.upperBound, b <= lines.count
        else { return nil }
        let delta = target - first.indent
        guard delta != 0 || (b != block.lowerBound && b != block.upperBound) else { return nil }

        var rest = lines
        rest.removeSubrange(block)
        // Where the block was: the item that followed it takes over the start of the numbering.
        let follower = block.lowerBound
        if let number = first.number, !followsOrderedSibling(block.lowerBound), block.upperBound < lines.count,
           let fm = markers[block.upperBound], fm.continues(first) {
            rest[follower] = ListDocument.setNumber(number, in: rest[follower])
        }

        let at = b >= block.upperBound ? b - block.count : b
        var out = rest
        out.insert(contentsOf: lines[block].map { ListDocument.reindent($0, by: delta) }, at: at)
        // Where it lands: in front of an ordered list it takes that list's first number.
        let landed = ListDocument(lines: out)
        let after = at + block.count
        if let moved = landed.markers[at], moved.isOrdered, !landed.followsOrderedSibling(at), after < out.count,
           let next = landed.markers[after], let number = next.number, next.continues(moved) {
            out[at] = ListDocument.setNumber(number, in: out[at])
        }

        let map = lines.indices.map { i -> Int in
            if block.contains(i) { return at + (i - block.lowerBound) }
            let r = i < block.lowerBound ? i : i - block.count
            return r < at ? r : r + block.count
        }
        let touched = [at, after, follower < at ? follower : follower + block.count]
        return ListEdit(lines: ListDocument(lines: out).renumbered(touching: touched), lineMap: map)
    }

    // MARK: Numbering

    /// The lines with every ordered list that has an item among `touched` numbered consecutively from its
    /// first item's number. Other lists are left as written.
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

        for i in lines.indices where !isCode[i] {
            if isBlank(i) {
                afterBlank = true
                continue
            }
            defer { afterBlank = false }
            let width = indent(i)
            guard let m = markers[i] else {
                // Text after a blank line (or a heading) at an item's level or above ends that item's list.
                if afterBlank || lines[i].drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("#") {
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
        }
        return out
    }
}
