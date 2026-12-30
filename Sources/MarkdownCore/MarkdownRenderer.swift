import AppKit
import cmark_gfm
import cmark_gfm_extensions
import os

private typealias Node = UnsafeMutablePointer<cmark_node>
/// Every font made, kept for the life of the process: while another thread released the last use of a system font,
/// NSFont sometimes returned nil for it, which crashed concurrent renders.
private let fonts = OSAllocatedUnfairLock<[Style: NSFont]>(uncheckedState: [:])

public enum MarkdownRenderer {
    /// Thread-safe; call off the main thread. `baseURL` resolves relative links.
    public static func render(_ markdown: String, baseURL: URL? = nil) -> RenderedDocument {
        render(markdown, baseURL: baseURL, pieceSize: 128 * 1024)
    }

    /// Parses about `pieceSize` bytes at a time, so the whole syntax tree never exists at once, and other threads
    /// can render the pieces already parsed.
    /// A piece ends at a line end and its last top-level block may be cut off, so that block is dropped and
    /// the next piece starts on its first line. A top-level block starts with a fresh parser state;
    /// only link reference definitions carry across blocks, so a document that may have one is parsed whole.
    static func render(_ markdown: String, baseURL: URL?, pieceSize: Int) -> RenderedDocument {
        let joiner = Joiner()
        var markdown = markdown
        markdown.withUTF8 { u in
            let n = u.count
            let mayHaveLinkDefinitions = memmem(u.baseAddress, n, "]:", 2) != nil
            var start = 0, size = pieceSize, startLine = 0
            while start < n {
                var end = mayHaveLinkDefinitions ? n : min(n, start + size)
                end = u[end...].firstIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? n
                let (document, lines) = parse(UnsafeBufferPointer(rebasing: u[start..<end]))
                let last = end < n ? cmark_node_last_child(document) : nil
                // Walk back from the piece end to the first line of `last`, with line ends as cmark counts them:
                // \n, \r\n and \r. Backwards, so only the dropped block is scanned.
                var next = end, line = lines + 1
                while let last, line > cmark_node_get_start_line(last), next > start {
                    repeat { next -= 1 } while next > start && !(u[next - 1] == 0x0A || (u[next - 1] == 0x0D && u[next] != 0x0A))
                    line -= 1
                }
                // No progress (one block fills the piece), or a BOM that a fresh parser would skip: take more.
                // Grow 8x, not 2x: every retry re-parses from `start`.
                if next == start || u[next...].starts(with: [0xEF, 0xBB, 0xBF]) {
                    cmark_node_free(document)
                    size *= 8
                    continue
                }
                // A table re-parsed from its start line again splits off the paragraph lines above its header,
                // a node cmark-gfm inserts before it with no start line.
                var stop = last
                while let s = stop, let p = cmark_node_previous(s), cmark_node_get_start_line(p) == 0 { stop = p }
                while let dropped = stop {
                    stop = cmark_node_next(dropped)
                    cmark_node_free(dropped)
                }
                // A document parsed whole still renders in pieces.
                while cmark_node_first_child(document) != nil {
                    let batch = cmark_node_new(CMARK_NODE_DOCUMENT)!
                    for _ in 0..<2000 {
                        guard let block = cmark_node_first_child(document) else { break }
                        cmark_node_append_child(batch, block)  // moves it
                    }
                    joiner.add(
                        Piece(batch, lineBase: startLine, baseURL: baseURL),
                        isLast: next == n && cmark_node_first_child(document) == nil)
                }
                cmark_node_free(document)
                startLine += Int(line) - 1
                start = next
                size = pieceSize
            }
        }
        var document = joiner.finish()
        document.source = markdown
        return document
    }

    /// Some of the top-level blocks.
    private final class Piece: @unchecked Sendable {
        private let document: Node
        private(set) var builder: RenderBuilder
        /// Empty once `render` is done.
        let rendering = DispatchGroup()

        init(_ document: Node, lineBase: Int, baseURL: URL?) {
            self.document = document
            builder = RenderBuilder(baseURL: baseURL, lineBase: lineBase)
        }

        /// Each top-level block is freed once rendered, so a piece's whole tree and whole output never coexist.
        func render() {
            while let block = cmark_node_first_child(document) {
                builder.visit(block)
                cmark_node_free(block)
            }
            cmark_node_free(document)
        }
    }

    /// Puts rendered pieces together, in order. All attributes are set on its one queue: AppKit looks each
    /// dictionary up under one global lock, so more threads are slower.
    private final class Joiner: @unchecked Sendable {
        private let text = NSMutableAttributedString()
        private var blocks: [BlockInfo] = []
        private let queue = DispatchQueue(label: "MarkdownRenderer.join", qos: .userInitiated)
        /// Parsing outruns the rest; this keeps it from holding the whole document's trees and runs at once.
        private let slots = DispatchSemaphore(value: 4)

        init() { text.beginEditing() }

        func add(_ piece: Piece, isLast: Bool) {
            slots.wait()
            // The caller has nothing else to do after the last, often only, piece.
            if isLast { piece.render() } else {
                DispatchQueue.global(qos: .userInitiated).async(group: piece.rendering) { piece.render() }
            }
            queue.async { [self] in
                piece.rendering.wait()
                append(piece.builder)
                slots.signal()
            }
        }

        func finish() -> RenderedDocument {
            queue.sync {
                text.endEditing()
                return RenderedDocument(text: text, blocks: blocks)
            }
        }

        private func append(_ piece: RenderBuilder) {
            let offset = text.length
            text.mutableString.append(piece.text)
            // CF call with prebuilt NSDictionaries: setAttributes(_:range:) re-bridges a Swift dictionary per run.
            for (range, attributes) in piece.runs {
                CFAttributedStringSetAttributes(
                    text, CFRange(location: offset + range.location, length: range.length), attributes, true)
            }
            var table: BlockInfo?
            for block in piece.blocks where offset > 0 {
                block.range.location += offset
                // A table's cells follow each other and share it.
                if let parent = block.parent, parent !== table {
                    parent.range.location += offset
                    table = parent
                }
            }
            blocks += piece.blocks
        }
    }

    /// The document and the number of lines ended in `bytes`.
    private static func parse(_ bytes: UnsafeBufferPointer<UInt8>) -> (Node, Int32) {
        let parser = makeParser()
        defer { cmark_parser_free(parser) }
        cmark_parser_feed(parser, bytes.baseAddress, bytes.count)
        let lines = cmark_parser_get_line_number(parser)  // finish resets it
        return (cmark_parser_finish(parser)!, lines)
    }

    private static func makeParser() -> UnsafeMutablePointer<cmark_parser> {
        // No smart punctuation, so quotes and dashes render as typed.
        cmark_gfm_core_extensions_ensure_registered()
        let parser = cmark_parser_new(CMARK_OPT_TABLE_SPANS)!
        for name in ["table", "strikethrough", "tasklist"] {
            cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension(name))
        }
        return parser
    }

    /// HTML for a Markdown fragment. Raw HTML in it is left out (cmark's safe mode).
    public static func html(_ markdown: String) -> String {
        let parser = makeParser()
        defer { cmark_parser_free(parser) }
        var markdown = markdown
        markdown.withUTF8 { cmark_parser_feed(parser, $0.baseAddress, $0.count) }
        let document = cmark_parser_finish(parser)
        defer { cmark_node_free(document) }
        guard let html = cmark_render_html(document, CMARK_OPT_DEFAULT, cmark_parser_get_syntax_extensions(parser)) else { return "" }
        defer { free(html) }
        return String(cString: html)
    }

    /// Zero-based `lines` of `source`, with line ends as cmark counts them (\n, \r\n, \r), trailing whitespace trimmed.
    public static func lines(_ lines: Range<Int>, of source: String) -> String {
        var source = source
        var slice: String = source.withUTF8 { u in
            var line = 0, lo = lines.lowerBound == 0 ? 0 : u.count, hi = u.count
            for i in u.indices where u[i] == 0x0A || (u[i] == 0x0D && (i + 1 == u.count || u[i + 1] != 0x0A)) {
                line += 1
                if line == lines.lowerBound { lo = i + 1 }
                if line == lines.upperBound { hi = i + 1; break }
            }
            return lo < hi ? String(decoding: UnsafeBufferPointer(rebasing: u[lo..<hi]), as: UTF8.self) : ""
        }
        while slice.last?.isWhitespace == true { slice.removeLast() }
        if slice.first == "\u{FEFF}" { slice.removeFirst() }
        return slice
    }
}

private func literal(_ n: Node) -> String { cmark_node_get_literal(n).map { String(cString: $0) } ?? "" }
private func typeString(_ n: Node) -> String { String(cString: cmark_node_get_type_string(n)) }
private func url(_ n: Node) -> String? {
    guard let p = cmark_node_get_url(n), p.pointee != 0 else { return nil }
    return String(cString: p)
}

/// Plain text of inline content, for image alt text: code keeps its backticks, strikethrough its tildes.
/// Iterative, as nesting depth is unbounded.
private func plainText(_ n: Node) -> String {
    var out = ""
    let iter = cmark_iter_new(n)
    defer { cmark_iter_free(iter) }
    while case let event = cmark_iter_next(iter), event != CMARK_EVENT_DONE {
        let c = cmark_iter_get_node(iter)!
        guard c != n else { continue }
        switch cmark_node_get_type(c) {
        case CMARK_NODE_TEXT, CMARK_NODE_HTML_INLINE: out += literal(c)
        case CMARK_NODE_SOFTBREAK: out += " "
        case CMARK_NODE_LINEBREAK: out += "\n"
        case CMARK_NODE_CODE: out += "`" + literal(c) + "`"
        default: if typeString(c) == "strikethrough" { out += "~" }
        }
    }
    return out
}

/// Inline style of a run. Small and hashable so attribute dictionaries can be cached per value.
private struct Style: Hashable {
    enum Role: Hashable { case body, heading(Int), code, marker, rule }
    var role: Role = .body
    var bold = false, italic = false, code = false, strike = false, secondary = false
}

private struct Run {
    var location: Int, length: Int, style: Style, link: NSURL?  // NSURL: copying/comparing URL structs was a hot spot
    var font: NSFont?  // fallback for characters the style's font lacks
}

private struct AttributeKey: Hashable {
    var style: Style, paragraph: ObjectIdentifier, link: NSURL?, font: ObjectIdentifier?
}

/// A font and the first one or two UTF-16 units of a cluster it lacks (two tell a surrogate pair or a variation selector apart).
private struct FallbackKey: Hashable {
    var font: ObjectIdentifier, c0: UInt16, c1: UInt16
}

private struct ParagraphKey: Hashable {
    var before: CGFloat, indent: CGFloat, firstIndent: CGFloat, lineSpacing: CGFloat
    var block: ObjectIdentifier?
}

/// A font's character set, plus a bitmap of its Basic Multilingual Plane so most characters skip a CF call.
private struct Charset {
    let set: CFCharacterSet, bmp: [UInt8]
}

/// One cell rendered but not yet committed: its BlockInfo needs the table's, which needs every cell's text.
private struct PendingCell {
    var runs: [Run], style: NSParagraphStyle, text: String, range: NSRange
}

private struct RenderBuilder {
    let baseURL: URL?
    let lineBase: Int  // source line of the current piece's first line

    // Output: text is collected in one String; `join` applies the attributes.
    var text = ""
    var length = 0  // UTF-16 length of `text`
    var runs: [(NSRange, NSDictionary)] = []
    var blocks: [BlockInfo] = []

    // Current block.
    var cur = ""  // copy text of the current block
    var blockStart = 0
    var blockRuns: [Run] = []
    var hasMarker = false
    var hardBreak = false

    // Context.
    var style = Style()
    var link: NSURL?
    var textBlocks: [NSTextBlock] = []
    var indent: CGFloat = 0  // relative to the innermost text block
    var listDepth = 0
    var pendingMarker: String?
    var markerOpensList = false
    var atQuoteTop = false  // spacing before a quote's first paragraph would sit inside its bar
    var depth = 0  // of `descendInto` calls

    // Caches.
    var attributeCache: [Style: NSDictionary] = [:]
    var runAttributeCache: [AttributeKey: NSDictionary] = [:]  // only for paragraph styles in `paragraphCache`
    var sharedParagraphs = Set<ObjectIdentifier>()
    var fallbackCache: [FallbackKey: NSFont?] = [:]  // nil: the font itself was the best match
    var fallbackFaces: [String: NSFont] = [:]  // one NSFont per face
    var charsets: [ObjectIdentifier: Charset] = [:]  // fonts here are kept alive by the caches above
    // Pre-bridged keys: per-block dictionaries are filled through NSMutableDictionary, never via Swift bridging.
    let paragraphKey = NSAttributedString.Key.paragraphStyle.rawValue as NSString
    let linkKey = NSAttributedString.Key.link.rawValue as NSString
    let colorKey = NSAttributedString.Key.foregroundColor.rawValue as NSString
    let fontKey = NSAttributedString.Key.font.rawValue as NSString
    var paragraphCache: [ParagraphKey: NSParagraphStyle] = [:]

    static let listStep: CGFloat = 24
    /// Each level recurses through `visit`, and a few KB of `>` or `*` nest thousands deep: past this, `flatten`.
    static let maxDepth = 100

    init(baseURL: URL?, lineBase: Int) {
        self.baseURL = baseURL
        self.lineBase = lineBase
    }

    // MARK: Emitting

    mutating func append(_ s: String, _ style: Style, copy: Bool = true) {
        let n = s.utf16.count
        guard n > 0 else { return }
        text += s
        if copy { cur += s }
        // ASCII is always covered by the style's font.
        if s.utf8.contains(where: { $0 >= 0x80 }) { addRuns(s, n, style) } else { addRun(n, style, font: nil) }
    }

    mutating func addRun(_ n: Int, _ style: Style, font: NSFont?) {
        if let last = blockRuns.indices.last, blockRuns[last].style == style, blockRuns[last].link === link,
           blockRuns[last].font === font {
            blockRuns[last].length += n
        } else {
            blockRuns.append(Run(location: length, length: n, style: style, link: link, font: font))
        }
        length += n
    }

    /// Gives the clusters the style's font lacks their CoreText fallback font, one shared NSFont per face.
    /// Left to TextKit, each such run gets a font object of its own, with its own glyph-advance cache, at layout time.
    mutating func addRuns(_ s: String, _ n: Int, _ style: Style) {
        let font = inlineAttributes(style)[fontKey] as! NSFont
        let units = Array(s.utf16)
        // Character sets rather than glyph lookups: the system fonts are composite and slow to query per character.
        func has(_ set: Charset, _ i: Int) -> Bool {
            let u = units[i]
            if UTF16.isTrailSurrogate(u) { return has(set, i - 1) }
            guard UTF16.isLeadSurrogate(u) else { return set.bmp[Int(u >> 3)] & 1 << (u & 7) != 0 }
            return CFCharacterSetIsLongCharacterMember(set.set, 0x10000 + (UTF32Char(u) - 0xD800) << 10 + UTF32Char(units[i + 1]) - 0xDC00)
        }
        let base = charset(font)
        // ASCII controls are not in the set but need no font.
        func missing(_ i: Int) -> Bool { units[i] >= 0x80 && !has(base, i) }
        guard (0..<n).contains(where: missing) else { return addRun(n, style, font: nil) }
        let ns = NSString(characters: units, length: n)
        func clusterStart(_ i: Int) -> Int { ns.rangeOfComposedCharacterSequence(at: i).location }
        var i = 0
        while i < n {
            var j = i
            while j < n, !missing(j) { j += 1 }
            // A cluster falls back as a whole, e.g. a symbol the font has plus VS16.
            if j > i, j < n { j = clusterStart(j) }
            if j > i { addRun(j - i, style, font: nil) }
            guard j < n else { return }
            let end = NSMaxRange(ns.rangeOfComposedCharacterSequence(at: j))
            let key = FallbackKey(font: ObjectIdentifier(font), c0: units[j], c1: end - j > 1 ? units[j + 1] : 0)
            let fallback = fallbackCache[key] ?? fallbackFace(font, ns, j..<end, key)
            // As in TextKit, the fallback carries on over the missing characters after it that it covers,
            // so a CJK paragraph stays in one font.
            var k = end
            if let fallback {
                let set = charset(fallback)
                while k < n, missing(k), has(set, k) { k += 1 }
                if k < n { k = max(end, clusterStart(k)) }
            }
            addRun(k - j, style, font: fallback)
            i = k
        }
    }

    mutating func charset(_ font: NSFont) -> Charset {
        if let hit = charsets[ObjectIdentifier(font)] { return hit }
        let set = CTFontCopyCharacterSet(font)
        let charset = Charset(set: set, bmp: Array((CFCharacterSetCreateBitmapRepresentation(nil, set)! as Data).prefix(8192)))
        charsets[ObjectIdentifier(font)] = charset
        return charset
    }

    mutating func fallbackFace(_ font: NSFont, _ ns: NSString, _ r: Range<Int>, _ key: FallbackKey) -> NSFont? {
        var face: NSFont?
        // TextKit leaves a lone default-ignorable character (soft hyphen, a stray variation selector) in the font.
        if !(Unicode.Scalar(key.c0)?.properties.isDefaultIgnorableCodePoint ?? false) {
            let f = CTFontCreateForString(font, ns, CFRange(location: r.lowerBound, length: r.count)) as NSFont
            let name = "\(f.fontName) \(f.pointSize)"
            face = f.fontName == font.fontName ? nil : fallbackFaces[name] ?? f
            if let face { fallbackFaces[name] = face }
        }
        fallbackCache[key] = face
        return face
    }

    mutating func beginBlock() {
        blockStart = length
        atQuoteTop = false
        cur = ""
        hardBreak = false
        blockRuns.removeAll(keepingCapacity: true)
        hasMarker = pendingMarker != nil
        if let marker = pendingMarker {
            pendingMarker = nil
            append(marker + "\t", Style(role: .marker), copy: false)
        }
    }

    var copyText: String { hardBreak ? cur.replacingOccurrences(of: "\u{2028}", with: "\n") : cur }

    @discardableResult
    mutating func endBlock(_ kind: BlockKind?, copyText: String, paragraph: NSParagraphStyle) -> BlockInfo? {
        let info = kind.map { BlockInfo(kind: $0, copyText: copyText) }
        info?.range = NSRange(location: blockStart, length: length - blockStart)
        commit(blockRuns, paragraph: paragraph, info: info)
        return info
    }

    mutating func commit(_ blockRuns: [Run], paragraph: NSParagraphStyle, info: BlockInfo?) {
        if let info { blocks.append(info) }
        // Cached paragraph styles recur across blocks, so their dictionaries are shared document-wide.
        // The others (code, cells) belong to one block: a document-wide cache would only grow.
        let shared = sharedParagraphs.contains(ObjectIdentifier(paragraph))
        var local: [(AttributeKey, NSDictionary)] = []
        for run in blockRuns {
            let key = AttributeKey(
                style: run.style, paragraph: ObjectIdentifier(paragraph), link: run.link, font: run.font.map(ObjectIdentifier.init))
            var attributes = shared ? runAttributeCache[key] : local.first(where: { $0.0 == key })?.1
            if attributes == nil {
                let d = inlineAttributes(run.style).mutableCopy() as! NSMutableDictionary
                d[paragraphKey] = paragraph
                if let font = run.font { d[fontKey] = font }
                if let url = run.link {
                    d[linkKey] = url
                    d[colorKey] = NSColor.linkColor
                }
                attributes = d
                if shared { runAttributeCache[key] = d } else { local.append((key, d)) }
            }
            runs.append((NSRange(location: run.location, length: run.length), attributes!))
        }
    }

    /// A list item whose first child is not a paragraph gets its marker on a line of its own.
    mutating func flushMarker() {
        guard pendingMarker != nil else { return }
        beginBlock()
        append("\n", style, copy: false)
        endBlock(.listItem, copyText: "", paragraph: listParagraph(before: markerSpacing))
    }

    // MARK: Styles

    mutating func inlineAttributes(_ s: Style) -> NSDictionary {
        if let hit = attributeCache[s] { return hit }
        let secondary = s.secondary || s.role == .marker || s.role == .heading(6)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font(s),
            .foregroundColor: secondary ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]
        if s.strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if s.code && s.role != .code { attributes[.backgroundColor] = NSColor.blockFill }
        let d = NSDictionary(dictionary: attributes)
        attributeCache[s] = d
        return d
    }

    func font(_ s: Style) -> NSFont {
        fonts.withLockUnchecked { cache in
            if let hit = cache[s] { return hit }
            let f = makeFont(s)
            cache[s] = f
            return f
        }
    }

    func makeFont(_ s: Style) -> NSFont {
        let (size, weight): (CGFloat, NSFont.Weight) = switch s.role {
        case .heading(1): (28, .semibold)
        case .heading(2): (22, .semibold)
        case .heading(3): (18, .semibold)
        case .heading(4): (16, .semibold)
        case .heading: (14, .semibold)
        case .code: (13, .regular)
        case .rule: (1, .regular)
        case .body, .marker: (15, .regular)
        }
        let w: NSFont.Weight = s.bold ? (weight == .regular ? .semibold : .bold) : weight
        var f: NSFont = s.role == .code || s.code
            ? .monospacedSystemFont(ofSize: s.role == .code ? size : (size * 0.88).rounded(), weight: w)
            : .systemFont(ofSize: size, weight: w)
        if s.italic { f = NSFont(descriptor: f.fontDescriptor.withSymbolicTraits(.italic), size: f.pointSize) ?? f }
        return f
    }

    mutating func paragraph(
        before: CGFloat, indent: CGFloat = 0, firstIndent: CGFloat? = nil, lineSpacing: CGFloat = 3,
        blocks: [NSTextBlock]? = nil, cache: Bool = true, configure: ((NSMutableParagraphStyle) -> Void)? = nil
    ) -> NSParagraphStyle {
        let blocks = blocks ?? textBlocks
        let key = ParagraphKey(
            before: before, indent: indent, firstIndent: firstIndent ?? indent, lineSpacing: lineSpacing,
            block: blocks.last.map(ObjectIdentifier.init))
        if cache, configure == nil, let hit = paragraphCache[key] { return hit }
        let p = NSMutableParagraphStyle()
        p.paragraphSpacingBefore = before
        p.headIndent = indent
        p.firstLineHeadIndent = key.firstIndent
        p.lineSpacing = lineSpacing
        p.textBlocks = blocks
        if indent > 0 { p.tabStops = [NSTextTab(textAlignment: .left, location: indent)] }
        configure?(p)
        if cache, configure == nil {
            paragraphCache[key] = p
            sharedParagraphs.insert(ObjectIdentifier(p))
        }
        return p
    }

    /// A plain NSTextBlock shrinks to its content's minimum width unless told otherwise.
    func fullWidthBlock() -> NSTextBlock {
        let block = NSTextBlock()
        block.setContentWidth(100, type: .percentageValueType)
        return block
    }

    var markerSpacing: CGFloat { markerOpensList ? 12 : 4 }

    mutating func listParagraph(before: CGFloat) -> NSParagraphStyle {
        paragraph(before: before, indent: indent, firstIndent: hasMarker ? indent - Self.listStep : indent)
    }

    func resolve(_ destination: String?) -> NSURL? {
        guard let destination, !destination.isEmpty else { return nil }
        return URL(string: destination, relativeTo: baseURL)?.absoluteURL as NSURL?
    }

    // MARK: Dispatch

    mutating func descendInto(_ n: Node) {
        guard depth < Self.maxDepth else { return flatten(n) }
        depth += 1
        defer { depth -= 1 }
        var c = cmark_node_first_child(n)
        while let child = c {
            visit(child)
            c = cmark_node_next(child)
        }
    }

    /// Renders only the leaf blocks and inlines under `n`, without recursion: deeper containers add no
    /// indent, bar, marker or inline style. Keeps a renderer thread's 512 KB stack from overflowing.
    mutating func flatten(_ n: Node) {
        let iter = cmark_iter_new(n)
        defer { cmark_iter_free(iter) }
        while cmark_iter_next(iter) != CMARK_EVENT_DONE {
            let c = cmark_iter_get_node(iter)!
            switch cmark_node_get_type(c) {
            case _ where c == n: continue
            case CMARK_NODE_PARAGRAPH, CMARK_NODE_HEADING, CMARK_NODE_CODE_BLOCK, CMARK_NODE_HTML_BLOCK,
                 CMARK_NODE_THEMATIC_BREAK, CMARK_NODE_TEXT, CMARK_NODE_CODE, CMARK_NODE_HTML_INLINE,
                 CMARK_NODE_SOFTBREAK, CMARK_NODE_LINEBREAK:
                break
            default: if typeString(c) != "table" { continue }
            }
            // A paragraph's or table cell's `descendInto` is still at `maxDepth`, so it flattens its inlines: one level, no deeper.
            visit(c)
            cmark_iter_reset(iter, c, CMARK_EVENT_EXIT)
        }
    }

    mutating func visit(_ n: Node) {
        switch cmark_node_get_type(n) {
        case CMARK_NODE_PARAGRAPH: prose(n, role: .body, kind: .paragraph, before: 12)
        case CMARK_NODE_HEADING:
            let level = min(max(Int(cmark_node_get_heading_level(n)), 1), 6)
            prose(n, role: .heading(level), kind: .heading, before: [28, 24, 20, 16, 16, 16][level - 1])
        case CMARK_NODE_CODE_BLOCK: code(literal(n), secondary: false)
        case CMARK_NODE_HTML_BLOCK: code(literal(n), secondary: true)
        case CMARK_NODE_BLOCK_QUOTE: visitBlockQuote(n)
        case CMARK_NODE_THEMATIC_BREAK: visitThematicBreak()
        case CMARK_NODE_LIST:
            renderList(n, start: cmark_node_get_list_type(n) == CMARK_ORDERED_LIST ? UInt(cmark_node_get_list_start(n)) : nil)
        case CMARK_NODE_TEXT: append(literal(n), style)
        case CMARK_NODE_EMPH:
            let saved = style.italic
            style.italic = true
            descendInto(n)
            style.italic = saved
        case CMARK_NODE_STRONG:
            let saved = style.bold
            style.bold = true
            descendInto(n)
            style.bold = saved
        case CMARK_NODE_CODE:
            let saved = style.code
            style.code = true
            append(literal(n), style)
            style.code = saved
        case CMARK_NODE_LINK:
            let saved = link
            let destination = url(n)
            link = resolve(destination)
            if cmark_node_first_child(n) == nil { append(destination ?? "", style) } else { descendInto(n) }
            link = saved
        case CMARK_NODE_IMAGE:
            let saved = link
            let source = url(n)
            link = resolve(source)
            let alt = plainText(n)
            append(alt.isEmpty ? (source ?? "") : alt, style)
            link = saved
        case CMARK_NODE_SOFTBREAK: append(" ", style)
        case CMARK_NODE_LINEBREAK:
            // A line separator keeps the paragraph (and its block) intact; "\n" would split it.
            hardBreak = true
            append("\u{2028}", style)
        case CMARK_NODE_HTML_INLINE:
            let html = literal(n)
            if html.hasPrefix("<br") || html.hasPrefix("<BR") {
                hardBreak = true
                append("\u{2028}", style)
            } else {
                append(html, style)
            }
        case CMARK_NODE_CUSTOM_INLINE: break
        default:
            // Extension node types are registered at runtime, so they are told apart by name.
            switch typeString(n) {
            case "table": visitTable(n)
            case "strikethrough":
                let saved = style.strike
                style.strike = true
                descendInto(n)
                style.strike = saved
            default: descendInto(n)
            }
        }
    }

    // MARK: Prose blocks

    mutating func prose(_ node: Node, role: Style.Role, kind: BlockKind, before: CGFloat) {
        let opensList = markerOpensList
        let before = atQuoteTop ? 0 : before
        beginBlock()
        let saved = style
        style.role = role
        descendInto(node)
        append("\n", style, copy: false)
        style = saved
        let p: NSParagraphStyle
        if listDepth > 0 {
            p = listParagraph(before: before == 0 ? 0 : hasMarker ? (opensList ? 12 : 4) : 6)
        } else {
            p = paragraph(before: before, indent: indent)
        }
        let info = endBlock(hasMarker && kind == .paragraph ? .listItem : kind, copyText: copyText, paragraph: p)
        if case .heading(let level) = role, let info {
            info.level = level
            // Only the first line: a section runs from it, and cmark's end line for a setext heading can run past the underline.
            let line = sourceLine(cmark_node_get_start_line(node))
            info.sourceLines = line..<line + 1
        }
    }

    func sourceLine(_ cmarkLine: Int32) -> Int { lineBase + Int(cmarkLine) - 1 }

    // MARK: Code

    mutating func code(_ code: String, secondary: Bool) {
        flushMarker()
        // TextKit 1 paints a block's background over its own margins, so the margin lives on an outer block.
        let outer = fullWidthBlock()
        outer.setWidth(12, type: .absoluteValueType, for: .margin, edge: .minY)
        outer.setWidth(indent, type: .absoluteValueType, for: .margin, edge: .minX)
        let block = fullWidthBlock()
        block.backgroundColor = .blockFill
        block.setWidth(12, type: .absoluteValueType, for: .padding)
        let p = paragraph(before: 0, lineSpacing: 2, blocks: textBlocks + [outer, block], cache: false) {
            $0.tabStops = []
            $0.defaultTabInterval = 4 * 7.8  // four 13pt monospaced columns
        }
        let body = code.hasSuffix("\n") ? String(code.dropLast()) : code
        beginBlock()
        var codeStyle = Style(role: .code)
        codeStyle.secondary = secondary
        append(body + "\n", codeStyle, copy: false)
        endBlock(.codeBlock, copyText: body, paragraph: p)
    }

    // MARK: Containers

    mutating func visitBlockQuote(_ blockQuote: Node) {
        flushMarker()
        let block = fullWidthBlock()
        block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
        block.setBorderColor(.separatorColor, for: .minX)
        block.setWidth(14, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(12, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(indent, type: .absoluteValueType, for: .margin, edge: .minX)
        let (savedStyle, savedIndent, savedDepth, savedQuoteTop) = (style, indent, listDepth, atQuoteTop)
        textBlocks.append(block)
        atQuoteTop = true
        style.secondary = true
        indent = 0
        listDepth = 0
        descendInto(blockQuote)
        textBlocks.removeLast()
        (style, indent, listDepth) = (savedStyle, savedIndent, savedDepth)
        // Still set if the quote was empty: it showed nothing, so the next block is where the quote would have been.
        atQuoteTop = atQuoteTop && savedQuoteTop
    }

    mutating func visitThematicBreak() {
        flushMarker()
        let block = fullWidthBlock()
        block.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
        block.setBorderColor(.separatorColor, for: .maxY)
        block.setWidth(16, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(16, type: .absoluteValueType, for: .margin, edge: .maxY)
        block.setWidth(indent, type: .absoluteValueType, for: .margin, edge: .minX)
        beginBlock()
        append("\n", Style(role: .rule), copy: false)
        endBlock(nil, copyText: "", paragraph: paragraph(before: 0, lineSpacing: 0, blocks: textBlocks + [block], cache: false))
    }

    mutating func renderList(_ list: Node, start: UInt?) {
        flushMarker()
        let topLevel = listDepth == 0
        listDepth += 1
        indent += Self.listStep
        var i = 0
        var next = cmark_node_first_child(list)
        while let item = next {
            defer { i += 1; next = cmark_node_next(item) }
            flushMarker()
            let task: Bool? = typeString(item) == "tasklist" ? cmark_gfm_extensions_get_tasklist_item_checked(item) : nil
            pendingMarker = switch (task, start) {
            case (true?, _): "☑"
            case (false?, _): "☐"
            case (nil, let start?): "\(start + UInt(i))."
            case (nil, nil): ["•", "◦", "▪"][(listDepth - 1) % 3]
            }
            markerOpensList = topLevel && i == 0
            descendInto(item)
            flushMarker()
        }
        indent -= Self.listStep
        listDepth -= 1
    }

    // MARK: Tables

    mutating func visitTable(_ table: Node) {
        flushMarker()
        let raw = cmark_gfm_extensions_get_table_alignments(table)
        let alignments: [NSTextAlignment] = (0..<Int(cmark_gfm_extensions_get_table_columns(table))).map {
            switch raw?[$0] {
            case UInt8(ascii: "l"): .left
            case UInt8(ascii: "c"): .center
            case UInt8(ascii: "r"): .right
            default: .natural
            }
        }
        func cellCount(_ row: Node) -> Int {
            var n = 0, c = cmark_node_first_child(row)
            while let x = c { n += 1; c = cmark_node_next(x) }
            return n
        }
        var head: Node?
        var rows: [Node] = []
        var r = cmark_node_first_child(table)
        while let row = r {
            if head == nil, rows.isEmpty, cmark_gfm_extensions_get_table_row_is_header(row) != 0 { head = row } else { rows.append(row) }
            r = cmark_node_next(row)
        }
        let columns = max(alignments.count, head.map(cellCount) ?? 0, rows.map(cellCount).max() ?? 0)
        guard columns > 0 else { return }

        let textTable = NSTextTable()
        textTable.numberOfColumns = columns
        textTable.collapsesBorders = true
        textTable.setContentWidth(100, type: .percentageValueType)
        textTable.setWidth(12, type: .absoluteValueType, for: .margin, edge: .minY)
        textTable.setWidth(indent, type: .absoluteValueType, for: .margin, edge: .minX)

        var cells: [[PendingCell]] = []
        let saved = style
        // Spans are parsed (CMARK_OPT_TABLE_SPANS) but drawn as 1x1 cells.
        func renderRow(_ row: Node?, index: Int, header: Bool, into builder: inout RenderBuilder) -> [PendingCell] {
            var out: [PendingCell] = []
            var nextCell = row.flatMap { cmark_node_first_child($0) }
            for column in 0..<columns {
                let cell = NSTextTableBlock(table: textTable, startingRow: index, rowSpan: 1, startingColumn: column, columnSpan: 1)
                cell.setWidth(1, type: .absoluteValueType, for: .border)
                cell.setBorderColor(.separatorColor)
                cell.setWidth(6, type: .absoluteValueType, for: .padding, edge: .minY)
                cell.setWidth(6, type: .absoluteValueType, for: .padding, edge: .maxY)
                cell.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minX)
                cell.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxX)
                if header { cell.backgroundColor = .blockFillFaint }
                let alignment = column < alignments.count ? alignments[column] : .natural
                builder.beginBlock()
                builder.style.bold = header
                if let cellNode = nextCell { builder.descendInto(cellNode); nextCell = cmark_node_next(cellNode) }
                builder.append("\n", builder.style, copy: false)
                builder.style.bold = false
                let p = builder.paragraph(before: 0, lineSpacing: 2, blocks: builder.textBlocks + [cell], cache: false) {
                    $0.alignment = alignment
                }
                out.append(PendingCell(
                    runs: builder.blockRuns, style: p, text: builder.copyText,
                    range: NSRange(location: builder.blockStart, length: builder.length - builder.blockStart)))
            }
            return out
        }
        let tableStart = length
        cells.append(renderRow(head, index: 0, header: true, into: &self))
        for (i, row) in rows.enumerated() {
            cells.append(renderRow(row, index: i + 1, header: false, into: &self))
        }
        style = saved

        let tsv = cells.map { row in
            row.map { cell in
                cell.text.contains(where: { $0 == "\t" || $0 == "\n" })
                    ? String(cell.text.map { $0 == "\t" || $0 == "\n" ? " " : $0 }) : cell.text
            }.joined(separator: "\t")
        }.joined(separator: "\n")
        let tableInfo = BlockInfo(kind: .table, copyText: tsv)
        tableInfo.range = NSRange(location: tableStart, length: length - tableStart)
        // One line per row plus the delimiter row. The table's start line can be that of paragraph lines cmark split off it.
        let lastLine = sourceLine(cmark_node_get_end_line(table))
        tableInfo.sourceLines = lastLine - rows.count - (head == nil ? 0 : 1)..<lastLine + 1
        for cell in cells.joined() {
            let info = BlockInfo(kind: .tableCell, copyText: cell.text, parent: tableInfo)
            info.range = cell.range
            commit(cell.runs, paragraph: cell.style, info: info)
        }
    }
}
