# rubrikator

A native Markdown viewer for Windows. The window, menus, toolbar, side panels and trees are
[lattice](../lattice) controls. The document is drawn by a built-in Direct2D/DirectWrite renderer in `src/`:
Markdown parsing by `vellum`, and LaTeX math, SVG and CSS by `qwire`. No web view and no embedded fonts.
The name's misspelling is intentional.

Highlights:
- **Files** is a lazy-loaded tree of folders and Markdown files with a live **filter box** and an option to hide **folders with no Markdown**.
- **Contents** is a heading tree nested by level, synced to scroll position, with its own **filter box**.
- Both trees have **Expand all** and **Collapse all** (shortcuts, menu items and toolbar buttons) and **right-click menus**.
- **Search** runs full-text search across the opened folder in the background, grouped by file with highlighted snippets.
- **Document** supports links (including relative local folder links), images, LaTeX math, inline/block SVG, a zoom lightbox for block SVGs and images scaled down to fit, callouts, footnotes, task checkboxes, project CSS (`rubrikator.css`) and LaTeX macros (`macros.tex`), plus a warning bar for every fallback or source error.
- Session state is remembered between runs: expanded folders, window placement, zoom, sidebar tab and width, recent folders/files and theme.

Design principles (source first, warnings, installed fonts, project styling): [docs/principles.md](docs/principles.md).
Showcase: [geometry-textbook](https://github.com/andre-artus/geometry-textbook/) — a multi-chapter Markdown textbook featuring LaTeX math, SVG diagrams, callouts and project styling.

## Building

Prerequisites:
- [Zig 0.17.1](https://ziglang.org/download/) on Windows 10+
- Sibling repositories cloned next to `rubrikator` (pure-Zig relative path dependencies in `build.zig.zon`):
  - [lattice](https://github.com/andre-artus/lattice) (`../lattice`)
  - [vellum](https://github.com/andre-artus/vellum) (`../vellum`)
  - [qwire](https://github.com/andre-artus/qwire) (`../qwire`)

```powershell
git clone https://github.com/andre-artus/lattice.git
git clone https://github.com/andre-artus/vellum.git
git clone https://github.com/andre-artus/qwire.git
git clone https://github.com/andre-artus/rubrikator.git
cd rubrikator

zig build                                  # zig-out\bin\rubrikator.exe (debug)
zig build --release -p zig-out-release     # ReleaseSafe: the build to register with Explorer
zig build test                             # renderer, trees, filters, search, settings and more
zig build run -- samples\handbook.md
```

## Use

```powershell
rubrikator.exe file.md
rubrikator.exe folder           # the folder in the Files tree, with its README.md or index.md
rubrikator.exe                  # the folder open when rubrikator last closed, else the welcome screen
rubrikator.exe --register       # Explorer: "Open with" for Markdown files, "Open in rubrikator" for folders (per user)
rubrikator.exe --unregister
rubrikator.exe --light file.md  # or --dark: ignore the Windows setting for this run
rubrikator.exe --software       # Direct2D's software rasterizer instead of the GPU
rubrikator.exe --trace file.md  # startup timings and paint time in the title bar
rubrikator.exe --help           # or -h, /?
```

| Key | Action |
|---|---|
| ↑ ↓ PgUp PgDn Space Home End, wheel | Scroll (when there's no caret or selection) |
| Ctrl + wheel, Ctrl +/−/0 | Zoom |
| Alt+← / Alt+→, Backspace, mouse back/forward | History |
| F5 | Reload (also automatic when the document, a stylesheet, macros or an image changes on disk) |
| Ctrl+B | Sidebar: Contents, Files or Search |
| Ctrl+Shift+Plus / Ctrl+Shift+Minus | Expand all / Collapse all in the sidebar's tree (also toolbar, and View ▸ Contents / Files) |
| Numpad * | Expand the selected subtree (in a tree) |
| Alt+↑ | Files: up a folder |
| Ctrl+P | Files: the filter box (Up/Down/Enter, Esc clears and restores the tree) |
| Ctrl+Shift+F | Search the folder (prefilled from a short selection; Up/Down/Enter jump to a match) |
| Ctrl+R | Recent folders and files (also the toolbar and File ▸ Recent folders / Recent files) |
| Click, drag, double/triple click, Shift+click | Caret and selection |
| F7 | Caret browsing |
| Ctrl+W / Ctrl+Shift+W | Expand / shrink the selection structurally |
| Click a checkbox, Space / Enter | Toggle a task checkbox in the file (one byte, checked against the disk first) |
| Ctrl+Z, Ctrl+Y | Undo / redo checkbox toggles |
| Ctrl+A, Ctrl+C | Select all, copy (tables tab-separated, formulas as LaTeX) |
| Ctrl+F, Enter / Shift+Enter, F3 / Shift+F3 | Find, next / previous |
| Ctrl+1 / 2 / 3 | CommonMark / GitHub / Obsidian |
| Double-click a block SVG, or an image scaled down to fit | Lightbox: zoom, pan, Fit, 1:1 (actual size: one image pixel per screen pixel for bitmaps; also `1`), step through them. Double-clicking a bitmap toggles Fit and 1:1 |
| Esc | Close the lightbox, find strip or warnings drawer, clear a filter, else close the window |
| Ctrl+F4, Alt+F4 | Close |

**Files.** A tree rooted at the opened folder. Folders fill in as they expand (click the chevron, double-click a
folder row, or press Enter on it), then show their Markdown files, in Explorer's order. The current document is
revealed and selected. Changes on disk show up as they happen, keeping what was expanded. Up (Alt+↑) re-roots the
tree at the parent folder. View ▸ Files ▸ Only folders with Markdown hides folders with no Markdown beneath them;
a background scan decides, looking at up to 4000 folders per folder. The filter box (Ctrl+P) shows the best
matches from the folder's index, with their folders, all expanded. Right-click a row for Open, Open in Explorer,
Copy path, and Expand / Collapse all below.

**Contents.** The headings, nested by level. The section at the top of the view stays selected as you scroll
(collapsed branches stay collapsed). A click goes to a heading. The filter box keeps the headings containing its
text, with the headings they're under. Right-click a heading for Go to, Copy link to heading (`name.md#slug`), and
Expand / Collapse all below.

**Search.** Full-text search across the folder's Markdown files, running on a background `std.Io` worker. Results
are grouped by file with one-line snippets, and Enter or a click jumps to the exact match.

**Document.** Right-click for Copy, Select all, Copy link address (on a link), Copy link to this section, and Open
containing folder. Supports relative links to Markdown files and local folders (opening the folder's `README.md`
or `index.md`, or showing the folder in the Files tree when neither exists), images, LaTeX math, callouts,
footnotes, wide blocks, task checkboxes, the image lightbox, warnings, and project styling (`rubrikator.css` and
`macros.tex`). See `samples\project` for a styled project, or [geometry-textbook](https://github.com/andre-artus/geometry-textbook/) for a full-length showcase.

**Remembered** in `HKCU\Software\rubrikator`:
- the sidebar, its tab and its width
- the last folder
- 12 recent folders and 12 recent files
- the expanded folders of the last 8 top folders
- the window's place
- the zoom
- the theme picked in View ▸ Theme
- whether only folders with Markdown are shown

## Layout

| File | What |
|---|---|
| `src/main.zig` | The app: window, menus, toolbar, commands, sidebar, live reload, settings, context menus |
| `src/docview.zig` | The document control (a lattice custom widget wrapping the renderer): scrolling, links, history, selection, find, checkboxes, lightbox, warnings |
| `src/doc.zig`, `src/view.zig`, `src/images.zig`, `src/wic.zig`, `src/math.zig`, `src/style.zig`, `src/callout.zig`, `src/lightbox.zig`, `src/tasks.zig`, `src/theme.zig`, `src/warnings.zig`, `src/d2d.zig` | The Direct2D/DirectWrite document renderer |
| `src/contents.zig` | Contents tree and its filter |
| `src/filetree.zig` | Files tree: folders, filter, live refresh, remembered expansion, only folders with Markdown |
| `src/files.zig` | Folder listing and the wiki-link index |
| `src/mdscan.zig` | The worker that looks for Markdown beneath a folder |
| `src/search.zig`, `src/searchpanel.zig` | Search engine and worker; the Search tab |
| `src/warnbar.zig` | The warning bar |
| `src/recent.zig`, `src/mru.zig` | Recent folders and files: menus, popup, welcome screen; the lists in HKCU |
| `src/settings.zig`, `src/expanded.zig` | What's remembered between runs |
| `src/shell.zig` | `--register` / `--unregister` |
| `src/util.zig`, `src/win32.zig` | Helpers and the Win32 bindings used |
| `res/` | Icon, manifest and resource script (`scripts/make-icon.ps1` draws the icon) |
