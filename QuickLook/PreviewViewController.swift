import AppKit
import MarkdownCore
import QuickLookUI

final class PreviewViewController: NSViewController, QLPreviewingController {
    private let markdownView = MarkdownView()

    override func loadView() {
        view = markdownView
        preferredContentSize = NSSize(width: 800, height: 900)
    }

    func preparePreviewOfFile(at url: URL) async throws {
        // Quick Look runs on every selection in Finder, so a huge file gets a quick partial preview.
        markdownView.load(url: url, maxBytes: 1_000_000)
    }
}
