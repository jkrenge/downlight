import AppKit
import MarkdownCore

// Loads fonts and text classes while the main thread is busy launching, ready for the first document.
DispatchQueue.global(qos: .userInitiated).async { _ = MarkdownRenderer.render("# a\n\nb `c` **d**\n\n```\ne\n```\n") }
let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
