import AppKit
import UniformTypeIdentifiers

/// Read-only Markdown or JSON document view with per-block hover copy buttons.
@MainActor
public final class MarkdownView: NSView, NSTextViewDelegate, NSMenuItemValidation {
    typealias Hit = (block: BlockInfo, table: BlockInfo?)

    private static let maxTextWidth: CGFloat = 820
    private static let buttonSize: CGFloat = 22
    /// The height of one JSON line.
    private static let jsonButtonSize: CGFloat = 18

    public let textView: NSTextView
    let blockButton = CopyButton()
    let tableButton = CopyButton()
    /// Beside a heading's own button: copies the heading and everything up to the next heading of its level or higher.
    let sectionButton = CopyButton()
    /// Beside a JSON line's own button: copies the path of its value.
    let pathButton = CopyButton()
    /// Left of a line that opens a JSON object or array: folds or unfolds it.
    let foldButton = CopyButton()
    var pasteboard = NSPasteboard.general

    private let scrollView = NSScrollView()
    private let highlight = BlockHighlightView()
    private var hovered: BlockInfo?
    private var blocks: [BlockInfo] = []
    private var source = ""
    private var isJSON = false
    private var note: NSAttributedString?
    /// Area around the shown highlight and buttons where empty space keeps them visible,
    /// so the pointer can travel from a block to its button.
    private var keepZone = NSRect.null
    private var loadTask: Task<Void, Never>?

    public override init(frame: NSRect) {
        // Built by hand so the view is TextKit 1: NSTextTable needs it.
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)
        textView = ButtonHostTextView(frame: NSRect(origin: .zero, size: frame.size), textContainer: container)
        super.init(frame: frame)

        textView.isEditable = false
        textView.isSelectable = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = textView
        addSubview(scrollView)

        textView.addSubview(highlight)
        for button in [blockButton, tableButton, sectionButton] {
            button.target = self
            button.action = #selector(copyBlock(_:))
            textView.addSubview(button)
        }
        pathButton.target = self
        pathButton.action = #selector(copyPath(_:))
        textView.addSubview(pathButton)
        foldButton.target = self
        foldButton.action = #selector(toggleFold(_:))
        textView.addSubview(foldButton)
        textView.delegate = self
        tableButton.menu = formatMenu()
        sectionButton.menu = formatMenu()
        sectionButton.onHover = { [weak self] in self?.previewSection($0) }
        highlight.isHidden = true

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        // A scroller that takes up space narrows the text after this view was laid out.
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateTextWidth), name: NSView.frameDidChangeNotification, object: scrollView.contentView)
        // Owned by this view, not the text view, so NSTextView's own tracking-area upkeep can't drop it.
        // activeAlways: a Quick Look panel is usually not the key window.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        updateTextWidth()
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows an already rendered document.
    public func display(_ document: RenderedDocument) {
        loadTask?.cancel()
        loadTask = nil
        apply(document)
    }

    /// Reads and renders the file off the main thread, then displays it.
    /// With `maxBytes`, only about that much of the file is read and a note says the rest is not shown.
    public func load(url: URL, maxBytes: Int? = nil) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let document: RenderedDocument
            do {
                document = try await Self.render(url, maxBytes: maxBytes)
            } catch {
                document = RenderedDocument(text: Self.note(error.localizedDescription), blocks: [])
            }
            guard !Task.isCancelled else { return }
            self?.apply(document)
        }
    }

    /// Renders `markdown`, then displays it.
    public func load(markdown: String, baseURL: URL?) {
        load(size: markdown.utf8.count) { MarkdownRenderer.render(markdown, baseURL: baseURL) }
    }

    /// Formats `json`, then displays it.
    public func load(json: String) {
        load(size: json.utf8.count) { JSONRenderer.render(json) }
    }

    /// Up to this many bytes render in a few milliseconds, so a new window has its text in its first frame.
    private static let maxImmediateSize = 32 * 1024

    /// Larger documents render off the main thread, starting now rather than when the main thread is next free.
    private func load(size: Int, _ render: @escaping @Sendable () -> RenderedDocument) {
        guard size > Self.maxImmediateSize else { return display(render()) }
        loadTask?.cancel()
        let rendering = Task.detached(priority: .userInitiated) { Rendered(document: render()) }
        loadTask = Task { [weak self] in
            let document = await rendering.value.document
            guard !Task.isCancelled else { return }
            self?.apply(document)
        }
    }

    /// Handed from the rendering thread to the main one, never shared.
    private struct Rendered: @unchecked Sendable { let document: RenderedDocument }

    @concurrent
    private nonisolated static func render(json: String, foldLevel: Int) async -> sending RenderedDocument {
        JSONRenderer.render(json, foldLevel: foldLevel)
    }

    @concurrent
    private nonisolated static func render(_ url: URL, maxBytes: Int?) async throws -> sending RenderedDocument {
        let isJSON = UTType(filenameExtension: url.pathExtension)?.conforms(to: .json) ?? false
        func render(_ data: Data) -> RenderedDocument {
            let text = decode(data).text
            return isJSON ? JSONRenderer.render(text) : MarkdownRenderer.render(text, baseURL: url.deletingLastPathComponent())
        }
        guard let maxBytes else { return render(try Data(contentsOf: url)) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // One byte past the cap tells whether there is more, and whether the cap splits a UTF-8 sequence.
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count > maxBytes else {
            return render(data)
        }
        var document = render(data.prefix(previewCut(data, maxBytes: maxBytes)))
        let size = ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)
        document.note = note("\nShowing the first \(size). Open the file in Downlight to see all of it.\n")
        return document
    }

    /// Text that isn't UTF-8 is read as Latin-1, which maps every byte, so it still saves back unchanged.
    public nonisolated static func decode(_ data: Data) -> (text: String, encoding: String.Encoding) {
        String(data: data, encoding: .utf8).map { ($0, .utf8) }
            ?? (String(data: data, encoding: .isoLatin1) ?? "", .isoLatin1)
    }

    /// Where to cut `data` (longer than `maxBytes`): after the last line ended within the cap (the byte past it may end one),
    /// or for one huge line, at the last UTF-8 sequence start at or up to 3 bytes before the cap.
    nonisolated static func previewCut(_ data: Data, maxBytes: Int) -> Int {
        let start = data.startIndex
        if let lineEnd = data[start...start + maxBytes].lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            return min(lineEnd + 1 - start, maxBytes)
        }
        var cut = start + maxBytes
        // Valid UTF-8 needs at most 3 steps back; more continuation bytes are not UTF-8 anyway.
        while cut > max(start, start + maxBytes - 3), data[cut] & 0xC0 == 0x80 { cut -= 1 }
        return cut - start
    }

    private nonisolated static func note(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    private func apply(_ document: RenderedDocument) {
        hideHover()
        // Only the blocks are kept: the storage copies the text, so holding the document would keep it twice.
        blocks = document.blocks
        source = document.source
        isJSON = document.isJSON
        note = document.note
        updateTextWidth()
        textView.textStorage?.setAttributedString(document.text)
        if let note { textView.textStorage?.append(note) }
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scroll(.zero)
    }

    // MARK: Layout

    public override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        updateTextWidth()
        hideHover()
        refreshHover()
    }

    @objc private func updateTextWidth() {
        let width = scrollView.contentSize.width
        // The minimum leaves room for a block's copy button in the right margin, or a JSON line's two.
        let inset = NSSize(width: max(isJSON ? 56 : 44, ((width - Self.maxTextWidth) / 2).rounded()), height: 40)
        textView.textContainerInset = inset
        textView.textContainer?.size = NSSize(width: max(0, width - 2 * inset.width), height: .greatestFiniteMagnitude)
    }

    // MARK: Hover

    public override func mouseMoved(with event: NSEvent) {
        updateHover(at: textView.convert(event.locationInWindow, from: nil))
    }

    public override func mouseExited(with event: NSEvent) {
        updateHover(at: textView.convert(event.locationInWindow, from: nil))
    }

    @objc private func scrolled() { refreshHover() }

    private func refreshHover() {
        guard let window else { return hideHover() }
        updateHover(at: textView.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    private func updateHover(at point: NSPoint) {
        guard textView.visibleRect.contains(point) else { return hideHover() }
        if let index = characterIndex(at: point), let storage = textView.textStorage,
           let hit = isJSON ? jsonHit(at: index) : Self.hit(in: blocks, text: storage, at: index) {
            // Blocks are disjoint, and a JSON line's is made anew each time.
            if hit.block.range != hovered?.range { show(hit) }
        } else if !keepZone.contains(point) {
            hideHover()
        }
    }

    /// The block under `index`, and its table for a cell.
    static func hit(in blocks: [BlockInfo], text: NSAttributedString, at index: Int) -> Hit? {
        guard index >= 0, index < text.length else { return nil }
        var info = block(in: blocks, at: index)
        // Pointing right of a line's end lands on its newline, which may not belong to a block.
        if info == nil, index > 0, isNewline((text.string as NSString).character(at: index)) {
            info = block(in: blocks, at: index - 1)
        }
        guard let info else { return nil }
        return (info, info.kind == .tableCell ? info.parent : nil)
    }

    private static func block(in blocks: [BlockInfo], at index: Int) -> BlockInfo? {
        let i = firstBlock(endingAfter: index, in: blocks)
        return i < blocks.count && NSLocationInRange(index, blocks[i].range) ? blocks[i] : nil
    }

    /// Binary search: blocks are sorted and disjoint.
    private static func firstBlock(endingAfter location: Int, in blocks: [BlockInfo]) -> Int {
        var lo = 0, hi = blocks.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(blocks[mid].range) <= location { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private static func isNewline(_ c: unichar) -> Bool { c == 0x0A || c == 0x0D || c == 0x2028 || c == 0x2029 }

    /// Character under a text-view point, or nil when the point is outside every line fragment.
    private func characterIndex(at point: NSPoint) -> Int? {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer,
              textView.textStorage?.length ?? 0 > 0 else { return nil }
        let origin = textView.textContainerOrigin
        let p = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = layoutManager.glyphIndex(for: p, in: container)
        guard layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).contains(p) else { return nil }
        return layoutManager.characterIndexForGlyph(at: glyph)
    }

    /// The block's rect in text-view coordinates. Lays out only that block's range.
    private func frame(of block: BlockInfo) -> NSRect {
        guard let storage = textView.textStorage, let layoutManager = textView.layoutManager,
              NSMaxRange(block.range) <= storage.length, block.range.length > 0
        else { return .zero }
        let origin = textView.textContainerOrigin
        if block.kind == .tableCell || block.kind == .codeBlock,
           let box = (storage.attribute(.paragraphStyle, at: block.range.location, effectiveRange: nil) as? NSParagraphStyle)?
               .textBlocks.last {
            // boundsRect is keyed by the box's whole glyph range (with its newline), not the copyable text's.
            let boxGlyphs = layoutManager.glyphRange(
                forCharacterRange: storage.range(of: box, at: block.range.location), actualCharacterRange: nil)
            layoutManager.ensureLayout(forGlyphRange: boxGlyphs)
            return layoutManager.boundsRect(for: box, glyphRange: boxGlyphs).offsetBy(dx: origin.x, dy: origin.y)
        }
        return columnRect(block.range)
    }

    /// The rect of a character range, run to the column's right edge so every block's button lines up.
    private func columnRect(_ range: NSRange) -> NSRect {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return .zero }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let r = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        let origin = textView.textContainerOrigin
        return NSRect(x: r.minX - 8, y: r.minY - 4, width: container.size.width - r.minX + 16, height: r.height + 8)
            .offsetBy(dx: origin.x, dy: origin.y)
    }

    private func frame(ofTable table: BlockInfo) -> NSRect {
        guard let storage = textView.textStorage, NSMaxRange(table.range) <= storage.length else { return .zero }
        var rect = NSRect.null
        var i = Self.firstBlock(endingAfter: table.range.location, in: blocks)
        while i < blocks.count, blocks[i].range.location < NSMaxRange(table.range) {
            if blocks[i].parent === table { rect = rect.union(frame(of: blocks[i])) }
            i += 1
        }
        return rect.isNull ? .zero : rect
    }

    func show(_ hit: Hit) {
        let wasHidden = highlight.isHidden
        hovered = hit.block
        let isJSONLine = hit.block.kind == .jsonValue
        let s = isJSONLine ? Self.jsonButtonSize : Self.buttonSize
        // JSON lines have no gaps between them for the highlight to reach into.
        let rect = frame(of: hit.block).insetBy(dx: 0, dy: isJSONLine ? 4 : 0)
        highlight.frame = rect
        highlight.cornerRadius = hit.block.kind == .codeBlock ? 0 : 6  // a code block's own box is square
        blockButton.configure(hit.block)
        if let table = hit.table {
            let tableRect = frame(ofTable: table)
            // Right-aligned text (often numbers) runs to the cell's right edge, so its button goes top-left.
            let style = textView.textStorage?.attribute(.paragraphStyle, at: hit.block.range.location, effectiveRange: nil) as? NSParagraphStyle
            let x = style?.alignment == .right ? rect.minX + 3 : rect.maxX - s - 3
            blockButton.frame = NSRect(x: x, y: rect.minY + 3, width: s, height: s)
            tableButton.frame = NSRect(x: tableRect.maxX + 6, y: tableRect.minY, width: s, height: s)
            tableButton.configure(table)
            keepZone = rect.union(tableRect).union(tableButton.frame)
        } else {
            blockButton.frame = NSRect(x: columnRect(hit.block.range).maxX + 4, y: rect.minY, width: s, height: s)
            keepZone = rect.union(blockButton.frame)
            if hit.block.kind == .heading {
                // Below the heading's button: the margin is too narrow for two side by side.
                sectionButton.frame = blockButton.frame.offsetBy(dx: 0, dy: s + 4)
                sectionButton.configure(hit.block, label: "Copy section as Markdown", symbol: "list.bullet.below.rectangle")
                keepZone = keepZone.union(sectionButton.frame)
            }
            if isJSONLine {
                pathButton.frame = blockButton.frame.offsetBy(dx: s + 4, dy: 0)
                pathButton.configure(hit.block, label: "Copy path", symbol: "list.bullet.indent")
                keepZone = keepZone.union(pathButton.frame)
            }
        }
        keepZone = keepZone.insetBy(dx: -6, dy: -6)
        highlight.isHidden = false
        blockButton.isHidden = false
        tableButton.isHidden = hit.table == nil
        sectionButton.isHidden = hit.block.kind != .heading
        // A line without indent is the document itself, which has no path.
        pathButton.isHidden = !isJSONLine
            || (textView.string as NSString).character(at: hit.block.range.location) != 0x20
        let isFolded = isJSONLine ? isFolded(line: hit.block.range) : nil
        foldButton.isHidden = isFolded == nil
        if let isFolded {
            foldButton.frame = NSRect(x: rect.minX - s - 4, y: rect.minY, width: s, height: s)
            foldButton.configure(hit.block, label: isFolded ? "Unfold" : "Fold", symbol: isFolded ? "chevron.right" : "chevron.down")
            keepZone = keepZone.union(foldButton.frame.insetBy(dx: -6, dy: -6))
        }

        guard wasHidden, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let views: [NSView] = [highlight, blockButton, tableButton, sectionButton, pathButton, foldButton]
        views.forEach { $0.alphaValue = 0 }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            views.forEach { $0.animator().alphaValue = 1 }
        }
    }

    private func hideHover() {
        hovered = nil
        keepZone = .null
        highlight.isHidden = true
        blockButton.isHidden = true
        tableButton.isHidden = true
        sectionButton.isHidden = true
        pathButton.isHidden = true
        foldButton.isHidden = true
    }

    /// While the pointer is on the section button, the highlight covers what it copies.
    private func previewSection(_ entered: Bool) {
        guard let heading = hovered, heading.kind == .heading, !highlight.isHidden else { return }
        guard entered else { highlight.frame = frame(of: heading); return }
        let section = section(of: heading)
        // A table cell's frame takes in its padding and border, which the text's own rect leaves out.
        highlight.frame = columnRect(section.range).union(section.blocks.last.map(frame(of:)) ?? .zero)
    }

    // MARK: JSON

    /// Where the JSON ends and the note, if any, starts.
    private var jsonLength: Int { (textView.textStorage?.length ?? 0) - (note?.length ?? 0) }

    /// The line under `index` as a block, unless it only closes a bracket. Looks at that line alone, so hovering stays instant.
    func jsonHit(at index: Int) -> Hit? {
        guard index < jsonLength, let text = textView.textStorage?.string as NSString? else { return nil }
        let line = text.paragraphRange(for: NSRange(location: index, length: 0))
        guard let first = (line.location..<NSMaxRange(line)).lazy.map(text.character(at:)).first(where: { $0 != 0x20 }),
              ![0x0A, UInt16(ascii: "}"), UInt16(ascii: "]")].contains(first) else { return nil }
        let block = BlockInfo(kind: .jsonValue, copyText: "")
        block.range = line
        return (block, nil)
    }

    /// Whether the object or array that starts on a line is folded; nil if none does. A string would end in a quote.
    private func isFolded(line: NSRange) -> Bool? {
        guard let storage = textView.textStorage else { return nil }
        let text = storage.string as NSString
        var last = min(NSMaxRange(line), jsonLength) - 1
        while last > line.location, [0x0A, UInt16(ascii: ",")].contains(text.character(at: last)) { last -= 1 }
        switch text.character(at: last) {
        case UInt16(ascii: "{"), UInt16(ascii: "["): return false
        case UInt16(ascii: "}"), UInt16(ascii: "]"):
            return last > 0 && storage.attribute(.jsonFold, at: last - 1, effectiveRange: nil) != nil ? true : nil
        default: return nil
        }
    }

    func jsonEntry(at index: Int) -> JSONEntry? {
        guard isJSON, let text = textView.textStorage?.string as NSString? else { return nil }
        let units = [UInt16](unsafeUninitializedCapacity: jsonLength) { buffer, count in
            count = jsonLength
            if count > 0 { text.getCharacters(buffer.baseAddress!, range: NSRange(location: 0, length: count)) }
        }
        return units.withUnsafeBufferPointer { JSONEntry(in: $0, at: index) }
    }

    /// The value on the line at `index`: a string without its quotes and escapes, anything else as formatted JSON.
    func jsonValue(at index: Int) -> String? {
        guard let entry = jsonEntry(at: index), let storage = textView.textStorage else { return nil }
        let value = JSONRenderer.expanded(storage.attributedSubstring(from: NSRange(entry.value)), source: source)
        if value.hasPrefix("\"") {
            return (try? JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)) as? String ?? value
        }
        return JSONRenderer.render(value).text.string
    }

    @objc private func toggleFold(_ sender: CopyButton) {
        if let block = sender.block { toggleFold(at: block.range.location) }
    }

    @objc private func toggleFoldFromMenu(_ item: NSMenuItem) { toggleFold(at: item.tag) }

    func toggleFold(at index: Int) {
        guard let entry = jsonEntry(at: index), let storage = textView.textStorage, entry.value.count > 2,
              [UInt16(ascii: "{"), UInt16(ascii: "[")].contains((storage.string as NSString).character(at: entry.value.lowerBound))
        else { return }
        let contents = NSRange(entry.value.lowerBound + 1..<entry.value.upperBound - 1)
        if let fold = storage.attribute(.jsonFold, at: contents.location, effectiveRange: nil) as? JSONFold {
            storage.replaceCharacters(in: contents, with: JSONRenderer.unfold(fold, source: source, depth: entry.depth))
        } else {
            let fold = JSONFold(.text(storage.attributedSubstring(from: contents)))
            storage.replaceCharacters(in: contents, with: JSONRenderer.placeholder(fold))
        }
        hideHover()
        refreshHover()
    }

    /// Items that fold JSON to a level (their tag), or unfold all of it (0). Without a target they go up the responder chain.
    public static func foldMenu(target: AnyObject? = nil) -> NSMenu {
        let menu = NSMenu(title: "Fold")
        for level in [1, 2, 3, 4, 5, 0] {
            if level == 0 { menu.addItem(.separator()) }
            let item = menu.addItem(
                withTitle: level == 0 ? "Unfold All" : "Fold to Level \(level)", action: #selector(foldToLevel(_:)), keyEquivalent: "")
            item.target = target
            item.tag = level
        }
        return menu
    }

    @objc private func foldToLevel(_ item: NSMenuItem) {
        let level = item.tag == 0 ? Int.max : item.tag
        loadTask?.cancel()
        loadTask = Task { [weak self, source, note] in
            var document = await Self.render(json: source, foldLevel: level)
            guard !Task.isCancelled else { return }
            document.note = note
            self?.apply(document)
        }
    }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool { item.action != #selector(foldToLevel(_:)) || isJSON }

    public func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        guard isJSON else { return menu }
        var items: [NSMenuItem] = []
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = charIndex
            items.append(item)
        }
        if let entry = jsonEntry(at: charIndex) {
            add("Copy Value", #selector(copyJSONValue(_:)))
            if !entry.path.isEmpty {
                add("Copy Path", #selector(copyJSONPath(_:)))
                items.last?.toolTip = entry.path
                // What was clicked comes first.
                if entry.key?.contains(charIndex) == true { items.swapAt(0, 1) }
            }
            if let hit = jsonHit(at: charIndex), let isFolded = isFolded(line: hit.block.range) {
                add(isFolded ? "Unfold" : "Fold", #selector(toggleFoldFromMenu(_:)))
            }
        }
        let levels = NSMenuItem(title: "Fold to Level", action: nil, keyEquivalent: "")
        levels.submenu = Self.foldMenu(target: self)
        for (i, item) in (items + [levels, .separator()]).enumerated() { menu.insertItem(item, at: i) }
        return menu
    }

    @objc private func copyPath(_ sender: CopyButton) {
        if let block = sender.block, copy(jsonEntry(at: block.range.location)?.path) { sender.flashCopied() }
    }

    @objc private func copyJSONValue(_ item: NSMenuItem) { copy(jsonValue(at: item.tag)) }
    @objc private func copyJSONPath(_ item: NSMenuItem) { copy(jsonEntry(at: item.tag)?.path) }

    @discardableResult
    private func copy(_ string: String?) -> Bool {
        guard let string else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(string, forType: .string)
    }

    // MARK: Copy

    enum CopyFormat: Int, CaseIterable {
        case plain, markdown, html, formatted

        var title: String {
            switch self {
            case .plain: "Copy as Plain Text"
            case .markdown: "Copy as Markdown"
            case .html: "Copy as HTML"
            case .formatted: "Copy as Formatted Text"
            }
        }
    }

    private func formatMenu() -> NSMenu {
        let menu = NSMenu()
        for format in CopyFormat.allCases {
            let item = NSMenuItem(title: format.title, action: #selector(copyAs(_:)), keyEquivalent: "")
            item.target = self
            item.tag = format.rawValue
            menu.addItem(item)
        }
        return menu
    }

    @objc private func copyBlock(_ sender: CopyButton) { copy(sender, as: sender === sectionButton ? .markdown : .plain) }

    @objc private func copyAs(_ item: NSMenuItem) {
        guard let format = CopyFormat(rawValue: item.tag) else { return }
        copy(item.menu === sectionButton.menu ? sectionButton : tableButton, as: format)
    }

    /// The section button copies the heading's section; the others their block. Markdown and HTML come
    /// from the source lines, so only tables and sections have them.
    func copy(_ button: CopyButton, as format: CopyFormat) {
        guard let block = button.block else { return }
        if block.kind == .jsonValue {
            if copy(jsonValue(at: block.range.location)) { button.flashCopied() }
            return
        }
        let section = button === sectionButton ? section(of: block) : nil
        let plain = { section.map { self.plainText($0.blocks) } ?? block.copyText }
        let markdown = { MarkdownRenderer.lines(section?.lines ?? block.sourceLines, of: self.source) }
        pasteboard.clearContents()
        switch format {
        case .plain: pasteboard.setString(plain(), forType: .string)
        case .markdown: pasteboard.setString(markdown(), forType: .string)
        case .html: pasteboard.setString(MarkdownRenderer.html(markdown()), forType: .string)
        case .formatted:
            // Without the charset, some apps read pasted HTML as Latin-1.
            pasteboard.setString("<meta charset=\"utf-8\">" + MarkdownRenderer.html(markdown()), forType: .html)
            pasteboard.setString(plain(), forType: .string)
        }
        button.flashCopied()
    }

    /// A heading's blocks up to the next heading of its level or higher, their source lines and rendered range.
    func section(of heading: BlockInfo) -> (blocks: ArraySlice<BlockInfo>, lines: Range<Int>, range: NSRange) {
        let start = Self.firstBlock(endingAfter: heading.range.location, in: blocks)
        guard start < blocks.count, blocks[start] === heading else { return ([heading], heading.sourceLines, heading.range) }
        let end = blocks[(start + 1)...].firstIndex { $0.kind == .heading && $0.level <= heading.level } ?? blocks.count
        let lines = heading.sourceLines.lowerBound..<(end < blocks.count ? blocks[end].sourceLines.lowerBound : Int.max)
        let range = NSRange(location: heading.range.location, length: NSMaxRange(blocks[end - 1].range) - heading.range.location)
        return (blocks[start..<end], lines, range)
    }

    /// Blocks as plain text: a table as TSV, a list item with its marker, a blank line between blocks but not list items.
    private func plainText(_ blocks: ArraySlice<BlockInfo>) -> String {
        let rendered = (textView.textStorage?.string ?? "") as NSString
        var out = "", previous: BlockInfo?
        for block in blocks {
            let unit = block.parent ?? block  // a cell stands for its table
            guard unit !== previous else { continue }
            var text = unit.copyText
            if unit.kind == .listItem {
                // The rendered text has the marker, then a tab: "•\tone".
                text = rendered.substring(with: unit.range).replacingOccurrences(of: "\u{2028}", with: "\n")
                if let tab = text.firstIndex(of: "\t") { text.replaceSubrange(tab...tab, with: " ") }
                while text.last?.isNewline == true { text.removeLast() }
            }
            if let previous { out += previous.kind == .listItem && unit.kind == .listItem ? "\n" : "\n\n" }
            out += text
            previous = unit
        }
        return out
    }
}
