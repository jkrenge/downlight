<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Downlight app icon: the M↓ Markdown mark on a purple key">
</p>

<h1 align="center">Downlight</h1>

<p align="center">A fast, native Markdown and JSON viewer for macOS, with Quick Look previews, hover-to-copy and simple editing.</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/window-dark.png">
    <img src="docs/window-light.png" width="860" alt="A Downlight window showing a Markdown document with a heading, a table, a code block and a task list. The pointer is over a table cell, which shows a copy button, and a second button beside the table copies the whole table.">
  </picture>
</p>

## Install

With [Homebrew](https://brew.sh):

```bash
brew install --cask jkrenge/tap/downlight
```

Or download the zip from the [latest release](https://github.com/jkrenge/downlight/releases/latest) and move Downlight to your Applications folder. It needs macOS 14 or later and runs on Apple silicon and Intel.

Open Downlight once after installing: macOS turns on its Quick Look previews only then. That first time it also asks which files it should open by default: Markdown, JSON or `.txt`. To change this later, choose Downlight › Set as Default Viewer….

To update or remove it:

```bash
brew upgrade --cask downlight
brew uninstall --cask downlight
```

## Features

- **Opens `.md`, `.txt` and `.json` files in their own window.** Text files are read as Markdown. Double-click a file, drag it onto the Dock icon, or use File › Open (⌘O).
- **Previews in Finder.** Select a Markdown or JSON file and press Space to see it typeset with Quick Look. macOS previews `.txt` files itself.
- **Hover to copy.** Every paragraph, heading, list item and code block shows a copy button when you point at it. In tables you can copy a single cell or the whole table, as tab-separated text that pastes cleanly into a spreadsheet. A heading's second button copies its whole section as Markdown. Right-click a table's or section's button to copy it as plain text, Markdown, HTML or formatted text.
- **JSON, indented and coloured.** Values stay exactly as written, and JSON Lines in a `.json` file work too. Fold an object or array with the arrow beside it, or everything to a level with View › Fold JSON (⌥⌘1–5, ⌥⌘0 to unfold). Point at a line to copy its value or its path, such as `items[0].name`, or right-click it.
- **Simple editing.** Click the pencil (or ⇧⌘E) to edit a file's source, and ⌘S to save. File > New starts a blank page. Source code opens ready to edit.
- **Opens files from links.** `downlight:///Users/me/notes.md` or `downlight://~/notes.md` opens the file in Downlight (percent-encode spaces).
- **GitHub-flavored Markdown.** Tables, task lists and strikethrough, parsed by [cmark-gfm](https://github.com/swiftlang/swift-cmark).
- **Light and dark mode**, and Find (⌘F) in every document.

## Performance

Downlight is written in Swift with AppKit and TextKit, with no web view. Large files parse in pieces, so memory stays low, and Quick Look shows the first 1 MB of very large files.

- A 1 MB file renders in 75 ms; a 10 MB file in 0.5 s, peaking at 375 MB.
- A 10 MB JSON file is formatted in 0.17 s, or folded to its first level in 0.05 s.
- Quick Look previews a 10 MB file in 0.1 s, using 49 MB.

Measured on an Apple silicon Mac.

## Build from source

### Requirements

- macOS 14 or later
- Xcode 26 or later (the app icon is an Icon Composer file)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

### Build

```bash
./build.sh            # Release build into ./build
./build.sh install    # also copies to ~/Applications and registers the app and Quick Look extension
./build.sh release    # notarized zip for a GitHub release and the Homebrew cask (needs the Apple ID in Xcode)
```

## Tests

```bash
swift test
```

## Layout

| Path | What it holds |
|---|---|
| `Sources/MarkdownCore` | Renderers (cmark-gfm and JSON to `NSAttributedString`), the view with hover copy, shared types |
| `App` | The app: windows, menus, open handling, icon |
| `QuickLook` | The Quick Look preview extension |
| `Tests/MarkdownCoreTests` | Renderer and view tests |
| `design` | Icon source artwork |
| `docs` | Images for this README |

## License

[MIT](LICENSE)
