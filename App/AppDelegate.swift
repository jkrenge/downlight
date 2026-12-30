import AppKit
import MarkdownCore
import os
import UniformTypeIdentifiers

private let log = Logger(subsystem: "io.github.jkrenge.downlight", category: "app")
private let offeredDefaultKey = "DidOfferDefaultHandler"
private let folderBookmarksKey = "FolderBookmarks"

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Milliseconds. The buttons are icons that come and go with the pointer, so say what they do sooner than AppKit would.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 400])
        NSApp.mainMenu = makeMainMenu()
        restoreFolderAccess()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !UserDefaults.standard.bool(forKey: offeredDefaultKey) {
            UserDefaults.standard.set(true, forKey: offeredDefaultKey)
            if !isDefault(for: markdownType) { makeDefault(for: [markdownType]) }
        }
    }

    /// The folder prompt is the only window while it asks; closing it must not quit before the file opens.
    private var isAskingForFolder = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !isAskingForFolder }
    // AppKit asks only when launched without a file or link: people double-click files to read them,
    // so opening the app on its own gives a blank page to type in.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { true }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.map(Self.fileURL).forEach(open)
    }

    /// Turns `downlight:///Users/me/notes.md` (or `downlight://~/notes.md`) into a file URL; other URLs pass through.
    static func fileURL(_ url: URL) -> URL {
        guard let scheme = url.scheme, scheme.lowercased() == "downlight" else { return url }
        let rest = url.absoluteString.dropFirst(scheme.count + 1).drop { $0 == "/" }
        let path = String(rest).removingPercentEncoding ?? String(rest)
        return URL(fileURLWithPath: path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : "/" + path)
    }

    // MARK: Opening

    private func open(_ url: URL) {
        if Self.isSandboxed, !Self.canRead(url) {
            askForFolder(containing: url)
            return
        }
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error, (error as? CocoaError)?.code != .userCancelled { NSApp.presentError(error) }
        }
    }

    @objc func showOpenPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [markdownType, .plainText, .json]
        panel.allowsMultipleSelection = true
        panel.begin { [self] response in
            if response == .OK { panel.urls.forEach(open) }
        }
    }

    // MARK: Folder access

    // The App Store build is sandboxed: it can read files the user opened, but not a path from a downlight:// link.
    // Once the user allows a folder, a bookmark keeps that access for links into it from then on.

    private static var isSandboxed: Bool { ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil }

    /// False only when the sandbox refuses the file; a missing file is left for the document to report.
    private static func canRead(_ url: URL) -> Bool {
        do {
            try FileHandle(forReadingFrom: url).close()
            return true
        } catch {
            let error = error as NSError
            // FileHandle reports the sandbox's refusal as a write error (513) even when opening for reading.
            let refused: [CocoaError.Code] = [.fileReadNoPermission, .fileWriteNoPermission]
            return !(error.domain == NSCocoaErrorDomain && refused.map(\.rawValue).contains(error.code)
                || error.domain == NSPOSIXErrorDomain && [EPERM, EACCES].contains(Int32(error.code)))
        }
    }

    private func restoreFolderAccess() {
        let saved = UserDefaults.standard.array(forKey: folderBookmarksKey) as? [Data] ?? []
        let kept = saved.compactMap { data -> Data? in
            var stale = false
            guard let folder = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
                  folder.startAccessingSecurityScopedResource() else { return nil }
            return stale ? (try? folder.bookmarkData(options: .withSecurityScope)) ?? data : data
        }
        if kept != saved { UserDefaults.standard.set(kept, forKey: folderBookmarksKey) }
    }

    private func askForFolder(containing url: URL) {
        let panel = NSOpenPanel()
        panel.message = "To open “\(url.lastPathComponent)” from a link, allow Downlight to read its folder. "
            + "Choose a folder further up to allow links to everything inside it."
        panel.prompt = "Allow"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.showsHiddenFiles = true
        panel.directoryURL = url.deletingLastPathComponent()
        isAskingForFolder = true
        panel.begin { [self] response in
            isAskingForFolder = false
            guard response == .OK, let folder = panel.url else {
                if NSDocumentController.shared.documents.isEmpty { NSApp.terminate(nil) }
                return
            }
            do {
                let bookmark = try folder.bookmarkData(options: .withSecurityScope)
                let saved = UserDefaults.standard.array(forKey: folderBookmarksKey) as? [Data] ?? []
                UserDefaults.standard.set(saved + [bookmark], forKey: folderBookmarksKey)
            } catch {
                log.error("Saving folder access failed: \(error.localizedDescription, privacy: .public)")
            }
            // The panel's own grant lasts until quit; asks again if the chosen folder doesn't hold the file.
            open(url)
        }
    }

    // MARK: Default handler

    private func isDefault(for type: UTType) -> Bool {
        NSWorkspace.shared.urlForApplication(toOpen: type)?.resolvingSymlinksInPath()
            == Bundle.main.bundleURL.resolvingSymlinksInPath()
    }

    private func makeDefault(for types: [UTType]) {
        Task {
            // One at a time: macOS may show its own consent prompt for each.
            for type in types {
                do {
                    try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type)
                } catch {
                    log.error("Setting default viewer for \(type.identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    @objc func chooseDefaults(_ sender: Any?) {
        let types: [(title: String, type: UTType)] = [
            ("Markdown", markdownType), ("JSON", .json), ("Text (.txt), as Markdown", .plainText),
        ]
        let boxes = types.map { title, type in
            let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            // macOS can only hand a type to another app, not take it back, so one already set stays checked.
            box.state = isDefault(for: type) ? .on : .off
            box.isEnabled = box.state == .off
            return box
        }
        let stack = NSStackView(views: boxes)
        stack.orientation = .vertical
        stack.alignment = .leading
        // As wide as the alert's text; it would centre anything narrower.
        stack.frame.size = NSSize(width: 228, height: stack.fittingSize.height)

        let alert = NSAlert()
        alert.messageText = "Open these files in Downlight by default?"
        alert.informativeText = "To switch back later, select a file in Finder, choose File > Get Info and change “Open with”."
        alert.accessoryView = stack
        alert.addButton(withTitle: "Set as Default")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        makeDefault(for: zip(boxes, types).filter { $0.0.isEnabled && $0.0.state == .on }.map(\.1.type))
    }

    // MARK: Menu

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let app = submenu(in: main, "Downlight")
        app.addItem(withTitle: "About Downlight", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: "Set as Default Viewer…", action: #selector(chooseDefaults(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Downlight", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Downlight", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu(in: main, "File")
        file.addItem(withTitle: "New", action: #selector(NSDocumentController.newDocument(_:)), keyEquivalent: "n")
        file.addItem(withTitle: "Open…", action: #selector(showOpenPanel(_:)), keyEquivalent: "o")
        file.addItem(.separator())
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.addItem(withTitle: "Save", action: #selector(NSDocument.save(_:)), keyEquivalent: "s")
        file.addItem(withTitle: "Save As…", action: #selector(NSDocument.saveAs(_:)), keyEquivalent: "s")
            .keyEquivalentModifierMask = [.command, .shift]

        let edit = submenu(in: main, "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let find = NSMenu(title: "Find")
        edit.addItem(withTitle: "Find", action: nil, keyEquivalent: "").submenu = find
        let findItems: [(String, String, NSEvent.ModifierFlags, NSTextFinder.Action)] = [
            ("Find…", "f", .command, .showFindInterface),
            ("Find Next", "g", .command, .nextMatch),
            ("Find Previous", "g", [.command, .shift], .previousMatch),
            ("Use Selection for Find", "e", .command, .setSearchString),
        ]
        for (title, key, modifiers, action) in findItems {
            let item = find.addItem(withTitle: title, action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.tag = action.rawValue
        }

        let view = submenu(in: main, "View")
        view.addItem(withTitle: "Edit Source", action: #selector(DocumentWindowController.toggleEditing(_:)), keyEquivalent: "e")
            .keyEquivalentModifierMask = [.command, .shift]
        let fold = MarkdownView.foldMenu()
        for item in fold.items where !item.isSeparatorItem {
            item.keyEquivalent = String(item.tag)
            item.keyEquivalentModifierMask = [.command, .option]
        }
        view.addItem(withTitle: "Fold JSON", action: nil, keyEquivalent: "").submenu = fold
        view.addItem(.separator())
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]

        let window = submenu(in: main, "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window

        return main
    }

    private func submenu(in menu: NSMenu, _ title: String) -> NSMenu {
        let sub = NSMenu(title: title)
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
        return sub
    }
}
