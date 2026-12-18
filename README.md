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
| PDF                                    | Continuous pages, re-rendered sharp at any zoom   |
| ZIP and ZIP containers (docx, xlsx, jar, apk, epub, ipa…) | Contents listing, nothing extracted |
| Text, code, logs, JSON, CSV…           | Text view with line numbers, selection, copy, find |
| Everything else                        | Identified by content, shown as hex               |

Any file can be switched to Text or Hex (⌘2, ⌘3). Size is not a concern: files
are memory-mapped, text is indexed in the background at roughly 1 GB/s with
about 2 MB of index per 100 million lines, and only visible rows ever reach the
app.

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
library that contains every parser. Help yourself to **Anything ▸ Verify
Sandbox…**, which tests the restrictions live in both processes.

## Build

Requires Xcode 15+ on Apple Silicon.

```sh
./scripts/build-app.sh          # produces build/Anything.app
open build/Anything.app
swift test                      # parser and renderer tests
build/Anything.app/Contents/MacOS/Anything --selftest   # end-to-end, inside the real sandboxes
```

## Not yet

Audio and video, Office document rendering, syntax highlighting, CSV tables,
PDF text selection, UTF-16 text, folders, auto-update.

## License

MIT. See [LICENSE](LICENSE).
