# Security

Anything is built to open files you do not trust. This page says what that
promise covers, what it does not, and how to report a hole in it.

## The promise

**The file you open is parsed only inside a process that cannot reach your disk
or the network.** The app you see opens the file read-only and hands the open
descriptor to a helper. Each helper runs in the macOS App Sandbox with a single
entitlement, the sandbox itself: no network, no file access, nothing but the one
descriptor it was given. Only inert data comes back: strings, bytes, pixels and
GPU surfaces. The app checks every reply before using it (sizes, formats, counts,
string lengths), and never links the library that contains the parsers.

You can check this on your own machine: **Anything ▸ Verify Sandbox…** runs live
probes in both processes, and `build/Anything.app/Contents/MacOS/Anything --selftest`
does the same from the command line.

## What an attacker who controls a file can do

- **Crash a helper.** The window that showed the file says so and the rest of
  the app carries on. Three document helpers and three thumbnail helpers run
  side by side so that one bad file cannot take the others' work with it.
- **Make a helper slow or memory-hungry.** A thumbnail that takes more than five
  seconds is abandoned and its helper restarted; a file that kills its helper
  twice is not tried a third time.
- **Lie in what it returns.** Metadata, sizes and text are treated as untrusted
  in the app: text is stripped of control and direction-changing characters and
  cut to length, and numbers outside what they could mean are dropped.

## What is outside the promise

Be clear-eyed about these.

- **A flaw in macOS itself.** The helpers use Apple's image, PDF and media
  decoders. A file that exploits one of those *and* escapes the App Sandbox
  through a kernel or system-service bug defeats this design, as it would any
  sandboxed app.
- **HTML and SVG rendering is a weaker tier.** These are drawn by WebKit, which
  will not run without the network entitlement on the app. The page is held
  inert by three independent locks (JavaScript off, a rule blocking every load,
  all navigation refused) and `scripts/test-html-isolation.sh` checks that a
  hostile page makes no request. It is off until you allow it, and the badge in
  the status bar changes from "Sandboxed" to "Web sandbox" while it is in use.
- **The app itself is trusted with what you give it.** It holds the network
  entitlement, which WebKit needs, and can read every folder you have allowed it
  to browse. It makes one connection of its own: at most once a day it asks
  GitHub whether a newer release of this project exists. That request carries
  no identifier and nothing about your files, the answer is read only for a
  version number and plain-text notes, and Anything ▸ Check for Updates
  Automatically turns it off. Report a Problem sends nothing: it opens a page in
  your browser, filled in with the app's version, your macOS version and the
  kind of file that was open, never its name or path. A bug in the app's own code,
  as opposed to the parsers, is not contained by the helpers' sandbox.
- **Thumbnails open files you did not ask to open.** A folder shown as a grid
  hands its photos to the thumbnail helpers. Those helpers are separate from the
  ones holding files you opened, decode only everyday picture formats and camera
  RAW, and never receive a file name. Files kept in the cloud are not opened.
- **Search in Files opens files you did not ask to open.** It hands every text
  file under the folder to the same separate helpers that make thumbnails, which
  search it and send back the matching lines. The app shows those lines with
  control and direction-changing characters removed. Files kept in the cloud are
  not opened.
- **Bookmarks.** To come back to a place after a relaunch the app stores
  read-only, app-scoped bookmarks to the places you opened and the folders you
  allowed. File ▸ Open Recent ▸ Clear Menu deletes them all.
- **Not independently audited.** The design and its tests were written by the
  same hands. Reports from people trying to break it are the point of this file.

## Reporting a vulnerability

Please report privately, through GitHub's **Security ▸ Report a vulnerability**
on this repository, with a file or steps that reproduce the problem. Do not open
a public issue for something that lets a file reach outside its helper, make the
app send data anywhere, or read a file the user did not choose.

Especially welcome: a file that makes a helper reach the network or the disk; a
reply that the app accepts and should not; an HTML or SVG file that loads
anything; a way to make the app open a cloud-only file or a file outside the
folders it was given.
