import AppKit
import Testing
@testable import MarkdownCore

/// "Hello world\n\n" then a 2×2 table A B / 1 2. Newlines belong to no block.
struct SampleDoc {
    let text = NSMutableAttributedString()
    let paragraph = BlockInfo(kind: .paragraph, copyText: "Hello world")
    let table = BlockInfo(kind: .table, copyText: "A\tB\n1\t2")
    var cells: [BlockInfo] = []
    var blocks: [BlockInfo] = []
    var document: RenderedDocument { RenderedDocument(text: text, blocks: blocks) }

    init() {
        append("Hello world", block: paragraph)
        append("\n\n")
        let start = text.length
        let textTable = NSTextTable()
        textTable.numberOfColumns = 2
        for (i, value) in ["A", "B", "1", "2"].enumerated() {
            let cellBlock = NSTextTableBlock(table: textTable, startingRow: i / 2, rowSpan: 1, startingColumn: i % 2, columnSpan: 1)
            cellBlock.setWidth(6, type: .absoluteValueType, for: .padding)
            cellBlock.setWidth(1, type: .absoluteValueType, for: .border)
            cellBlock.setBorderColor(.separatorColor)
            let style = NSMutableParagraphStyle()
            style.textBlocks = [cellBlock]
            let cell = BlockInfo(kind: .tableCell, copyText: value, parent: table)
            cell.range = NSRange(location: text.length, length: value.utf16.count)
            cells.append(cell)
            append(value, block: cell, style: style)
            append("\n", style: style)
        }
        table.range = NSRange(location: start, length: text.length - start)
    }

    private mutating func append(_ string: String, block: BlockInfo? = nil, style: NSParagraphStyle? = nil) {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor,
        ]
        if let block {
            block.range = NSRange(location: text.length, length: string.utf16.count)
            blocks.append(block)
        }
        if let style { attributes[.paragraphStyle] = style }
        text.append(NSAttributedString(string: string, attributes: attributes))
    }
}

@MainActor
struct ViewTests {
    let doc = SampleDoc()

    @Test func paragraphHit() throws {
        let hit = try #require(MarkdownView.hit(in: doc.blocks, text: doc.text, at: 3))
        #expect(hit.block === doc.paragraph)
        #expect(hit.table == nil)
        // The newline right after a line's text maps back to that block.
        #expect(MarkdownView.hit(in: doc.blocks, text: doc.text, at: 11)?.block === doc.paragraph)
    }

    @Test func tableCellHitReturnsCellAndTable() throws {
        let cell = doc.cells[1]
        let hit = try #require(MarkdownView.hit(in: doc.blocks, text: doc.text, at: cell.range.location))
        #expect(hit.block === cell)
        #expect(hit.table === doc.table)
    }

    @Test func hitOutsideAnyBlockIsNil() {
        #expect(MarkdownView.hit(in: doc.blocks, text: doc.text, at: 12) == nil) // blank line
        #expect(MarkdownView.hit(in: doc.blocks, text: doc.text, at: doc.text.length) == nil)
        #expect(MarkdownView.hit(in: doc.blocks, text: doc.text, at: -1) == nil)
    }

    @Test func hitFindsEveryRenderedBlock() {
        let rendered = MarkdownRenderer.render("# H\n\nText\n\n```\ncode\n```\n\n| a | b |\n|---|---|\n| c | d |\n\n- one\n- two\n\n---\n\nEnd")
        for block in rendered.blocks {
            for i in block.range.location..<NSMaxRange(block.range) {
                let hit = MarkdownView.hit(in: rendered.blocks, text: rendered.text, at: i)
                #expect(hit?.block === block && hit?.table === block.parent)
            }
        }
        #expect(rendered.blocks.count == 10)  // heading, paragraph, code, 4 cells, 2 items, paragraph
    }

    @Test func copyButtonsWriteToInjectedPasteboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let view = MarkdownView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        view.pasteboard = pasteboard
        view.display(doc.document)

        let cell = doc.cells[1]
        view.show(try #require(MarkdownView.hit(in: doc.blocks, text: doc.text, at: cell.range.location)))
        #expect(!view.blockButton.isHidden && !view.tableButton.isHidden)
        #expect(view.blockButton.accessibilityLabel() == "Copy cell")
        // Cell B is the right column, so its button sits just inside the table's right edge,
        // and the table button just outside it. Both lie below the paragraph.
        #expect(abs(view.tableButton.frame.minX - view.blockButton.frame.maxX - 9) < 1)
        #expect(view.tableButton.frame.minY > 60)
        #expect(view.blockButton.frame.minY > view.tableButton.frame.minY)

        view.blockButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == "B")
        #expect(view.blockButton.accessibilityLabel() == "Copied")
        view.tableButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == "A\tB\n1\t2")

        view.show(try #require(MarkdownView.hit(in: doc.blocks, text: doc.text, at: 0)))
        #expect(view.tableButton.isHidden)
        view.blockButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == "Hello world")
    }

    @Test func sectionAndTableCopyFormats() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let markdown = "# Top\n\n## Part\n\nSome *text*\n\n- one\n- two\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n### Sub\n\nDeep\n\n## Next\n"
        let rendered = MarkdownRenderer.render(markdown)
        let view = MarkdownView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        view.pasteboard = pasteboard
        view.display(rendered)
        let part = try #require(rendered.blocks.first { $0.copyText == "Part" })
        view.show(try #require(MarkdownView.hit(in: rendered.blocks, text: rendered.text, at: part.range.location)))
        #expect(!view.sectionButton.isHidden && view.sectionButton.menu != nil && view.blockButton.menu == nil)
        #expect(view.sectionButton.frame.minY > view.blockButton.frame.maxY)

        view.blockButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == "Part")
        view.sectionButton.performClick(nil)
        #expect(pasteboard.string(forType: .string) == "Part\n\nSome text\n\n• one\n• two\n\na\tb\n1\t2\n\nSub\n\nDeep")
        view.copy(view.sectionButton, as: .markdown)
        #expect(pasteboard.string(forType: .string)
            == "## Part\n\nSome *text*\n\n- one\n- two\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n### Sub\n\nDeep")
        view.copy(view.sectionButton, as: .html)
        #expect(pasteboard.string(forType: .string)?.hasPrefix("<h2>Part</h2>\n<p>Some <em>text</em></p>") == true)
        view.copy(view.sectionButton, as: .formatted)
        #expect(pasteboard.string(forType: .html)?.contains("<h3>Sub</h3>") == true)
        #expect(pasteboard.string(forType: .string)?.hasPrefix("Part\n\nSome text") == true)

        let cell = try #require(rendered.blocks.first { $0.parent != nil })
        view.show(try #require(MarkdownView.hit(in: rendered.blocks, text: rendered.text, at: cell.range.location)))
        #expect(view.sectionButton.isHidden)
        view.copy(view.tableButton, as: .markdown)
        #expect(pasteboard.string(forType: .string) == "| a | b |\n|---|---|\n| 1 | 2 |")

        // The last section runs to the end of the document.
        let next = try #require(rendered.blocks.last)
        #expect(view.section(of: next).lines == 17..<Int.max)
    }

    @Test func rightAlignedCellButtonSitsAtLeftEdge() throws {
        let rendered = MarkdownRenderer.render("| Name | Count |\n|:--|--:|\n| Apple | 1,204 |")
        let view = MarkdownView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        view.display(rendered)
        func button(over value: String) throws -> NSRect {
            let cell = try #require(rendered.blocks.first { $0.copyText == value })
            view.show(try #require(MarkdownView.hit(in: rendered.blocks, text: rendered.text, at: cell.range.location)))
            return view.blockButton.frame
        }
        // Left-aligned "Apple" puts its button at its cell's right edge, right-aligned "1,204" at its left edge:
        // the two buttons meet across the column border instead of covering the number.
        let gap = try button(over: "1,204").minX - button(over: "Apple").maxX
        #expect(gap > 0 && gap < 12)
    }

    @Test func previewCutsAtLineEndOrCharacterStart() {
        let lines = Data("ab\ncd\r\nef".utf8)
        #expect(MarkdownView.previewCut(lines, maxBytes: 7) == 7)
        #expect(MarkdownView.previewCut(lines, maxBytes: 6) == 6)   // after the \r of \r\n
        #expect(MarkdownView.previewCut(lines, maxBytes: 5) == 5)   // the byte past the cap ends "cd"
        #expect(MarkdownView.previewCut(lines, maxBytes: 4) == 3)
        #expect(MarkdownView.previewCut(Data("ab\ncd\n".utf8), maxBytes: 5) == 5)
        let garbage = Data("# T ".utf8) + Data(repeating: 0x80, count: 20)
        #expect(MarkdownView.previewCut(garbage, maxBytes: 10) == 7)   // at most 3 steps back
        let euro = Data("x€€".utf8)  // € is 3 bytes
        #expect(MarkdownView.previewCut(euro, maxBytes: 4) == 4)   // the cap ends a sequence
        #expect(MarkdownView.previewCut(euro, maxBytes: 5) == 4)   // the cap splits one
        #expect(MarkdownView.previewCut(euro, maxBytes: 2) == 1)
        #expect(MarkdownView.previewCut(euro[1...], maxBytes: 2) == 0)
    }

    @Test func loadCapsInputAndNotes() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".md")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("First\n\nSecond line\n\nThird".utf8).write(to: url)

        func loaded(_ maxBytes: Int?) async throws -> String {
            let view = MarkdownView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            view.load(url: url, maxBytes: maxBytes)
            let deadline = ContinuousClock.now + .seconds(10)
            while view.textView.string.isEmpty {
                try #require(ContinuousClock.now < deadline, "load never finished")
                try await Task.sleep(for: .milliseconds(5))
            }
            return view.textView.string
        }
        let capped = try await loaded(12)
        #expect(capped.hasPrefix(MarkdownRenderer.render("First\n\n").text.string))
        #expect(!capped.contains("Second"))
        #expect(capped.hasSuffix("\nShowing the first 12 bytes. Open the file in Downlight to see all of it.\n"))
        let full = MarkdownRenderer.render("First\n\nSecond line\n\nThird").text.string
        #expect(try await loaded(nil) == full)
        #expect(try await loaded(25) == full)  // exactly the file size: nothing cut
    }
}
