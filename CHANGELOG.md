# Changes

## 0.1.1

- **Updates install themselves.** A new version is downloaded, checked against
  this project's update key and installed when you agree, by
  [Sparkle](https://sparkle-project.org). Version 0.1.0 could only tell you a
  new version existed. This is the app's first outside component.
- Anything ▸ Report a Problem… now has a form in the app.

## 0.1.0

The first version meant for other people.

- **Opens** images (including camera RAW from ten makers), PDF, Markdown, HTML and
  SVG (opt-in), CSV, Excel, Word, PowerPoint, JSON, property lists, fonts, audio
  and video, ZIP and tar, text and code with highlighting, and anything else as hex.
- **Every file is parsed in a sandboxed helper** that is handed that one file
  and can reach no other file and no network. See SECURITY.md for what that does and does not cover.
- **Browses folders:** a tree and a list, or a grid of thumbnails for photo
  folders; filter, sort, hidden files, ⌘P to any file by name, ⇧⌘F to search
  inside files, a path bar, ⌘↑ and the Go menu to anywhere on the Mac.
- **Photos:** arrow keys step through a folder with the next photo ready
  beforehand; zoom is kept across steps; ⌘I shows camera and exposure; RAW +
  JPEG pairs can be stacked.
- **Checks for a newer version** once a day (it can be turned off) and has a
  form for reporting a problem, which opens a filled-in issue on GitHub.
- **Works with VoiceOver** in the views that draw themselves.
- **Known gaps:** old binary Office formats, regex search, video thumbnails.
  A new version is announced, not installed: you download it yourself. Tested on macOS 26 on Apple silicon;
  the Intel build passes its tests under Rosetta but has not run on an Intel Mac,
  and macOS 13 to 15 are untested.
  The test that plays a movie does not pass on GitHub's virtual Macs, for a reason not yet understood; on a real Mac it does.
