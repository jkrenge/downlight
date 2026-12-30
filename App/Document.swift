import AppKit
import MarkdownCore
import UniformTypeIdentifiers

let markdownType = UTType("net.daringfireball.markdown") ?? .plainText

/// A Markdown, JSON or plain-text file. It opens rendered and can be switched to its source; source code opens as source.
@objc(Document)
final class Document: NSDocument {
    private(set) var text = ""
    /// Kept so a file is written back in the encoding it was read in.
    private var encoding = String.Encoding.utf8

    /// Nothing is written to the file until Save.
    override class var autosavesInPlace: Bool { false }

    private var type: UTType { fileType.flatMap { UTType($0) } ?? markdownType }
    var isJSON: Bool { type.conforms(to: .json) }
    /// Plain text (.txt) is read as Markdown, but not the types that conform to it, such as source code and logs.
    var isRendered: Bool { type == .plainText || type.conforms(to: markdownType) || isJSON }

    private var windowController: DocumentWindowController? { windowControllers.first as? DocumentWindowController }

    override func makeWindowControllers() {
        // A new document or source code opens ready to type; other files open rendered.
        addWindowController(DocumentWindowController(document: self, isEditing: !isRendered || fileURL == nil))
    }

    // NSDocument calls these on the main thread unless a subclass opts into concurrent reading or async saving.

    override func read(from data: Data, ofType typeName: String) throws {
        MainActor.assumeIsolated {
            (text, encoding) = MarkdownView.decode(data)
            windowController?.reload()
        }
    }

    override func data(ofType typeName: String) throws -> Data {
        MainActor.assumeIsolated {
            text = windowController?.source ?? text
            if let data = text.data(using: encoding) { return data }
            // Typed characters Latin-1 can't hold: switch the file to UTF-8 rather than fail the save.
            encoding = .utf8
            return Data(text.utf8)
        }
    }
}

@MainActor
final class DocumentWindowController: NSWindowController, NSToolbarDelegate, NSMenuItemValidation {
    private static let frameName = "DocumentWindow"
    private static let toggleItem = NSToolbarItem.Identifier("ToggleEditing")
    private static var cascadePoint = NSPoint.zero

    private let preview = MarkdownView(frame: NSRect(x: 0, y: 0, width: 900, height: 1000))
    /// Made the first time the source is shown.
    private var editorScroll: NSScrollView?
    private var editor: NSTextView? { editorScroll?.documentView as? NSTextView }
    private var isEditing: Bool

    /// The edited source; nil while there is no editor, so the document's text is still current.
    var source: String? { editor?.string }

    init(document: Document, isEditing: Bool) {
        self.isEditing = isEditing
        // Before the window is made, so a large file renders on another thread meanwhile.
        if !isEditing { Self.render(document.text, of: document, in: preview) }
        let window = NSWindow(
            contentRect: preview.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init(window: window)
        // First, as it changes the frame: everything after is laid out once.
        if document.isRendered {
            let toolbar = NSToolbar(identifier: "Document")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
            window.toolbarStyle = .unifiedCompact
        }
        shouldCascadeWindows = false
        window.isRestorable = false
        let content = NSView(frame: preview.frame)
        content.addSubview(preview)
        preview.autoresizingMask = [.width, .height]
        window.contentView = content
        // Only one open window can own an autosave name; the rest cascade from it.
        if !window.setFrameAutosaveName(Self.frameName) {
            window.setFrameUsingName(Self.frameName)
        } else if !window.setFrameUsingName(Self.frameName) {
            window.center()
        }
        Self.cascadePoint = window.cascadeTopLeft(from: Self.cascadePoint)

        showMode(text: document.text)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        // The button takes as long to make as the rest of the toolbar, so it comes once the window is up.
        DispatchQueue.main.async { [weak self] in
            guard let toolbar = self?.window?.toolbar,
                  !toolbar.items.contains(where: { $0.itemIdentifier == Self.toggleItem }) else { return }
            toolbar.insertItem(withItemIdentifier: Self.toggleItem, at: toolbar.items.count)
        }
    }

    private func makeEditor(text: String) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let editor = scroll.documentView as! NSTextView
        editor.isRichText = false
        editor.allowsUndo = true
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 24, height: 20)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.string = text
        scroll.frame = preview.frame
        scroll.autoresizingMask = [.width, .height]
        preview.superview?.addSubview(scroll)
        return scroll
    }

    /// Shows the document's text again after it was read from disk.
    func reload() {
        guard let document = document as? Document else { return }
        editor?.string = document.text
        if !isEditing { Self.render(document.text, of: document, in: preview) }
    }

    @objc func toggleEditing(_ sender: Any?) {
        guard let document = document as? Document, document.isRendered else { return }
        isEditing.toggle()
        if !isEditing { Self.render(source ?? document.text, of: document, in: preview) }
        showMode(text: document.text)
    }

    /// Shows the editor, made with `text` the first time, or the preview.
    private func showMode(text: String) {
        if isEditing, editorScroll == nil { editorScroll = makeEditor(text: text) }
        editorScroll?.isHidden = !isEditing
        preview.isHidden = isEditing
        window?.makeFirstResponder(isEditing ? editor : preview.textView)
        if let item = window?.toolbar?.items.first(where: { $0.itemIdentifier == Self.toggleItem }) { style(item) }
    }

    private static func render(_ text: String, of document: Document, in preview: MarkdownView) {
        if document.isJSON {
            preview.load(json: text)
        } else {
            preview.load(markdown: text, baseURL: document.fileURL?.deletingLastPathComponent())
        }
    }

    private var toggleTitle: String { isEditing ? "Show Preview" : "Edit Source" }

    private func style(_ item: NSToolbarItem) {
        item.label = isEditing ? "Preview" : "Edit"
        item.toolTip = toggleTitle
        item.image = NSImage(systemSymbolName: isEditing ? "eye" : "pencil", accessibilityDescription: toggleTitle)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(toggleEditing(_:)) else { return true }
        item.title = toggleTitle
        return (document as? Document)?.isRendered == true
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, Self.toggleItem] }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.target = self
        item.action = #selector(toggleEditing(_:))
        item.isBordered = true
        style(item)
        return item
    }
}
