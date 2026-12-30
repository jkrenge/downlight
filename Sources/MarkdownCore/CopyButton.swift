import AppKit

/// Hover copy button; MarkdownView moves it to whichever block is under the pointer.
final class CopyButton: NSButton {
    private(set) var block: BlockInfo?
    private var label = "", symbol = ""
    /// Called with true when the pointer enters the button, false when it leaves.
    var onHover: ((Bool) -> Void)?
    private var isHovering = false { didSet { contentTintColor = isHovering ? .labelColor : .secondaryLabelColor } }
    private var resetTask: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        contentTintColor = .secondaryLabelColor
        isHidden = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(_ block: BlockInfo, label: String? = nil, symbol: String = "doc.on.doc") {
        self.block = block
        self.label = label ?? "Copy \(block.kind.displayName)"
        self.symbol = symbol
        reset()
    }

    private func reset() {
        resetTask?.cancel()
        toolTip = menu == nil ? label : "\(label) – right-click for other formats"
        setAccessibilityLabel(label)
        setSymbol(symbol)
    }

    func flashCopied() {
        setSymbol("checkmark")
        setAccessibilityLabel("Copied")
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [.announcement: "Copied"])
        resetTask?.cancel()
        resetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self else { return }
            self.reset()
        }
    }

    private func setSymbol(_ name: String) {
        image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: block?.kind == .jsonValue ? 9 : 11, weight: .medium))
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.controlBackgroundColor.setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.stroke()
        super.draw(dirtyRect)
    }

    // No super: NSView would forward these up the responder chain to MarkdownView.
    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        onHover?(false)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// NSTextView sets the I-beam on every mouse move, also over its subviews, which overrides their cursor rects.
final class ButtonHostTextView: NSTextView {
    override func mouseMoved(with event: NSEvent) {
        if isOverButton(event) { NSCursor.pointingHand.set() } else { super.mouseMoved(with: event) }
    }

    override func cursorUpdate(with event: NSEvent) {
        if isOverButton(event) { NSCursor.pointingHand.set() } else { super.cursorUpdate(with: event) }
    }

    private func isOverButton(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return subviews.contains { $0 is CopyButton && !$0.isHidden && $0.frame.contains(point) }
    }
}

/// The single block highlight. Click-through so text selection works underneath.
final class BlockHighlightView: NSView {
    var cornerRadius: CGFloat = 6 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.blockFill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension BlockKind {
    var displayName: String {
        switch self {
        case .paragraph: "paragraph"
        case .heading: "heading"
        case .codeBlock: "code"
        case .listItem: "list item"
        case .table: "table"
        case .tableCell: "cell"
        case .jsonValue: "value"
        }
    }
}
