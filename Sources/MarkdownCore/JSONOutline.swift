import AppKit

extension NSAttributedString.Key {
    /// On the "…" that stands for a folded object's or array's contents; its value is a `JSONFold`.
    static let jsonFold = NSAttributedString.Key("JSONFold")
}

/// What a "…" stands for: everything between the brackets.
final class JSONFold: NSObject {
    enum Contents {
        /// Bytes of the source never rendered so far, as folding to a level leaves them.
        case source(Range<Int>)
        /// Rendered text, with the folds that were in it.
        case text(NSAttributedString)
    }
    let contents: Contents
    init(_ contents: Contents) { self.contents = contents }
}

/// The value on one line of rendered JSON. Found by scanning the text when asked for, so rendering builds no tree.
struct JSONEntry {
    /// `users[0].name`; keys that aren't plain identifiers are quoted: `["a-b"]`. Empty at the top level.
    var path: String
    var key: Range<Int>?
    /// UTF-16 range of the value with its quotes or brackets.
    var value: Range<Int>
    /// Number of objects and arrays around it.
    var depth: Int

    /// The entry on the line that `index` is in; nil on a closing bracket's line or if the value is cut off.
    init?(in u: UnsafeBufferPointer<UInt16>, at index: Int) {
        typealias Frame = (isArray: Bool, count: Int, key: Range<Int>?)
        var frames: [Frame] = []
        var found: (value: Int, depth: Int)?  // first value on the current line
        var comma = false
        var i = 0
        scan: while i < u.count {
            let c = u[i]
            switch c {
            case 0x0A:
                if i >= index { break scan }
                found = nil
                // Counted here, so the line's own comma doesn't move its value to the next index.
                if comma, let last = frames.indices.last { frames[last].count += 1; frames[last].key = nil }
                comma = false
                i += 1
            case 0x20: i += 1
            case UInt16(ascii: ","): comma = true; i += 1
            case UInt16(ascii: "}"), UInt16(ascii: "]"): _ = frames.popLast(); i += 1
            case UInt16(ascii: "\""):
                let end = jsonStringEnd(u, from: i)
                if end < u.count, u[end] == UInt16(ascii: ":") {
                    if let last = frames.indices.last { frames[last].key = i..<end }
                    i = end + 1
                } else {
                    if found == nil { found = (i, frames.count) }
                    i = end
                }
            case UInt16(ascii: "{"), UInt16(ascii: "["):
                if found == nil { found = (i, frames.count) }
                frames.append((c == UInt16(ascii: "["), 0, nil))
                i += 1
            default:
                if found == nil { found = (i, frames.count) }
                i += 1
            }
        }
        guard let found, found.depth <= frames.count, let end = Self.valueEnd(u, from: found.value) else { return nil }
        value = found.value..<end
        depth = found.depth
        key = frames.prefix(depth).last?.key
        path = frames.prefix(depth).reduce(into: "") { path, frame in
            if frame.isArray { path += "[\(frame.count)]"; return }
            guard let key = frame.key else { return }
            let quoted = String(decoding: UnsafeBufferPointer(rebasing: u[key]), as: UTF16.self)
            let name = quoted.dropFirst().dropLast()
            let isIdentifier = name.first?.isNumber == false
                && name.utf8.allSatisfy { $0 == 0x5F || $0 == 0x24 || (0x30...0x39).contains($0) || (0x41...0x5A).contains($0 & 0xDF) }
            path += isIdentifier ? (path.isEmpty ? "" : ".") + name : "[\(quoted)]"
        }
    }

    private static func valueEnd(_ u: UnsafeBufferPointer<UInt16>, from start: Int) -> Int? {
        switch u[start] {
        case UInt16(ascii: "\""):
            let end = jsonStringEnd(u, from: start)
            return end > start + 1 && u[end - 1] == UInt16(ascii: "\"") ? end : nil
        case UInt16(ascii: "{"), UInt16(ascii: "["):
            return jsonClosingBracket(u, from: start).map { $0 + 1 }
        default:
            return u[start...].firstIndex { $0 == UInt16(ascii: ",") || $0 == 0x0A } ?? u.count
        }
    }
}

extension UInt16 {
    init(ascii: Unicode.Scalar) { self.init(UInt8(ascii: ascii)) }
}

/// Just past the closing quote of the string that opens at `start`, or the end of `u` if it is cut off.
func jsonStringEnd<Unit: FixedWidthInteger>(_ u: UnsafeBufferPointer<Unit>, from start: Int) -> Int {
    var i = start + 1
    while i < u.count, u[i] != 0x22 { i += u[i] == 0x5C ? 2 : 1 }
    return min(i + 1, u.count)
}

/// The bracket that closes the one at `start`.
func jsonClosingBracket<Unit: FixedWidthInteger>(_ u: UnsafeBufferPointer<Unit>, from start: Int) -> Int? {
    var i = start, depth = 0
    while i < u.count {
        switch u[i] {
        case 0x22: i = jsonStringEnd(u, from: i); continue
        case 0x7B, 0x5B: depth += 1
        case 0x7D, 0x5D:
            depth -= 1
            if depth == 0 { return i }
        default: break
        }
        i += 1
    }
    return nil
}
