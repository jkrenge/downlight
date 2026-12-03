import AppKit

/// Read-only Markdown document view with per-block hover copy buttons.
@MainActor
public final class MarkdownView: NSView {
    typealias Hit = (block: BlockInfo, table: BlockInfo?)

    private static let maxTextWidth: CGFloat = 820
    private static let buttonSize: CGFloat = 22

    public let textView: NSTextView
    let blockButton = CopyButton()
    let tableButton = CopyButton()
    /// Beside a heading's own button: copies the heading and everything up to the next heading of its level or higher.
    let sectionButton = CopyButton()
    var pasteboard = NSPasteboard.general

    private let scrollView = NSScrollView()
    private let highlight = BlockHighlightView()
    private var hovered: BlockInfo?
    private var blocks: [BlockInfo] = []
    private var source = ""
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
        textView = NSTextView(frame: NSRect(origin: .zero, size: frame.size), textContainer: container)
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
        tableButton.menu = formatMenu()
        sectionButton.menu = formatMenu()
        sectionButton.onHover = { [weak self] in self?.previewSection($0) }
        highlight.isHidden = true

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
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

    /// Renders `markdown` off the main thread, then displays it.
    public func load(markdown: String, baseURL: URL?) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let document = await Self.render(markdown, baseURL: baseURL)
            guard !Task.isCancelled else { return }
            self?.apply(document)
        }
    }

    @concurrent
    private nonisolated static func render(_ markdown: String, baseURL: URL?) async -> sending RenderedDocument {
        MarkdownRenderer.render(markdown, baseURL: baseURL)
    }

    @concurrent
    private nonisolated static func render(_ url: URL, maxBytes: Int?) async throws -> sending RenderedDocument {
        let baseURL = url.deletingLastPathComponent()
        guard let maxBytes else {
            return MarkdownRenderer.render(String(decoding: try Data(contentsOf: url), as: UTF8.self), baseURL: baseURL)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // One byte past the cap tells whether there is more, and whether the cap splits a UTF-8 sequence.
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count > maxBytes else {
            return MarkdownRenderer.render(String(decoding: data, as: UTF8.self), baseURL: baseURL)
        }
        let document = MarkdownRenderer.render(
            String(decoding: data.prefix(previewCut(data, maxBytes: maxBytes)), as: UTF8.self), baseURL: baseURL)
        let text = NSMutableAttributedString(attributedString: document.text)
        let size = ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)
        text.append(note("\nShowing the first \(size). Open the file in Downlight to see all of it.\n"))
        return RenderedDocument(text: text, blocks: document.blocks, source: document.source)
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
        textView.textStorage?.setAttributedString(document.text)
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

    private func updateTextWidth() {
        let width = scrollView.contentSize.width
        // 44pt minimum leaves room for a block's copy button in the right margin.
        let inset = NSSize(width: max(44, ((width - Self.maxTextWidth) / 2).rounded()), height: 40)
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
           let hit = Self.hit(in: blocks, text: storage, at: index) {
            if hit.block !== hovered { show(hit) }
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
        if block.kind == .tableCell,
           let cell = (storage.attribute(.paragraphStyle, at: block.range.location, effectiveRange: nil) as? NSParagraphStyle)?
               .textBlocks.last {
            // boundsRect is keyed by the cell's whole glyph range (with its newline), not the copyable text's.
            let cellGlyphs = layoutManager.glyphRange(
                forCharacterRange: storage.range(of: cell, at: block.range.location), actualCharacterRange: nil)
            layoutManager.ensureLayout(forGlyphRange: cellGlyphs)
            return layoutManager.boundsRect(for: cell, glyphRange: cellGlyphs).offsetBy(dx: origin.x, dy: origin.y)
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
        let s = Self.buttonSize
        let rect = frame(of: hit.block)
        highlight.frame = rect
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
            blockButton.frame = NSRect(x: rect.maxX + 4, y: rect.minY, width: s, height: s)
            keepZone = rect.union(blockButton.frame)
            if hit.block.kind == .heading {
                // Below the heading's button: the margin is too narrow for two side by side.
                sectionButton.frame = blockButton.frame.offsetBy(dx: 0, dy: s + 4)
                sectionButton.configure(hit.block, label: "Copy section", symbol: "list.bullet.below.rectangle")
                keepZone = keepZone.union(sectionButton.frame)
            }
        }
        keepZone = keepZone.insetBy(dx: -6, dy: -6)
        highlight.isHidden = false
        blockButton.isHidden = false
        tableButton.isHidden = hit.table == nil
        sectionButton.isHidden = hit.block.kind != .heading

        guard wasHidden, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let views: [NSView] = [highlight, blockButton, tableButton, sectionButton]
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
    }

    /// While the pointer is on the section button, the highlight covers what it copies.
    private func previewSection(_ entered: Bool) {
        guard let heading = hovered, heading.kind == .heading, !highlight.isHidden else { return }
        guard entered else { highlight.frame = frame(of: heading); return }
        let section = section(of: heading)
        // A table cell's frame takes in its padding and border, which the text's own rect leaves out.
        highlight.frame = columnRect(section.range).union(section.blocks.last.map(frame(of:)) ?? .zero)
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

    @objc private func copyBlock(_ sender: CopyButton) { copy(sender, as: .plain) }

    @objc private func copyAs(_ item: NSMenuItem) {
        guard let format = CopyFormat(rawValue: item.tag) else { return }
        copy(item.menu === sectionButton.menu ? sectionButton : tableButton, as: format)
    }

    /// The section button copies the heading's section; the others their block. Markdown and HTML come
    /// from the source lines, so only tables and sections have them.
    func copy(_ button: CopyButton, as format: CopyFormat) {
        guard let block = button.block else { return }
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
