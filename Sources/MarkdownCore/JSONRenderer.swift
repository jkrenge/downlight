import AppKit

/// Indents and colours JSON in one pass over its bytes. No value is decoded, so key order, number precision and
/// escapes stay as written, and cut-off or slightly broken JSON still shows: only whitespace outside strings changes.
public enum JSONRenderer {
    private enum Kind: Int { case plain, key, string, fold }
    /// `start` is in UTF-16 units; a run ends where the next one starts.
    private typealias Run = (start: Int, kind: Kind, fold: JSONFold?)

    /// Kept for the life of the process, like the Markdown renderer's fonts. Never mutated.
    private nonisolated(unsafe) static let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    /// Deeper levels get no further indent, or a few KB of `[` would grow quadratically.
    private static let maxIndent = 64

    /// Thread-safe; call off the main thread. Text that has anything but JSON tokens, such as comments, is shown as it is.
    /// Objects and arrays inside `foldLevel` or more others are folded.
    public static func render(_ json: String, foldLevel: Int = .max) -> RenderedDocument {
        var json = json
        let formatted = json.withUTF8 { format($0, 0..<$0.count, depth: 0, foldLevel: foldLevel) }
        var document = RenderedDocument(text: attributed(formatted ?? (json, [(0, .plain, nil)])), blocks: [], source: json)
        document.isJSON = formatted != nil
        return document
    }

    /// What a fold hides, for a container inside `depth` others. Containers in it that were never shown stay folded.
    static func unfold(_ fold: JSONFold, source: String, depth: Int) -> NSAttributedString {
        switch fold.contents {
        case .text(let text): return text
        case .source(let range):
            var source = source
            return attributed(source.withUTF8 { format($0, range, depth: depth + 1, foldLevel: depth + 1) } ?? ("", []))
        }
    }

    static func placeholder(_ fold: JSONFold) -> NSAttributedString { attributed(("…", [(0, .fold, fold)])) }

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

    private static func attributed(_ formatted: (String, [Run])) -> NSAttributedString {
        let (text, runs) = formatted
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        // Read back from an attributed string: AppKit's own uniqued dictionaries, which it need not hash again for each run.
        let attributes = [NSColor.labelColor, .jsonKey, .jsonString, .secondaryLabelColor].map {
            let sample = NSAttributedString(string: " ", attributes: [
                .font: font, .foregroundColor: $0, .paragraphStyle: paragraph,
            ])
            return CFAttributedStringGetAttributes(sample, 0, nil) as NSDictionary
        }
        let out = NSMutableAttributedString(string: text)
        out.beginEditing()
        for (i, run) in runs.enumerated() {
            let end = i + 1 < runs.count ? runs[i + 1].start : out.length
            var attributes = attributes[run.kind.rawValue]
            if let fold = run.fold {
                let d = attributes.mutableCopy() as! NSMutableDictionary
                d[NSAttributedString.Key.jsonFold.rawValue as NSString] = fold
                attributes = d
            }
            CFAttributedStringSetAttributes(out, CFRange(location: run.start, length: end - run.start), attributes, true)
        }
        out.endEditing()
        return out
    }

    /// Formats `range` of `u`: a whole file at depth 0, else a container's contents with the line breaks inside its brackets.
    private static func format(
        _ u: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, depth: Int, foldLevel: Int
    ) -> (String, [Run])? {
        let n = range.upperBound
        let isContents = depth > 0
        var out: [UInt8] = []
        out.reserveCapacity(foldLevel == .max ? range.count * 2 : 4096)
        var runs: [Run] = [(0, .plain, nil)]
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
                runs.append((out.count - surplus, .string, nil))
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
                lastString = runs.count - 1
                runs.append((out.count - surplus, .plain, nil))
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
                    runs.append((out.count - surplus, .fold, JSONFold(.source(start + 1..<end))))
                    out.append(contentsOf: "…".utf8)
                    surplus += 2
                    runs.append((out.count - surplus, .plain, nil))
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
        return (String(decoding: out, as: UTF8.self), runs)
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
