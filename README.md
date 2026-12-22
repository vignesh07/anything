# Anything

A Mac file viewer that opens anything, fast, without trusting it.

![A folder of camera RAW photos shown as a grid](docs/screenshots/photo-grid.jpg)

Point it at a photo, a 4 GB log, a spreadsheet, a PDF, a ZIP, a font, or a file
you have never seen before. It opens, quickly, and the file never gets near the
rest of your Mac. The app opens the one file you chose and hands it, already
open, to a separate helper process. That helper **can read that one file and
nothing else: no other file on your disk, and no network**. All the parsing
happens there, and the app you see only draws what the helper sends back. A
malicious file can at worst crash its helper, and the app tells you so and
carries on.

**Status: 0.1, an early preview.** It works well for the people who built it and
has not yet been used by many others. Expect rough edges, and please
[report them](#reporting-problems).

## Why use it

- **One app for everything.** Photos and camera RAW, PDF, text and code, logs of
  any size, CSV and Excel, Word and PowerPoint, JSON, Markdown, audio and video,
  archives, fonts, and hex for whatever is left. No "this file type is not
  supported".
- **Fast where it matters.** Once a 4 GB log is in memory, every line of it is
  indexed in 33 ms and a search of the whole file takes 45 to 125 ms. A folder
  of 50,000 photos is listed in 35 ms. Stepping to the next photo takes 1.6 ms.
  From a double-click to a picture on screen is about 0.3 s. These are from one
  Mac (an M5); [how they were measured, and where it loses](#speed).
- **Safe by construction.** The parsers run in sandboxed helpers that are
  handed one open file each and can reach nothing else: not your other files,
  not the network. HTML is shown with scripts off and
  every load blocked. [What that does and does not promise](SECURITY.md).
- **Light.** About 55 MB with a gigabyte of log open. No Electron: Swift,
  AppKit and a little C, with one outside component, the Sparkle updater.
- **A real file browser.** Tree, list and thumbnail grid; filter, sort, go to
  any file by a few letters, search inside files, and go anywhere on your Mac
  from the Go menu.

## Install

1. Download `Anything-0.1.0.dmg` from the
   [latest release](https://github.com/vignesh07/anything/releases/latest).
2. Open it and drag Anything to Applications.
3. Open it. It is signed and notarized, so macOS will not complain.

Needs macOS 13 or later, on Apple silicon or Intel. It has been tested on
macOS 26 on Apple silicon; older systems and Intel Macs should work and have
not been tried on real machines.

To open files with it from Finder: right-click a file ▸ Open With ▸ Anything.
To make it the default for a type: Get Info ▸ Open with ▸ Change All.

## Using it

**Open something.** Drop a file or folder on the window, use File ▸ Open, or
use Open With in Finder. Files open in tabs.

**Browse your Mac.** Click a place in the sidebar, or use the Go menu (Home,
Desktop, Documents, Downloads). The first time, macOS asks you to allow that
folder: click Allow. Anything is sandboxed and can only look where you let it,
and it asks once per folder.

![A photo with its camera details beside it](docs/screenshots/photo-info.jpg)

| To | Do this |
| --- | --- |
| Step through the photos in a folder | ← → or Space |
| See camera, lens and exposure | ⌘I |
| Zoom | pinch, or ⌘+ and ⌘−; ⌘0 or a double-click for 100% |
| Switch a folder between list and grid | ⌘1 and ⌘2 |
| Switch a file between its preview, its text and its bytes | ⌘1, ⌘2, ⌘3 |
| Find in the file | ⌘F, then ⌘G for the next |
| Go to any file under the folder by name | ⌘P |
| Search inside every file under the folder | ⇧⌘F |
| Go up a folder, back, forward | ⌘↑, ⌘[, ⌘] |
| Show hidden files | ⇧⌘. |
| Reveal in Finder, copy the path | ⇧⌘R, ⌥⌘C, or right-click |
| Sort, stack RAW + JPEG pairs, light or dark | View menu |
| Check that the sandbox is real | Anything ▸ Verify Sandbox… |

![Code with syntax highlighting](docs/screenshots/code.jpg)

![A CSV file as a table](docs/screenshots/table.jpg)

![A JSON file as a tree](docs/screenshots/json.png)

![Going to a file by a few letters of its name](docs/screenshots/go-to-file.png)

The photos in these screenshots are public sample files from
[raw.pixls.us](https://raw.pixls.us).

## Reporting problems

Anything ▸ Report a Problem… opens a form, then a new issue on GitHub with the
app version, your macOS version and the kind of file filled in. It never
includes a file's name or path. Or open an issue here directly. For anything
that looks like a hole in the sandbox, see [SECURITY.md](SECURITY.md).

The app checks once a day for a newer version and offers to install it;
Anything ▸ Check for Updates Automatically turns that off. Updates are handled
by [Sparkle](https://sparkle-project.org): a new version is installed only if
it is signed with this project's update key, and this check is the only network
request the app makes. (Version 0.1.0 only announces a new version; from 0.1.1
it installs it for you.)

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
| Folders                                | A browser: folder tree on the left, the selected file on the right; type to filter; order by name, date, size or kind from the View menu or a column heading; ⌘P goes to any file under the folder by a few letters of its name, and ⇧⌘F searches inside every text file under it; a path bar along the bottom leads back up; follows changes on disk |
| Folders of photos                      | A grid of thumbnails, shown automatically (View ▸ Show Photo Folders as a Grid turns that off); Return opens a photo, ← → and Space step through the rest; ⌘I shows camera, lens, exposure and place; View ▸ Stack RAW + JPEG Pairs shows a RAW file and the JPEG of the same name as one photo |
| Camera RAW (CR2, CR3, NEF, ARW, RAF, RW2, ORF, PEF, SRW, DNG) | The camera's own preview at once. The sensor data is developed only for the photo on screen, when its preview is too small for the window or it is zoomed into; the status bar says which is showing |
| Property lists (binary and XML)        | The same collapsible tree as JSON |
| ZIP, tar and ZIP containers (jar, apk, epub, ipa…) | Contents listing; double-click any item to open it in place, to any depth, with nothing extracted to disk |
| Text, code, logs, JSON, CSV…           | Syntax highlighting for ~50 languages, line numbers, selection, copy, find |
| Everything else                        | Identified by content, shown as hex               |

Drop a file or folder anywhere on a window to open it. Files open as tabs of one
window (File ▸ Open Files in Tabs turns that off). Launched by itself, the app goes
back to the file or folder you last opened (File ▸ Reopen Last Location at Launch
turns that off); otherwise it opens an empty window that lists your recent places,
which are also under File ▸ Open Recent. A file opened by itself can be given the
sidebar of the folder it is in (View ▸ Show Sidebar); the app has to ask you for
that folder once, because being handed a file does not let it see the file's neighbours.
Drag the sidebar's edge to resize it.
Each window keeps a history: Back ⌘[, Forward ⌘], Enclosing Folder ⌘↑.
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
| Index every line | 184 ms (23 GB/s) | 33 ms (130 GB/s) | `wc -l`: 3,010 ms; ripgrep 16 counting lines: 1,094 ms |
| Case-insensitive search, rare needle | 200 ms (21 GB/s) | 45 ms (96 GB/s) | ripgrep 16 `-i -F`: 654 ms (6.6 GB/s) |
| Case-insensitive search, needle of common letters | 512 ms (8.4 GB/s) | 125 ms (34 GB/s) | ripgrep 16 `-i -F`: 677 ms (6.4 GB/s) |
| Case-insensitive search, long needle sharing a prefix with real text | 208 ms (21 GB/s) | 52 ms (82 GB/s) | ripgrep 16 `-i -F`: 1,022 ms (4.2 GB/s) |

ripgrep here is the native arm64 build of 16.0.0. Its case-sensitive search is
faster than its case-insensitive one (375–613 ms on these needles); Anything
always searches case-insensitively.

**Structured files: time until the view can be shown**

| File | Anything | Reference |
| --- | --- | --- |
| 60 MB JSON, 4.8 million values | 103 ms to a browsable tree | `jq length`: 799 ms; Python `json.load`: 587 ms |
| 330 MB CSV, 2.4 million records | 194 ms until every row is addressable | Python `csv.reader`: 2,073 ms |

**Whole app: opening a large log, app not running beforehand**

| App | 0.52 GB: window / idle / memory | 4.29 GB: window / idle / memory |
| --- | --- | --- |
| Anything | 0.2 s / 1.4 s / 57 MB | 0.5 s / 1.6 s / 59 MB |
| Hex Fiend 2.18 | 0.9 s / 2.3 s / 85 MB | 0.5 s / 1.2 s / 39 MB |
| klogg 22.06 (Intel build under Rosetta) | 0.7 s / 1.7 s / 216 MB | 0.6 s / 2.8 s / 400 MB |
| TextEdit | 1.9 s / 3.3 s / 529 MB | not attempted |

"Idle" is when the app stops using CPU after its window appears, sampled about
every 0.3 s, so it is good to roughly half a second and includes about 0.6 s of
measurement floor. Memory is the physical footprint of all the app's processes.
Launch to first content, timed inside Anything itself, is 340–510 ms for a
12 KB source file and for the 4.29 GB log alike; most of that is macOS starting
any app.

**Drawing text**

| One frame of highlighted code, 45 rows at 1400 × 1000 | Time |
| --- | --- |
| Laying out every visible row each frame | 11.4 ms |
| Lines laid out once and cached | 0.7 ms |

A 120 Hz display allows 8.3 ms per frame.

**Folders**

| Reading a folder of 100,000 files | Time |
| --- | --- |
| Anything, read and sorted (`getattrlistbulk`, measured inside the app) | 121 ms (86 ms reading, 34 ms sorting) |
| Reading alone, standalone prototype | 77 ms |
| `FileManager` with sizes and dates | 574 ms |
| `FileManager` plus a localized kind per file | 2,790 ms |
| Anything, putting those 100,000 in another order: by date / size / kind | 8.7 / 2.5 / 23.8 ms |
| Anything, going to a file by name among those 100,000: list them, then each search | 108 ms, then 5.5 to 6.6 ms |

**Photos**

Thumbnails are made in three sandboxed processes of their own, apart from the
ones that hold open files, and come back as GPU surfaces. Each file is asked
first for the preview it already carries, and decoded properly only for tiles
that are on screen once scrolling stops. Measured inside the app, every process
sandboxed, on generated 12-megapixel photos (60 JPEG, 40 HEIC, half carrying
previews) hard-linked to 50,000 names, in a 1400 × 1000 window:

| Photo browser | Time |
| --- | --- |
| Read and sort the folder of 50,000 photos | 35 ms |
| First thumbnail on screen, thumbnail processes not yet started | 63 ms |
| A picture on every tile of the first screen (49 tiles) | 572 ms |
| One scroll step, pictures in hand | 1.3 ms average, 4.1 ms worst |
| One scroll step at the smallest tile size (238 pictures on screen) | 2.3 ms average, 5.2 ms worst |
| Open a photo from the grid | thumbnail up in 15 ms, full-window picture in 91 ms |
| Step to the next photo, pausing on each | full-window picture 1.6 ms after the key (1.9 ms worst of 40), before the key press returns |
| Step as fast as each photo can be put up | 111 to 254 photos a second across five runs, thumbnail first, no file opened on the way |

| Thumbnails a second at 320 px, through the sandbox | Preview the file carries | Full decode |
| --- | --- | --- |
| JPEG, 12 MP | 14,000 | 376 |
| HEIC, 12 MP | 1,393 | 42 |

On real camera files (100 from a Nikon D3300: 60 NEF and 40 JPEG of 24 MP), with
the decoder alone on ten threads and no sandbox in the way:

| 100 real camera files, thumbnails at 320 px | Per second |
| --- | --- |
| Anything, stored previews: JPEG | 1,655 |
| Anything, stored previews: NEF | 2,047 |
| Anything, full decodes: JPEG / NEF | 144 / 309 |
| `qlmanage -t` (Quick Look, which keeps a cache of its own) | 34 |
| `sips -Z` (which also encodes and writes each result) | 2 |

Developing a RAW file is the one costly thing here. Measured on five makers'
files, it holds 1.5 to 2.8 GB in the process doing it, whatever size is asked
for, and gives most of it back about three seconds later. An earlier build
developed RAW files for thumbnails, several at once in several processes: a
folder of 660 real RAW files took 6.5 GB in 28 seconds and was still climbing
when the test stopped it. Thumbnails are now always the stored preview, and one
file is developed at a time, in one process, for the photo being looked at.
The same three-minute run (`scripts/soak.sh`, scrolling, opening, stepping and
zooming without pause) now peaks at 3.1 GB with the main thread never held up
for more than 62 ms.

Camera RAW was checked against one real file from each of Canon (CR2 and CR3),
Nikon, Sony, Fujifilm, Panasonic, Olympus, Pentax, Leica, Samsung and an iPhone
DNG, both outside the sandbox and sealed in it. macOS cannot develop the Samsung
NX1's sensor data; its stored preview is shown instead. The photo figures are
from synthetic files except where it says real; half the generated HEICs carry
no preview. iPhone photos normally carry one, which would make filling a screen
quicker than the 572 ms above, but no real iPhone library was measured. The scroll figures include drawing and the
flush to the window server but not its compositing. The stepping figures are to
the moment the picture is put on its layer, not to the display showing it. A
photo stepped to is shown from the picture already made of it; its file is
opened 120 ms later if the user is still on it, or at once if something only the
file can give is asked for. Nothing here has been
measured head to head against another photo browser's interface, only against
the two command-line tools above, so no claim is made about being the fastest
one. After scrolling all 50,000 photos the app itself holds 310 MB; with its
helpers, which are charged for the 256 MB thumbnail cache, about 505 MB
(`scripts/footprint.sh`, from an earlier run of the same test).

**Against other viewers**

`scripts/viewer-bench.swift` times any app from outside: it launches the app on a
file, watches the app's window about fifty times a second, and reports when
something is first drawn in it and how much memory the app and its helpers hold
just after. The same stopwatch for every app, with nothing asked of the app being
timed. Median of five warm launches on the same M5:

| File | App | Launch to first content | Memory |
| --- | --- | --- | --- |
| 22 MP JPEG | Anything | 301 ms | 102 MB |
| | Preview | 461 ms | 375 MB |
| Nikon RAW (NEF, 24 MP) | Anything, the camera's stored preview | 292 ms | 108 MB |
| | Preview, which develops the sensor data | 652 ms | 2,346 MB |
| PDF, 2,000 pages of text | Anything | 293 ms | 154 MB |
| | Skim 1.4.15, an old release | 600 ms | 228 MB |
| | Preview (2 of 5 runs readable) | 751 ms | 306 MB |
| 1 GB log | Hex Fiend 2.18.1 | 260–325 ms | 82 MB |
| | Anything | 315–337 ms | 56–96 MB |
| | Sublime Text | 376 ms | 1,001 MB |
| | klogg 24.11 | 515 ms | 229 MB |
| 300 MB CSV | Anything | 301 ms | 115 MB |
| | Sublime Text | 353 ms | 582 MB |
| | Numbers | about 20 s, in 2 of 5 runs; nothing within 20 s in the other 3 | 3,768 MB |
| 60 MB JSON | Anything | 342 ms | 190 MB |
| | Sublime Text | 343 ms | 521 MB |
| | TextEdit | about 19 s, in 2 of 5 runs; nothing within 20 s in the other 3 | 4,277 MB |

What this does and does not show. "First content" is the moment the middle of
the window stops being one flat colour, which is not the same as the file being
ready: Sublime Text and klogg draw while still loading or indexing, and no check
was made of when each app could reach the last line. The stopwatch resolves about
20 ms and runs differ by 30, so Anything and Sublime Text on JSON are a tie, and
Hex Fiend is ahead of Anything on the log in time and close in memory. Hex Fiend
shows bytes and builds no line index. The RAW row compares different work, as it
says. Where a range is given, separate sets of five gave those medians. No photo
viewer other than Preview was timed: ApolloOne, FastRawViewer and Photo Mechanic
would be the ones to beat, and the script will time any of them the same way if
you have them. Files were generated, apart from the RAW file and the JPEG made
from one. The current Skim (1.7.20) could not be timed: capturing its window
fails with a ScreenCaptureKit error, so the Skim figure is for a release from
2015 that was fetched by mistake and is kept only because it is what was
measured. Versions: Preview 11.0, Numbers 14.4, Sublime Text build 4200.

Read these with care. Everything was cached, so this measures memory speed, not
disk. From a cold cache the SSD is the limit: indexing the same 4.29 GB log
straight from disk took 1,182 ms (3.6 GB/s) against 37 ms warm. `scripts/cold-bench.sh`
runs the cold comparison against ripgrep, `wc` and `grep`; it needs sudo to flush the cache. One machine
and one synthetic log. Hex Fiend opens the 4.29 GB file as fast as Anything and
in less memory; it is a hex editor and builds no line index. Sublime Text was
not measured. ripgrep does far more than literal search. The techniques are
known ones (vectorised newline masks, Muła's two-byte filter, rare-byte
selection, bulk directory reads) applied carefully; nothing here is claimed as a
new algorithm.

## How the sandbox works

```
 Anything.app  (UI)                      AnythingRenderer.xpc
 sandboxed, read-only access to    fd    sandboxed, no entitlements at all:
 files you explicitly open       ─────▶  no network, no files, no writes
 never parses file contents      ◀─────  mmap + ImageIO + CoreGraphics + parsers
                                 pixels,
                                 strings
```

There are three such renderer processes, and each open file lives in one of
them. A file that crashes its renderer affects only the windows sharing that
process, and they reload on a healthy one in well under a second (measured:
0.4 s) instead of waiting about ten seconds for macOS to restart a crashed
helper.

The package enforces the split: the app target does not link `RenderKit`, the
library that contains every parser. **Anything ▸ Verify Sandbox…** tests the
restrictions live in both processes.

You can browse your Mac from inside the app: Go ▸ Home, Desktop, Documents,
Downloads or Computer, the Browse My Mac button in an empty window, or ⌘↑ past
the top of a folder you opened. The app is sandboxed, so the first time it is
taken somewhere it cannot yet read it asks, with the system's own panel already
on that folder; one click allows that folder and everything in it, and it is not
asked again. Allowing your home folder lets the app list and open anything in
it. The renderers still get nothing but the one file handed to them. File ▸ Open
Recent ▸ Clear Menu forgets everything that was allowed.

A sandboxed app loses its access to a file or folder you chose when it quits. To
come back to one, the app keeps a bookmark to each of the last ten places you
opened: a token from macOS that gives this app, and no other, read-only access to
that one place again. The renderers cannot use them. A bookmark names a place and
holds nothing of what is in it; returning to a folder lists it and opens none of
its files, and a file kept in the cloud is still not downloaded until you ask.
File ▸ Open Recent ▸ Clear Menu deletes them all.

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

`scripts/install.sh` builds the app and puts it in /Applications, after which Finder offers it
under Open With for any file or folder.

Requires Xcode 15+ on Apple Silicon.

```sh
./scripts/build-app.sh          # produces build/Anything.app
open build/Anything.app
swift test                      # parser and renderer tests
build/Anything.app/Contents/MacOS/Anything --selftest   # end-to-end, inside the real sandboxes
build/Anything.app/Contents/MacOS/Anything --uitest     # drives the real views with synthetic clicks, drags and keys
./scripts/test-html-isolation.sh   # hostile HTML must make zero network requests
./scripts/test-reopen.sh           # quits and relaunches: a place outside the sandbox is returned to
```

## Not yet

Video formats macOS cannot decode (MKV, WebM, AVI), page-accurate Office layout, charts and formulas in
spreadsheets, old binary Office formats (.doc, .xls, .ppt), compressed tar
listings, regex search, video thumbnails. A new version is announced, not
installed for you.

## License

MIT. See [LICENSE](LICENSE).
