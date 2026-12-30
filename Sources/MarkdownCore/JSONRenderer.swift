import AppKit

/// Indents and colours JSON in one pass over its bytes. No value is decoded, so key order, number precision and
/// escapes stay as written, and cut-off or slightly broken JSON still shows: only whitespace outside strings changes.
public enum JSONRenderer {
    private enum Kind: Int { case plain, key, string, fold }
    /// Text that isn't plain, in UTF-16 units.
    private struct Run { var start: Int, end: Int, kind: Kind }
    /// `folds` has one for each fold run, in order: kept apart, so an array of runs holds no references to count.
    private typealias Formatted = (text: NSString, runs: [Run], folds: [JSONFold])

    /// Kept for the life of the process, like the Markdown renderer's fonts. Never mutated.
    private nonisolated(unsafe) static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    /// Deeper levels get no further indent, or a few KB of `[` would grow quadratically.
    private static let maxIndent = 64

    /// Thread-safe; call off the main thread. Text that has anything but JSON tokens, such as comments, is shown as it is.
    /// Objects and arrays inside `foldLevel` or more others are folded.
    public static func render(_ json: String, foldLevel: Int = .max) -> RenderedDocument {
        var json = json
        let formatted = json.withUTF8 { format($0, 0..<$0.count, depth: 0, foldLevel: foldLevel) }
        var document = RenderedDocument(text: attributed(formatted ?? (json as NSString, [], [])), blocks: [], source: json)
        document.isJSON = formatted != nil
        return document
    }

    /// What a fold hides, for a container inside `depth` others. Containers in it that were never shown stay folded.
    static func unfold(_ fold: JSONFold, source: String, depth: Int) -> NSAttributedString {
        switch fold.contents {
        case .text(let text): return text
        case .source(let range):
            var source = source
            return attributed(source.withUTF8 { format($0, range, depth: depth + 1, foldLevel: depth + 1) } ?? ("", [], []))
        }
    }

    static func placeholder(_ fold: JSONFold) -> NSAttributedString { attributed(("…", [Run(start: 0, end: 1, kind: .fold)], [fold])) }

    /// `text` as JSON source, with what its folds hide.
    static func expanded(_ text: NSAttributedString, source: String) -> String {
        var out = ""
        text.enumerateAttribute(.jsonFold, in: NSRange(location: 0, length: text.length)) { fold, range, _ in
            switch (fold as? JSONFold)?.contents {
            case nil: out += (text.string as NSString).substring(with: range)
            case .text(let text): out += expanded(text, source: source)
            case .source(let range):
                var source = source
                out += source.withUTF8 { String(decoding: UnsafeBufferPointer(rebasing: $0[range]), as: UTF8.self) }
            }
        }
        return out
    }

    private static func attributed(_ formatted: Formatted) -> NSAttributedString {
        let (text, runs, folds) = formatted
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        let attributes = [NSColor.labelColor, .jsonKey, .jsonString, .secondaryLabelColor].map {
            uniqued([NSAttributedString.Key.font: font, .foregroundColor: $0, .paragraphStyle: paragraph] as NSDictionary)
        }
        let out = NSMutableAttributedString(string: text as String)
        out.beginEditing()
        // Everything is plain first, so only half as many runs are left to set.
        CFAttributedStringSetAttributes(out, CFRange(location: 0, length: out.length), attributes[Kind.plain.rawValue], true)
        var fold = 0
        for run in runs {
            var attributes = attributes[run.kind.rawValue]
            if run.kind == .fold {
                let d = attributes.mutableCopy() as! NSMutableDictionary
                d[NSAttributedString.Key.jsonFold.rawValue as NSString] = folds[fold]
                attributes = d
                fold += 1
            }
            CFAttributedStringSetAttributes(out, CFRange(location: run.start, length: run.end - run.start), attributes, true)
        }
        out.endEditing()
        return out
    }

    /// Formats `range` of `u`: a whole file at depth 0, else a container's contents with the line breaks inside its brackets.
    private static func format(
        _ u: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, depth: Int, foldLevel: Int
    ) -> Formatted? {
        let n = range.upperBound
        let isContents = depth > 0
        var out: [UInt8] = []
        out.reserveCapacity(foldLevel == .max ? range.count * 2 : 4096)
        var runs: [Run] = [], folds: [JSONFold] = []
        var surplus = 0  // UTF-8 bytes minus UTF-16 units in `out`
        var depth = depth, foldLevel = foldLevel
        var afterValue = false  // the next value needs a line of its own: JSON Lines, or a missing comma
        var lastString: Int?  // run of the string just written; a colon after it makes it a key

        func newline() {
            out.append(0x0A)
            for _ in 0..<min(depth, maxIndent) { out.append(0x20); out.append(0x20) }
        }
        func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 }

        if isContents { newline() }
        var i = range.lowerBound == 0 && u.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : range.lowerBound
        while i < n {
            let c = u[i]
            if isSpace(c) { i += 1; continue }
            let keyRun = lastString
            lastString = nil
            switch c {
            case UInt8(ascii: "\""):
                if afterValue { newline() }
                let start = i
                let runStart = out.count - surplus
                i += 1
                while i < n, u[i] != UInt8(ascii: "\"") {
                    if u[i] == UInt8(ascii: "\\"), i + 1 < n, u[i + 1] < 0x80 {
                        i += 1
                    } else if u[i] >= 0x80 {
                        // 2 and 3 byte sequences are one unit, 4 byte ones two.
                        if u[i] & 0xC0 == 0x80 { surplus += 1 } else if u[i] >= 0xF0 { surplus -= 1 }
                    }
                    i += 1
                }
                i = min(i + 1, n)  // unterminated: the preview's cut
                out.append(contentsOf: u[start..<i])
                lastString = runs.count
                runs.append(Run(start: runStart, end: out.count - surplus, kind: .string))
                afterValue = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                if afterValue { newline() }
                let start = i
                out.append(c)
                i += 1
                while i < n, isSpace(u[i]) { i += 1 }
                afterValue = i < n && u[i] == c + 2  // empty: the closing bracket is two after the opening one in ASCII
                if afterValue {
                    out.append(u[i])
                    i += 1
                } else if depth >= foldLevel, let end = jsonClosingBracket(u, from: start) {
                    runs.append(Run(start: out.count - surplus, end: out.count - surplus + 1, kind: .fold))
                    folds.append(JSONFold(.source(start + 1..<end)))
                    out.append(contentsOf: "…".utf8)
                    surplus += 2
                    out.append(u[end])
                    i = end + 1
                    afterValue = true
                } else {
                    // Cut off: so are all containers around it, and looking for each one's end would be quadratic.
                    if depth >= foldLevel { foldLevel = .max }
                    depth += 1
                    newline()
                }
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth = max(0, depth - 1)
                newline()
                out.append(c)
                i += 1
                afterValue = true
            case UInt8(ascii: ","):
                out.append(c)
                newline()
                i += 1
                afterValue = false
            case UInt8(ascii: ":"):
                if let keyRun { runs[keyRun].kind = .key }
                out.append(c)
                out.append(0x20)
                i += 1
                afterValue = false
            default:
                let start = i
                while i < n, isScalar(u[i]) { i += 1 }
                guard i > start else { return nil }
                if afterValue { newline() }
                out.append(contentsOf: u[start..<i])
                afterValue = true
            }
        }
        if isContents { depth -= 1; newline() }
        return (nativeString(out), runs, folds)
    }

    /// Characters of numbers, true, false and null.
    private static func isScalar(_ c: UInt8) -> Bool {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."): true
        default: false
        }
    }
}
