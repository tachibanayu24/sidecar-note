import cmark_gfm
import cmark_gfm_extensions
import Foundation

/// swift-markdown and `MarkdownStyler` walk the syntax tree recursively, so a few thousand nested quotes would
/// overflow the stack. cmark itself doesn't recurse: it measures the nesting before they see the text.
enum NestingLimit {
    /// Far more levels than anyone writes, far fewer than the stack holds.
    static let maxDepth = 100

    /// `source` with the lines of every top-level block that nests deeper than `maxDepth` emptied, so they stay
    /// unstyled and all other lines keep their positions.
    static func apply(to source: String) -> String {
        var source = source
        // Emptying a block can let its neighbours merge into one that is deeper still, hence the second look.
        for _ in 0..<3 {
            let lines = tooDeepLines(source)
            if lines.isEmpty { return source }
            source = emptying(lines, in: source)
        }
        return tooDeepLines(source).isEmpty ? source : ""
    }

    /// Line ranges (1-based) of the top-level blocks that nest too deep.
    private static func tooDeepLines(_ source: String) -> [Range<Int>] {
        cmark_gfm_core_extensions_ensure_registered()
        // The options and extensions swift-markdown uses, so that both see the same tree.
        guard let parser = cmark_parser_new(CMARK_OPT_TABLE_SPANS | CMARK_OPT_SMART | CMARK_OPT_SOURCEPOS) else { return [] }
        defer { cmark_parser_free(parser) }
        for name in ["table", "strikethrough", "tasklist"] {
            cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension(name))
        }
        cmark_parser_feed(parser, source, source.utf8.count)
        guard let document = cmark_parser_finish(parser) else { return [] }
        defer { cmark_node_free(document) }

        var result: [Range<Int>] = []
        var block = cmark_node_first_child(document)
        while let current = block {
            block = cmark_node_next(current)
            if isTooDeep(current) {
                let end = block.map { Int(cmark_node_get_start_line($0)) } ?? Int.max
                let start = Int(cmark_node_get_start_line(current))
                result.append(start..<max(start + 1, end))
            }
        }
        return result
    }

    private static func isTooDeep(_ block: UnsafeMutablePointer<cmark_node>) -> Bool {
        var node = block
        var depth = 1
        while true {
            if let child = cmark_node_first_child(node) {
                node = child
                depth += 1
                if depth > maxDepth { return true }
                continue
            }
            while node != block, cmark_node_next(node) == nil, let parent = cmark_node_parent(node) {
                node = parent
                depth -= 1
            }
            guard node != block, let next = cmark_node_next(node) else { return false }
            node = next
        }
    }

    private static func emptying(_ lines: [Range<Int>], in source: String) -> String {
        var out: [UInt8] = []
        var line = 1
        var next = 0   // index into `lines`, which are in order
        var previous: UInt8 = 0
        for byte in source.utf8 {
            // Lines end as they do for cmark: \n, \r or \r\n.
            if previous == 0x0A || (previous == 0x0D && byte != 0x0A) { line += 1 }
            previous = byte
            while next < lines.count, line >= lines[next].upperBound { next += 1 }
            let isEmptied = next < lines.count && lines[next].contains(line)
            if !isEmptied || byte == 0x0A || byte == 0x0D { out.append(byte) }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
