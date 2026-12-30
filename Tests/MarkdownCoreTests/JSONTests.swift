import AppKit
import Foundation
import Testing
@testable import MarkdownCore

private func text(_ json: String) -> String { JSONRenderer.render(json).text.string }

@Test func jsonIsIndentedAndKeptAsWritten() {
    #expect(text(#"{"b":1.10,"a":[true,null,{}],"e":[ ],"u":"\u00e9 \"x\", {y: 1}\\"}"#) == #"""
    {
      "b": 1.10,
      "a": [
        true,
        null,
        {}
      ],
      "e": [],
      "u": "\u00e9 \"x\", {y: 1}\\"
    }
    """#)
    #expect(text("\u{FEFF}{\r\n\t\"a\" : 1\r\n}\n") == "{\n  \"a\": 1\n}")
    #expect(text("") == "")
}

@Test func jsonOutsideTheGrammarLosesNothing() {
    #expect(text("{\"a\":1}\n{\"a\":2}") == "{\n  \"a\": 1\n}\n{\n  \"a\": 2\n}")  // JSON Lines
    #expect(text("[1 2]") == "[\n  1\n  2\n]")
    #expect(text(#"{"a":"cut o"#) == "{\n  \"a\": \"cut o")
    #expect(text(#"["a\"#) == "[\n  \"a\\")
    #expect(text("]]1") == "\n]\n]\n1")
    let commented = "{\n// why  so\n\"a\": 1 }"
    #expect(text(commented) == commented)
    #expect(text(String(repeating: "[", count: 100_000)).utf8.count < 20_000_000)
}

@Test func jsonColoursKeysAndStringsPastNonASCII() throws {
    let doc = JSONRenderer.render(#"{"é😀漢" : "ü😀","k":"v","n":7}"#).text
    func colour(_ s: String) throws -> NSColor? {
        let range = (doc.string as NSString).range(of: s)
        var run = NSRange()
        let colour = doc.attribute(.foregroundColor, at: range.location, longestEffectiveRange: &run,
                                   in: NSRange(location: 0, length: doc.length)) as? NSColor
        if s.hasPrefix("\"") { #expect(run == range) }
        return colour
    }
    #expect(try colour("\"é😀漢\"") == .jsonKey)
    #expect(try colour("\"ü😀\"") == .jsonString)
    #expect(try colour("\"k\"") == .jsonKey)
    #expect(try colour("\"v\"") == .jsonString)
    #expect(try colour("7") == .labelColor)
}

private let nested = #"{"users":[{"name":"A \"b\"","tags":["x","y"]},{"name":"é😀","a-b":{"n":1.50}}],"ok":true}"#

@Test func jsonFoldsToLevel() {
    #expect(JSONRenderer.render(nested, foldLevel: 1).text.string == "{\n  \"users\": […],\n  \"ok\": true\n}")
    #expect(JSONRenderer.render(nested, foldLevel: 2).text.string
        == "{\n  \"users\": [\n    {…},\n    {…}\n  ],\n  \"ok\": true\n}")
    // The cut-off containers stay open; the complete one before the cut folds.
    #expect(JSONRenderer.render(#"{"a":[1],"b":[[2"#, foldLevel: 1).text.string
        == "{\n  \"a\": […],\n  \"b\": [\n    [\n      2")
    _ = JSONRenderer.render(String(repeating: "[", count: 100_000), foldLevel: 1)  // not quadratic
}

@MainActor
struct JSONViewTests {
    let view = MarkdownView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
    let full = JSONRenderer.render(nested).text.string

    private func at(_ s: String) -> Int { (view.textView.string as NSString).range(of: s).location }
    private func path(_ s: String) -> String? { view.jsonEntry(at: at(s))?.path }

    @Test func pathsAndValues() {
        view.display(JSONRenderer.render(nested))
        #expect(path("\"users\"") == "users")
        #expect(path("\"y\"") == "users[0].tags[1]")
        #expect(path("\"x\"") == "users[0].tags[0]")
        #expect(path("1.50") == #"users[1]["a-b"].n"#)
        #expect(path("true") == "ok")
        #expect(path("{") == "")
        #expect(view.jsonEntry(at: view.textView.string.utf16.count - 1) == nil)  // the closing bracket

        #expect(view.jsonValue(at: at("\"name\"")) == "A \"b\"")
        #expect(view.jsonValue(at: at("é")) == "é😀")
        #expect(view.jsonValue(at: at("1.50")) == "1.50")
        #expect(view.jsonValue(at: at("\"tags\"")) == "[\n  \"x\",\n  \"y\"\n]")
        #expect(view.jsonValue(at: 0) == full)
    }

    @Test func lineButtonsCopyValueAndPathAndFitTheRow() throws {
        view.pasteboard = NSPasteboard(name: .init("io.github.jkrenge.downlight.json-tests"))
        // Narrow, so the margin is at its minimum.
        view.frame.size.width = 400
        view.display(JSONRenderer.render(nested))
        view.show(try #require(view.jsonHit(at: at("\"tags\""))))
        let (copy, path, fold) = (view.blockButton, view.pathButton, view.foldButton)
        #expect([copy, path, fold].allSatisfy { !$0.isHidden && $0.frame.height == 18 && $0.frame.minY == copy.frame.minY })
        #expect([copy, path, fold].map(\.toolTip) == ["Copy value", "Copy path", "Fold"])
        #expect(path.frame.minX > copy.frame.maxX && path.frame.maxX <= view.textView.bounds.maxX)
        path.performClick(nil)
        #expect(view.pasteboard.string(forType: .string) == "users[0].tags")
        copy.performClick(nil)
        #expect(view.pasteboard.string(forType: .string) == "[\n  \"x\",\n  \"y\"\n]")

        view.show(try #require(view.jsonHit(at: 0)))
        #expect(path.isHidden && !copy.isHidden)  // the document itself has no path
    }

    @Test func foldingRoundTripsAndKeepsPathsAndValues() {
        view.display(JSONRenderer.render(nested))
        view.toggleFold(at: at("\"tags\""))
        view.toggleFold(at: at("\"users\""))
        #expect(view.textView.string == "{\n  \"users\": […],\n  \"ok\": true\n}")
        #expect(path("true") == "ok")
        #expect(view.jsonValue(at: 0) == full)  // through a fold in a fold
        view.toggleFold(at: at("\"users\""))
        #expect(view.textView.string.contains("\"tags\": […]"))
        view.toggleFold(at: at("\"tags\""))
        #expect(view.textView.string == full)
        view.toggleFold(at: at("true"))  // nothing to fold
        #expect(view.textView.string == full)
    }

    @Test func unfoldsOneLevelAfterFoldingToLevel() {
        view.display(JSONRenderer.render(nested, foldLevel: 1))
        #expect(view.jsonValue(at: 0) == full)
        view.toggleFold(at: at("\"users\""))
        #expect(view.textView.string == JSONRenderer.render(nested, foldLevel: 2).text.string)
        view.toggleFold(at: (view.textView.string as NSString).range(of: "{…}", options: .backwards).location)
        #expect(path("\"a-b\"") == #"users[1]["a-b"]"#)
        #expect(view.jsonValue(at: at("\"a-b\"")) == "{\n  \"n\": 1.50\n}")
    }
}
