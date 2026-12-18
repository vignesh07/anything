# Anything

A Mac file viewer that opens anything, instantly, without trusting it.

Every file is parsed in a separate process that has **no network access and no
access to your disk**. The app you see only ever draws what that process sends
back: plain strings, raw bytes, raw pixels. A malicious file can at worst crash
the renderer, and the app tells you so and carries on.

## What it does today

| File                                   | View                                              |
| -------------------------------------- | ------------------------------------------------- |
| PNG, JPEG, HEIC, AVIF, WebP, TIFF, RAW, PSD, GIF, BMP, EXR… | Zoomable image, decoded at screen resolution first |
| PDF                                    | Continuous pages, sharp at any zoom, with text selection, copy and search |
| Markdown                               | Rendered as native text; images are never fetched |
| HTML, SVG                              | Rendered with JavaScript off and all network loads blocked |
| CSV, TSV                               | Spreadsheet grid at any size, with cell selection, copy and search |
| Excel (.xlsx)                          | Every sheet as a grid, showing stored values with dates and percentages formatted |
| Word (.docx)                           | Headings, paragraphs, lists, tables, links and pictures in a clean reading layout |
| PowerPoint (.pptx)                     | Each slide's title, text and pictures, in slide order |
| Pages, Numbers, Keynote                | The preview the file itself carries (PDF or image), when it has one |
| MP4, MOV, M4A, MP3, WAV, AIFF, FLAC, CAF | Played inside the sandbox: the renderer decodes and sends finished frames |
| JSON                                   | Collapsible tree with typed colours; huge arrays load a page at a time |
| Fonts (TTF, OTF, TTC, WOFF)            | A specimen sheet: name, alphabet, numerals and sample text |
| Folders                                | A browser: folder tree on the left, the selected file on the right |
| Property lists (binary and XML)        | The same collapsible tree as JSON |
| ZIP, tar and ZIP containers (jar, apk, epub, ipa…) | Contents listing, nothing extracted |
| Text, code, logs, JSON, CSV…           | Syntax highlighting for ~50 languages, line numbers, selection, copy, find |
| Everything else                        | Identified by content, shown as hex               |

Files open as tabs of one window (File ▸ Open Files in Tabs turns that off).
Any file can be switched to Text or Hex (⌘2, ⌘3). UTF-16 text and classic Mac
line endings are converted for reading; Hex always shows the file's real bytes. Light and dark follow the
system or can be pinned from View ▸ Appearance.

## Speed

Files are memory-mapped and never loaded. A text file is cut into segments that
are indexed on every core at once with NEON; only one checkpoint per 1,024 rows
is kept, so the index for 33 million lines is about half a megabyte. Search
compares two rare bytes of the needle across 16 positions at a time and fans
out across cores when a match is not nearby.

Measured on an Apple M5 (4 performance + 6 efficiency cores), files already in the
page cache, best of three. Reproduce with `swift run -c release AnythingBench <file> [needle]`;
`ANYTHING_THREADS=1` gives the one-core figure.

**4.29 GB log, 33.5 million lines**

| Task | Anything, one core | Anything, all cores | Reference (one thread) |
| --- | --- | --- | --- |
| Index every line | 185 ms (23 GB/s) | 36 ms (120 GB/s) | `wc -l`: 2,967 ms (1.45 GB/s) |
| Case-insensitive search, rare needle | 202 ms (21 GB/s) | 50 ms (86 GB/s) | ripgrep 14 `-i -F`: 918 ms (4.7 GB/s) |
| Case-insensitive search, worst-case needle | 495 ms (8.7 GB/s) | 91 ms (47 GB/s) | ripgrep 14 `-i -F`: 926 ms (4.6 GB/s); `grep -F`: 11,115 ms |

**Structured files: time until the view can be shown**

| File | Anything | Reference |
| --- | --- | --- |
| 60 MB JSON, 4.8 million values | 103 ms to a browsable tree | `jq length`: 799 ms; Python `json.load`: 587 ms |
| 330 MB CSV, 2.4 million records | 194 ms until every row is addressable | Python `csv.reader`: 2,073 ms |

**Whole app**

| Measure | Anything | Reference |
| --- | --- | --- |
| Memory with a 0.52 GB log open | 57 MB (app and renderer together) | TextEdit: 529 MB |
| Launch to first content, app not running | 350–500 ms for PDF, image, JSON, Excel and source files; 420–730 ms for the 4.29 GB log | not measured for other apps |

Read these with care. Everything was cached, so this measures memory speed, not
disk; a cold file is limited by the SSD. The ripgrep here is an Intel build
running under Rosetta, so a native build would be faster than shown, and
ripgrep does far more than literal search. No other large-file viewer (Sublime
Text, Hex Fiend, klogg, lnav) was measured. The techniques are known ones
(vectorised newline masks, Muła's two-byte filter, rare-byte selection) applied
to one file in parallel; nothing here is claimed as a new algorithm.

## How the sandbox works

```
 Anything.app  (UI)                      AnythingRenderer.xpc
 sandboxed, read-only access to    fd    sandboxed, no entitlements at all:
 files you explicitly open       ─────▶  no network, no files, no writes
 never parses file contents      ◀─────  mmap + ImageIO + CoreGraphics + parsers
                                 pixels,
                                 strings
```

The package enforces this: the app target does not link `RenderKit`, the
library that contains every parser. **Anything ▸ Verify Sandbox…** tests the
restrictions live in both processes.

HTML and SVG are the one exception to "the renderer parses everything": they are
parsed by WebKit's own sandboxed web-content process. WebKit refuses to run in
an app that cannot make outgoing connections, so the app process has that one
network entitlement; the renderer has none. A page is held inert by three
independent locks: JavaScript is disabled, a content rule blocks every resource
load, and every navigation after the first is refused.
`scripts/test-html-isolation.sh` opens a hostile page against a logging server
and fails if a single request arrives.

Because that is a weaker guarantee than the strict sandbox, it is opt-in. An
HTML or SVG file opens to a prompt (Render Once, or Always Render), and until
you choose, nothing from the file reaches the web engine. View ▸ Render HTML and
SVG switches between Ask Each Time, Always Allow and Never. The status bar always
names the sandbox handling the file on screen: "Sandboxed" or "Web sandbox".

## Build

Requires Xcode 15+ on Apple Silicon.

```sh
./scripts/build-app.sh          # produces build/Anything.app
open build/Anything.app
swift test                      # parser and renderer tests
build/Anything.app/Contents/MacOS/Anything --selftest   # end-to-end, inside the real sandboxes
build/Anything.app/Contents/MacOS/Anything --uitest     # drives the real views with synthetic clicks, drags and keys
./scripts/test-html-isolation.sh   # hostile HTML must make zero network requests
```

## Not yet

Video formats macOS cannot decode (MKV, WebM, AVI), page-accurate Office layout, charts and formulas in
spreadsheets, old binary Office formats (.doc, .xls, .ppt), compressed tar
listings, regex search, auto-update.

## License

MIT. See [LICENSE](LICENSE).
