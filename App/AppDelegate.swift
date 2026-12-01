import AppKit
import MarkdownCore
import os
import UniformTypeIdentifiers

private let log = Logger(subsystem: "io.github.jkrenge.downlight", category: "app")
private let markdownType = UTType("net.daringfireball.markdown") ?? .plainText
private let offeredDefaultKey = "DidOfferDefaultHandler"

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let frameName = "DocumentWindow"
    private var windows: [URL: NSWindow] = [:]
    private var cascadePoint = NSPoint.zero

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Files passed at launch arrive via application(_:open:) around now; wait one turn before deciding.
        DispatchQueue.main.async { [self] in
            if windows.isEmpty { showOpenPanel(nil) }
            if !UserDefaults.standard.bool(forKey: offeredDefaultKey) {
                UserDefaults.standard.set(true, forKey: offeredDefaultKey)
                if !isDefaultHandler { makeDefault(nil) }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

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

    // MARK: Windows

    private func open(_ url: URL) {
        let url = url.standardizedFileURL
        if let window = windows[url] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let view = MarkdownView(frame: NSRect(x: 0, y: 0, width: 900, height: 1000))
        let window = NSWindow(
            contentRect: view.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.title = url.lastPathComponent
        window.representedURL = url
        window.delegate = self
        // Only one open window can own an autosave name; the rest cascade from it.
        if !window.setFrameAutosaveName(Self.frameName) {
            window.setFrameUsingName(Self.frameName)
        } else if !window.setFrameUsingName(Self.frameName) {
            window.center()
        }
        cascadePoint = window.cascadeTopLeft(from: cascadePoint)
        windows[url] = window
        window.makeKeyAndOrderFront(nil)
        view.load(url: url)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== window }
    }

    @objc func showOpenPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [markdownType]
        panel.allowsMultipleSelection = true
        panel.begin { [self] response in
            if response == .OK {
                panel.urls.forEach(open)
            } else if windows.isEmpty {
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: Default handler

    private var isDefaultHandler: Bool {
        NSWorkspace.shared.urlForApplication(toOpen: markdownType)?.resolvingSymlinksInPath()
            == Bundle.main.bundleURL.resolvingSymlinksInPath()
    }

    @objc func makeDefault(_ sender: Any?) {
        // macOS shows its own consent prompt.
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: markdownType) { error in
            if let error { log.error("Setting default Markdown viewer failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    // MARK: Menu

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let app = submenu(in: main, "Downlight")
        app.addItem(withTitle: "About Downlight", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: "Set as Default Markdown Viewer", action: #selector(makeDefault(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Downlight", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Downlight", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let file = submenu(in: main, "File")
        file.addItem(withTitle: "Open…", action: #selector(showOpenPanel(_:)), keyEquivalent: "o")
        file.addItem(.separator())
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        let edit = submenu(in: main, "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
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
