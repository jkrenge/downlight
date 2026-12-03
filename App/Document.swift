import AppKit
import MarkdownCore
import UniformTypeIdentifiers

let markdownType = UTType("net.daringfireball.markdown") ?? .plainText

/// A Markdown or plain-text file. Markdown opens rendered and can be switched to its source; other text opens as source.
@objc(Document)
final class Document: NSDocument {
    private(set) var text = ""
    /// Kept so a file is written back in the encoding it was read in.
    private var encoding = String.Encoding.utf8

    /// Nothing is written to the file until Save.
    override class var autosavesInPlace: Bool { false }

    var isMarkdown: Bool { fileType.flatMap(UTType.init)?.conforms(to: markdownType) ?? true }

    private var windowController: DocumentWindowController? { windowControllers.first as? DocumentWindowController }

    override func makeWindowControllers() {
        addWindowController(DocumentWindowController(document: self))
    }

    // NSDocument calls these on the main thread unless a subclass opts into concurrent reading or async saving.

    override func read(from data: Data, ofType typeName: String) throws {
        MainActor.assumeIsolated {
            // Latin-1 maps every byte, so a file that isn't UTF-8 still saves back unchanged.
            (text, encoding) = String(data: data, encoding: .utf8).map { ($0, .utf8) }
                ?? (String(data: data, encoding: .isoLatin1) ?? "", .isoLatin1)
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
    private let editorScroll = NSTextView.scrollableTextView()
    private var editor: NSTextView { editorScroll.documentView as! NSTextView }
    private var isEditing = false

    var source: String { editor.string }

    init(document: Document) {
        let window = NSWindow(
            contentRect: preview.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init(window: window)
        shouldCascadeWindows = false
        window.isRestorable = false
        let content = NSView(frame: preview.frame)
        for view in [preview, editorScroll] as [NSView] {
            view.frame = content.bounds
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
        }
        window.contentView = content
        // Only one open window can own an autosave name; the rest cascade from it.
        if !window.setFrameAutosaveName(Self.frameName) {
            window.setFrameUsingName(Self.frameName)
        } else if !window.setFrameUsingName(Self.frameName) {
            window.center()
        }
        Self.cascadePoint = window.cascadeTopLeft(from: Self.cascadePoint)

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

        if document.isMarkdown {
            let toolbar = NSToolbar(identifier: "Document")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
            window.toolbarStyle = .unifiedCompact
        }
        editor.string = document.text
        // A new document or plain text opens ready to type; an existing Markdown file opens rendered.
        setEditing(!document.isMarkdown || document.fileURL == nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows the document's text again after it was read from disk.
    func reload() {
        guard let document = document as? Document else { return }
        editor.string = document.text
        if !isEditing { render() }
    }

    @objc func toggleEditing(_ sender: Any?) {
        guard (document as? Document)?.isMarkdown == true else { return }
        setEditing(!isEditing)
    }

    private func setEditing(_ editing: Bool) {
        isEditing = editing
        editorScroll.isHidden = !editing
        preview.isHidden = editing
        if editing {
            window?.makeFirstResponder(editor)
        } else {
            render()
            window?.makeFirstResponder(preview.textView)
        }
        if let item = window?.toolbar?.items.first(where: { $0.itemIdentifier == Self.toggleItem }) { style(item) }
    }

    private func render() {
        preview.load(markdown: editor.string, baseURL: (document as? NSDocument)?.fileURL?.deletingLastPathComponent())
    }

    private var toggleTitle: String { isEditing ? "Show Preview" : "Edit Markdown" }

    private func style(_ item: NSToolbarItem) {
        item.label = isEditing ? "Preview" : "Edit"
        item.toolTip = toggleTitle
        item.image = NSImage(systemSymbolName: isEditing ? "eye" : "pencil", accessibilityDescription: toggleTitle)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(toggleEditing(_:)) else { return true }
        item.title = toggleTitle
        return (document as? Document)?.isMarkdown == true
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, Self.toggleItem] }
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
