import AppKit

public enum BlockKind: Sendable {
    case paragraph, heading, codeBlock, listItem, table, tableCell, jsonValue
}

/// One copyable block: an innermost block (paragraph, heading, code block, list-item text,
/// table cell). A table cell's `parent` is its table, whose `range` spans all its cells.
public final class BlockInfo: NSObject, @unchecked Sendable {
    public let kind: BlockKind
    /// What the copy button puts on the pasteboard: plain text for prose, the raw code
    /// (no fences) for code blocks, the cell text for cells, TSV for a whole table.
    public let copyText: String
    public let parent: BlockInfo?
    /// Character range in the rendered string. Written once by the renderer.
    public internal(set) var range = NSRange(location: 0, length: 0)
    /// 1–6 for a heading, else 0.
    public internal(set) var level = 0
    /// Zero-based source lines of a table, or a heading's first line. The Markdown and HTML copies are cut from them.
    public internal(set) var sourceLines = 0..<0

    public init(kind: BlockKind, copyText: String, parent: BlockInfo? = nil) {
        self.kind = kind
        self.copyText = copyText
        self.parent = parent
    }
}

/// AppKit's own copy of attributes that many runs share, which it need not hash again for each run.
func uniqued(_ attributes: NSDictionary) -> NSDictionary {
    // An NSAttributedString: one made by CFAttributedStringCreate keeps a dictionary of its own.
    CFAttributedStringGetAttributes(NSAttributedString(string: " ", attributes: attributes as? [NSAttributedString.Key: Any]), 0, nil)
}

/// AppKit converts a Swift string, first to count its UTF-16 units and again to copy it, but not this one.
func nativeString(_ utf8: [UInt8]) -> NSString {
    NSString(bytes: utf8, length: utf8.count, encoding: String.Encoding.utf8.rawValue) ?? String(decoding: utf8, as: UTF8.self) as NSString
}

/// What the renderer produces. Blocks live beside the text, not in its attributes, so runs
/// share attribute dictionaries across blocks.
public struct RenderedDocument {
    public let text: NSAttributedString
    /// Innermost blocks in document order; ranges are disjoint. Tables are reached through their cells' `parent`.
    public let blocks: [BlockInfo]
    /// The Markdown or JSON that was rendered.
    public internal(set) var source = ""
    /// The text is formatted JSON: it has no `blocks`, its lines are found when asked for.
    var isJSON = false
    /// Shown after the text, but not part of it.
    var note: NSAttributedString?
}
