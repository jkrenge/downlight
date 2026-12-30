import AppKit
import Foundation
import Testing
@testable import MarkdownCore

private func substring(_ s: NSAttributedString, _ range: NSRange) -> String {
    (s.string as NSString).substring(with: range)
}

@Test func headingAndParagraph() throws {
    let doc = MarkdownRenderer.render("# Title\n\nHello *world* and **bold**")
    let s = doc.text
    #expect(s.string == "Title\nHello world and bold\n")
    let b = doc.blocks
    try #require(b.count == 2)
    #expect(b[0].kind == .heading)
    #expect(b[0].copyText == "Title")
    #expect(substring(s, b[0].range) == "Title\n")
    #expect(b[1].kind == .paragraph)
    #expect(b[1].copyText == "Hello world and bold")
    #expect(substring(s, b[1].range) == "Hello world and bold\n")

    let headingFont = try #require(s.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
    let bodyFont = try #require(s.attribute(.font, at: b[1].range.location, effectiveRange: nil) as? NSFont)
    #expect(headingFont.pointSize > bodyFont.pointSize)
    #expect(s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) is NSParagraphStyle)
    let italicAt = (s.string as NSString).range(of: "world").location
    let italic = try #require(s.attribute(.font, at: italicAt, effectiveRange: nil) as? NSFont)
    #expect(italic.fontDescriptor.symbolicTraits.contains(.italic))
}

@Test func codeBlockCopyText() throws {
    let doc = MarkdownRenderer.render("Intro\n\n```swift\nlet a = 1\n\tlet b = 2\n```\n")
    let s = doc.text
    let code = try #require(doc.blocks.first { $0.kind == .codeBlock })
    #expect(code.copyText == "let a = 1\n\tlet b = 2")
    #expect(substring(s, code.range) == "let a = 1\n\tlet b = 2\n")
    let font = try #require(s.attribute(.font, at: code.range.location, effectiveRange: nil) as? NSFont)
    #expect(font.isFixedPitch)
    let style = try #require(s.attribute(.paragraphStyle, at: code.range.location, effectiveRange: nil) as? NSParagraphStyle)
    #expect(style.textBlocks.last?.backgroundColor != nil)
}

@Test func table() throws {
    let doc = MarkdownRenderer.render("Before\n\n| Name | Qty |\n|:-----|----:|\n| `a` | 1 |\n| b c | 22 |\n\nAfter")
    let s = doc.text
    let cells = doc.blocks.filter { $0.kind == .tableCell }
    #expect(cells.count == 6)
    let table = try #require(cells.first?.parent)
    #expect(table.kind == .table)
    #expect(cells.allSatisfy { $0.parent === table })
    #expect(table.copyText == "Name\tQty\na\t1\nb c\t22")
    #expect(cells.map(\.copyText) == ["Name", "Qty", "a", "1", "b c", "22"])
    #expect(cells.map { substring(s, $0.range) } == ["Name\n", "Qty\n", "a\n", "1\n", "b c\n", "22\n"])
    #expect(substring(s, table.range) == "Name\nQty\na\n1\nb c\n22\n")

    let style = try #require(s.attribute(.paragraphStyle, at: cells[3].range.location, effectiveRange: nil) as? NSParagraphStyle)
    let cell = try #require(style.textBlocks.last as? NSTextTableBlock)
    #expect(cell.startingRow == 1 && cell.startingColumn == 1)
    #expect(style.alignment == .right)
    let header = try #require(s.attribute(.font, at: cells[0].range.location, effectiveRange: nil) as? NSFont)
    #expect(header.fontDescriptor.symbolicTraits.contains(.bold))
    let after = try #require(doc.blocks.last)
    #expect(after.kind == .paragraph && after.copyText == "After")
}

@Test func headingsAndTablesKnowTheirSourceLines() throws {
    let markdown = "\u{FEFF}# One\r\n\r\nText\rSetext\n---\n\nIntro\n| a | b |\n|---|---|\n| c | d |\n\n## Two\n"
    let doc = MarkdownRenderer.render(markdown)
    #expect(doc.source == markdown)
    let headings = doc.blocks.filter { $0.kind == .heading }
    #expect(headings.map(\.level) == [1, 2, 2])
    #expect(headings.map(\.sourceLines) == [0..<1, 2..<3, 11..<12])
    let table = try #require(doc.blocks.first { $0.parent != nil }?.parent)
    // Not from "Intro": cmark counts the paragraph above the header as the table's start.
    #expect(MarkdownRenderer.lines(table.sourceLines, of: markdown) == "| a | b |\n|---|---|\n| c | d |")
    #expect(MarkdownRenderer.lines(0..<3, of: markdown) == "# One\r\n\r\nText")
    #expect(MarkdownRenderer.lines(11..<Int.max, of: markdown) == "## Two")
}

@Test func htmlRendersExtensionsAndDropsRawHTML() {
    let html = MarkdownRenderer.html("| a |\n|---|\n| ~~b~~ |\n\n<script>x</script>\n")
    #expect(html.contains("<table>") && html.contains("<del>b</del>"))
    #expect(!html.contains("<script>"))
}

@Test func tableTSVEscapesTabs() throws {
    let doc = MarkdownRenderer.render("| a | b |\n|---|---|\n| x\ty | z<br>w |\n")
    let table = try #require(doc.blocks.first?.parent)
    #expect(table.copyText == "a\tb\nx y\tz w")
}

@Test func nestedList() throws {
    let doc = MarkdownRenderer.render("- one\n  - two\n    - three\n- [x] done\n\n1. first\n2. second")
    let s = doc.text
    let items = doc.blocks
    #expect(items.allSatisfy { $0.kind == .listItem })
    #expect(items.map(\.copyText) == ["one", "two", "three", "done", "first", "second"])
    #expect(substring(s, items[1].range) == "◦\ttwo\n")
    #expect(substring(s, items[3].range) == "☑\tdone\n")
    #expect(substring(s, items[5].range) == "2.\tsecond\n")
    let indents = try items.prefix(3).map {
        try #require(s.attribute(.paragraphStyle, at: $0.range.location, effectiveRange: nil) as? NSParagraphStyle).headIndent
    }
    #expect(indents[0] < indents[1] && indents[1] < indents[2])
}

@Test func linksAndImages() throws {
    let base = URL(fileURLWithPath: "/tmp/docs/readme.md")
    let doc = MarkdownRenderer.render("See [guide](sub/guide.md), [abs](https://example.com) and ![a cat](cat.png).", baseURL: base)
    let s = doc.text
    #expect(s.string == "See guide, abs and a cat.\n")
    let ns = s.string as NSString
    #expect(s.attribute(.link, at: ns.range(of: "guide").location, effectiveRange: nil) as? URL == URL(fileURLWithPath: "/tmp/docs/sub/guide.md"))
    #expect(s.attribute(.link, at: ns.range(of: "abs").location, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
    #expect(s.attribute(.link, at: ns.range(of: "a cat").location, effectiveRange: nil) as? URL == URL(fileURLWithPath: "/tmp/docs/cat.png"))
}

@Test func hardBreakQuoteAndRule() throws {
    let doc = MarkdownRenderer.render("> line one  \n> line two\n\n---\n\n<div>hi</div>\n")
    let s = doc.text
    let b = doc.blocks
    try #require(b.count == 2)
    #expect(b[0].copyText == "line one\nline two")
    #expect(b[1].kind == .codeBlock && b[1].copyText == "<div>hi</div>")
    let quoteColor = s.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
    #expect(quoteColor == .secondaryLabelColor)
}

/// Node kinds with hand-written handling: image alt text, strikethrough, list start numbers, a header-only table.
@Test func imageAltStrikeListStartAndHeaderOnlyTable() throws {
    let doc = MarkdownRenderer.render("![a `c` ~~s~~ *e*](x.png) ~~gone~~\n\n3. three\n4. four\n\n| h |\n|---|\n")
    let s = doc.text
    #expect(s.string == "a `c` ~s~ e gone\n3.\tthree\n4.\tfour\nh\n")
    let ns = s.string as NSString
    #expect(s.attribute(.strikethroughStyle, at: ns.range(of: "gone").location, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue)
    #expect(s.attribute(.strikethroughStyle, at: ns.range(of: "~s~").location, effectiveRange: nil) == nil)
    let b = doc.blocks
    #expect(b.map(\.kind) == [.paragraph, .listItem, .listItem, .tableCell])
    #expect(b.last?.parent?.copyText == "h")
}

@Test func emptyQuoteKeepsNextSpacing() throws {
    let s = MarkdownRenderer.render("first\n\n>\n\npara\n\n> > \n> inner\n").text
    func before(_ sub: String) throws -> CGFloat {
        let at = (s.string as NSString).range(of: sub).location
        return try #require(s.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle).paragraphSpacingBefore
    }
    #expect(try before("para") == 12)
    #expect(try before("inner") == 0)  // still the top of its quote
}

/// Swift Testing runs this on a 512 KB concurrency thread, like `MarkdownView.load`: no stack overflow, text kept.
@Test func deepNestingRendersFlat() {
    for doc in [String(repeating: ">", count: 4000) + " x", String(repeating: "*", count: 6000) + "x" + String(repeating: "*", count: 6000),
                String(repeating: "- ", count: 3000) + "x", "![" + String(repeating: "*", count: 6000) + "x" + String(repeating: "*", count: 6000) + "](u)",
                String(repeating: "> - ", count: 1000) + "*x*\n\n| t |\n|---|\n| c |\n"] {
        let s = MarkdownRenderer.render(doc).text.string
        #expect(s.hasSuffix("x\n") || s.hasSuffix("x\nt\nc\n"))
    }
}

/// A font released at the end of one render made NSFont return nil to a concurrent one, a crash in `NSDictionary(dictionary:)`.
@Test func fontsOutliveRenders() {
    weak var mono: NSFont?, italic: NSFont?
    autoreleasepool {
        let s = MarkdownRenderer.render("`zq` *zq*").text
        mono = s.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        italic = s.attribute(.font, at: 3, effectiveRange: nil) as? NSFont
    }
    #expect(mono != nil && italic != nil)
}

/// The view binary-searches the blocks, so they must be sorted and disjoint.
@Test func blocksAreSortedAndDisjoint() {
    let doc = MarkdownRenderer.render(sampleSection)
    var end = 0
    for info in doc.blocks {
        #expect(info.range.location >= end)
        #expect(substring(doc.text, info.range).hasSuffix("\n"))
        if let table = info.parent {
            #expect(NSIntersectionRange(table.range, info.range) == info.range)
        }
        end = NSMaxRange(info.range)
    }
    #expect(doc.blocks.count > 10)
}

/// Block metadata is not in the attributes, so blocks with the same style share one run.
@Test func blocksShareAttributeRuns() {
    let s = MarkdownRenderer.render("one\n\ntwo").text
    var range = NSRange()
    _ = s.attributes(at: 0, effectiveRange: &range)
    #expect(range == NSRange(location: 0, length: s.length))
}

/// Characters the system font lacks get their fallback font from the renderer, one object per face.
@Test func fallbackFontsAreResolvedAndShared() throws {
    let s = MarkdownRenderer.render("Hi 😀 there\n\n**Bold 😀** and 中文字 ⚠️ soft\u{AD}hyphen").text
    let ns = s.string as NSString
    func font(_ sub: String, after: String? = nil) -> NSFont {
        let from = after.map { NSMaxRange(ns.range(of: $0)) } ?? 0
        let at = ns.range(of: sub, options: .literal, range: NSRange(location: from, length: ns.length - from)).location
        return s.attribute(.font, at: at, effectiveRange: nil) as! NSFont
    }
    let body = font("Hi"), emoji = font("😀")
    #expect(emoji.fontName != body.fontName)
    #expect(font("😀", after: "Bold") === emoji)
    #expect(font(" there") === body)
    var cjk = NSRange()
    _ = s.attribute(.font, at: ns.range(of: "中").location, effectiveRange: &cjk)
    #expect(cjk == ns.range(of: "中文字"))
    #expect(font("⚠") === emoji && font("\u{FE0F}") === emoji)
    #expect(font("\u{AD}") === body)
    // Nothing is left for TextKit to substitute.
    let fixed = NSMutableAttributedString(attributedString: s)
    fixed.fixAttributes(in: NSRange(location: 0, length: fixed.length))
    #expect(fixed.isEqual(to: s))
}

/// Parsing in pieces, cut wherever a piece size lands, gives the same output as parsing whole.
@Test func piecesRenderLikeWholeDocument() {
    func dump(_ doc: RenderedDocument) -> [String] {
        var out = [doc.text.string]
        doc.text.enumerateAttributes(in: NSRange(location: 0, length: doc.text.length)) { a, r, _ in
            let f = a[.font] as! NSFont, p = a[.paragraphStyle] as! NSParagraphStyle
            out.append("\(r) \(f.fontName) \(f.pointSize) \(p.paragraphSpacingBefore) \(p.headIndent) \(p.firstLineHeadIndent) "
                + "\(p.textBlocks.count) \(a[.link] ?? "-") \(a[.strikethroughStyle] ?? "-")")
        }
        out += doc.blocks.map { "\($0.kind) \($0.range) \($0.copyText) \($0.parent?.copyText ?? "-") \($0.level) \($0.sourceLines)" }
        out += doc.blocks.filter { $0.parent != nil && $0.parent?.range.location == $0.range.location }.map { "\($0.parent!.sourceLines)" }
        return out
    }
    let docs = [
        sampleSection + sampleSection,
        "1. one\n\n7. two\n\n   more\n\n- a\n  lazy\nlazy\n\n    code\n\n    more code\n\nSetext\n===\n\nAlso\n---\n",
        "```\nfenced\n\nnot a heading\n# x\n```\n\n- item\n  ```\n  unclosed\n\n```\ntop fence\n\nstill fence\n```\n",
        "<pre>\nhtml\n\nstill html\n</pre>\n\n<!--\n\ncomment\n-->\n\n> quote\nlazy\n\n> next quote\n\npara\n| a | b |\n|---|---|\n| c | d |\n\nafter\n",
        "crlf\r\n\r\npara\r\r# cr heading\r\n\u{FEFF}bom line\n\n- [x] task\n\n  - nested\n\n**bold\nspan**\n",
        "[ref]\n\nx\n\n[ref]: https://example.com\n",
    ]
    for doc in docs {
        let whole = dump(MarkdownRenderer.render(doc))
        for size in 1...64 {
            #expect(dump(MarkdownRenderer.render(doc, baseURL: nil, pieceSize: size)) == whole, "piece size \(size)")
        }
    }
    // More blocks than one piece takes from a document that is parsed whole.
    let long = String(repeating: sampleSection + "\n\n", count: 400)
    #expect(dump(MarkdownRenderer.render(long + "[ref]: https://example.com\n")) == dump(MarkdownRenderer.render(long, baseURL: nil, pieceSize: .max)))
}

private let sampleSection = """
# Section heading

A paragraph with *emphasis*, **strong**, ~~strike~~, `inline code` and a [link](https://example.com).
It continues on a second source line.

## Code

```swift
func hello() {
    print("Hello, world")
}
```

> A quoted paragraph
> spanning two lines.

| Column A | Column B | Column C |
|:---------|:--------:|---------:|
| one      | two      | three    |
| four     | **five** | `six`    |

- item one
- item two
  - nested item
  1. ordered nested
- [ ] task open
- [x] task done

---

"""

@Test func rendersOneMegabyte() {
    var doc = ""
    var i = 0
    while doc.utf8.count < 1_000_000 {
        doc += sampleSection.replacingOccurrences(of: "Section heading", with: "Section \(i)")
        i += 1
    }
    #expect(MarkdownRenderer.render(doc).text.length > 500_000)
}
