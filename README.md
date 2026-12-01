# Downlight

A native Markdown viewer for macOS, written in Swift with AppKit.

- Opens `.md` files in their own window, and previews them in Finder with Quick Look (press Space).
- Hover over any block to copy it: a paragraph, heading, list item, code block, a table cell, or a whole table (as tab-separated text).
- Renders GitHub-flavored Markdown (tables, task lists, strikethrough) with [cmark-gfm](https://github.com/swiftlang/swift-cmark).
- Links open files directly: `downlight:///Users/me/notes.md` or `downlight://~/notes.md` (percent-encode spaces).
- Large files parse in pieces, so memory stays low. Quick Look shows the first 1 MB of very large files.

## Requirements

- macOS 14 or later
- Xcode 26 or later (the app icon is an Icon Composer file)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

## Build

```bash
./build.sh            # Release build into ./build
./build.sh install    # also copies to ~/Applications and registers the app and Quick Look extension
```

On first launch Downlight offers once to become the default viewer for Markdown files. You can change this later from the app menu.

## Tests

```bash
swift test
```

## Layout

| Path | What it holds |
|---|---|
| `Sources/MarkdownCore` | Renderer (cmark-gfm to `NSAttributedString`), the view with hover copy, shared types |
| `App` | The app: windows, menus, open handling, icon |
| `QuickLook` | The Quick Look preview extension |
| `Tests/MarkdownCoreTests` | Renderer and view tests |
| `design` | Icon source artwork |
