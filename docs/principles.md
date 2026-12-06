# rubrikator principles: source first, warnings, fonts, project styling

rubrikator is for reading and writing technical Markdown on Windows. When something is wrong, the fix belongs in
the source (the Markdown, the SVG, the formula, the stylesheet), so the viewer doesn't quietly paper over
problems. This document describes rubrikator's design principles and how its chrome and renderer fit together.

## 1. Native, fast, small, no web view

- **Native Windows only.** Zig, Win32, Direct2D/DirectWrite and WIC. No embedded browser and no bundled fonts.
- **Chrome from lattice.** The window, menus, toolbar, splitter, tabs, trees, text boxes, lists, status bar
  and context menus are lattice controls (`../lattice`). A missing control or feature is added to lattice,
  with tests and docs, and not hand-drawn in the app. Recent examples: the TreeView's expand all / collapse all,
  `Menu.clear`, a Splitter pane that can hide, and TreeView's `context_click`.
- **The document is one control.** The document renderer lives in `src/` and is wrapped in `DocView`, a lattice
  custom widget that draws through lattice's Direct2D device context.
- **Speed without shortcuts.** Lazy layout and background decoding keep large documents and diagram-heavy books
  responsive, without dropping anything the document says. Searching, image/SVG decoding and the "only folders
  with Markdown" scan run on background `std.Io` workers with budgets.
- **Thin integration.** rubrikator owns navigation, layout and the user experience. Markdown parsing lives in
  `vellum` (`../vellum`); SVG, math and CSS live in `qwire` (`../qwire`).

## 2. Fall back to show something, and say so

- When something can't be shown as written, rubrikator falls back to a sensible equivalent: another font, the
  formula's source, an alt-text box, or the literal Markdown. **There's always something to read.**
- Every fallback or source error produces a **warning that names the cause and the place**, in the warning
  bar. Nothing is dropped silently.
- Warnings name the origin and the place, for example:
  `diagram.svg:12:5: font substitution: 'Arial' has no glyph for U+2081; drawn with 'Segoe UI'`.
- No guessing at intent. An unknown LaTeX command isn't approximated, an unsupported SVG feature isn't faked,
  and an unknown CSS property isn't silently accepted.

### The warning bar

One problem list for the open document, above it:

- **Collapsed:** a one-line summary (`3 warnings: 1 Markdown issue, 1 math issue, 1 font fallback`), or the
  message itself when there's only one.
- **Details:** a list. Each row shows the origin, the line and column (when known), the cause, the fallback
  taken and a count. Go to (or double-click) jumps to the block.
- **Deduplicated and counted** (`×4`), so one repeated problem doesn't flood the list.
- **Copy / Copy all**, right-click a row, or Ctrl+C in the bar copy the messages, with full paths.
- **Live:** recomputed on every load and live reload, and gone once the source is fixed.

## 3. Fallback and warning behaviour

| Situation | What happens |
|---|---|
| File isn't valid UTF-8 | Warning with the first bad line; bad bytes show as U+FFFD |
| Malformed Markdown extension (unclosed front matter or LaTeX environment, undefined footnote) | Literal text, plus vellum's diagnostic with line and column |
| Broken link (missing file, heading, `{#id}` or HTML anchor) | Red and underlined; does nothing when clicked; the reason in the status bar on hover |
| Task checkbox on a read-only or changed file | No write (a changed file is reloaded), plus a notice |
| Missing or remote image | Alt text in a box |
| Formula qwire can't typeset | Its source in red, plus a warning that jumps to it |
| Unsupported raw LaTeX environment, `tikzpicture` | The source, or a "not shown" placeholder |
| SVG text missing a glyph in the requested font | Warning with file, line, column, font, glyph and substitute |
| Unsupported SVG feature or syntax error | Warning with file, line, column and diagnostic |
| Missing stylesheet, unknown CSS property, font not installed | The built-in theme or default font, plus a warning |
| Character the body font lacks | DirectWrite's system fallback |
| Monospace font | The first installed of JetBrains Mono, Fira Code, Cascadia Mono, Consolas (CSS can override) |
| Unknown front-matter keys | Ignored (often meant for Pandoc or a static-site generator) |
| Unknown Markdown construct | Literal text (CommonMark's behaviour) |

## 4. Fonts: installed only

- rubrikator and qwire use **fonts installed in Windows** (system or per user), never fonts embedded in the exe.
- A font the document asks for (CSS `font-family`, front-matter `math-font`) that isn't installed falls back to
  the default for that role, with a warning naming it.

## 5. Project and document styling

rubrikator uses qwire's CSS engine for the document, so typography, colours and SVG diagrams stay in step.

### Sources, lowest precedence first

1. **Built-in theme:** light or dark, following Windows unless View ▸ Theme or `--light` / `--dark` says
   otherwise.
2. **Project files:** the nearest `rubrikator.css` and `macros.tex`, walking up from the document's folder to the
   folder at the top of the Files tree. Both reload when they change.
3. **Document front matter** (Pandoc's keys):

```yaml
---
css: [../styles/textbook.css]   # stylesheets, relative to the document
macros: [../extra-macros.tex]   # LaTeX macro files, relative to the document
math-font: Latin Modern Math
header-includes: |              # LaTeX macros for formulas (over macros.tex)
  \newcommand{\R}{\mathbb{R}}
---
```

### What styling covers

- **Selectors:** Markdown elements (`body`, `h1`–`h6`, `p`, `a`, `strong`, `em`, `code`, `pre`, `blockquote`,
  `ul`, `ol`, `li`, `table`, `th`, `td`, `hr`, `img`, `math`), callouts (`.callout`, `.callout-note`, ...), and
  `:root` for custom properties.
- **Properties:** typography, colours, spacing, borders and the column's `max-width`. Unsupported properties are
  reported.
- **Theming:** `light-dark()`, `@media (prefers-color-scheme: dark)`, and `:root` custom properties, which SVG
  diagrams also see as `var()` values.
- **Not a goal:** CSS box, flex, grid or float layout. rubrikator lays out Markdown itself; stylesheets adjust
  fonts, colours and spacing.

## 6. The chrome

- **Keyboard first.** Every command has a menu item, and the frequent ones have shortcuts. Tree commands work
  from the keyboard (arrows, Enter, numpad `*`), and each filter box takes Up, Down, Enter and Esc.
- **Trees keep your place.** Live updates, filtering, and re-rooting with Up keep what was expanded. Each top
  folder's expanded folders are remembered between runs.
- **Never surprise.** A right click selects the row its menu will act on, but doesn't open or jump to it. The
  current document's folder is never hidden. Esc closes the innermost thing first and the window last.
- **Remember, don't nag.** Settings live in `HKCU\Software\rubrikator`, are read at start and written when the
  window closes. Command-line overrides (`--light`, `--dark`) last for one run.

## 7. Expectations on the sibling libraries

- **lattice (`../lattice`):** native controls with keyboard, accessibility and theme support. New needs are added
  there with tests and documentation.
- **vellum (`../vellum`):** CommonMark 0.31.2 and GFM conformance, opt-in extensions, linear-time parsing, exact
  UTF-8 byte spans, and structured diagnostics for the warning bar.
- **qwire (`../qwire`):** spec-first SVG and TeX/OpenType `MATH` rendering on Direct2D/DirectWrite with installed
  fonts, a shared CSS cascade, and diagnostics with source locations for every fallback.
