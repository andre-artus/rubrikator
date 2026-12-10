# Images

A single image on its own line (PNG with transparency):

![A plate](images/plate.png)

Several images in one paragraph flow side by side and wrap:

![Tomato](images/tomato.png) ![Basil](images/basil.png) ![Lemon](images/lemon.png)

A wide image is scaled down to fit (double-click it to open it in the lightbox; **1:1** or `1` shows it
pixel for pixel, and double-clicking the picture there toggles Fit and 1:1):

![Wide banner](images/wide.jpg)

A photo stored sideways with an EXIF orientation tag should appear upright (arrow pointing up):

![Rotated](images/rotated.jpg)

A clickable image (links to the other sample, so it stays in rubrikator):

[![Lemon, click me](images/lemon.png)](other.md)

## Fallbacks

A missing image:

![Chocolate cake](images/cake.jpg)

A remote image (not loaded; click opens it in the browser):

![CommonMark logo](https://commonmark.org/help/images/favicon.png)

Images inside text sit on the baseline: done ![ok](images/ok.svg), needs a look ![warning](images/warn.svg),
and a clickable badge [![build passing](images/badge.svg)](https://github.com/sammycage/lunasvg) that links
to a page. A large picture in a sentence ![basil](images/basil.png) makes its line taller.
A missing one keeps its alt text: ![a missing icon](images/nope.svg).

| Status | Task |
|---|---|
| ![ok](images/ok.svg) | Images in table cells |
| ![warning](images/warn.svg) | Still to check |

### ![ok](images/ok.svg) A heading with an icon

- Images work in list items too:

  ![Tomato in a list](images/tomato.png)

> And in quotes:
>
> ![Basil in a quote](images/basil.png)

## SVG

A logo with only a `viewBox` (shown at its 100 x 100 size) next to a diagram, in one row:

![Logo](images/logo.svg) ![Wide bar diagram](images/fractions.svg)

A diagram with width/height, gradients, strokes and dashes (double-click any block SVG to zoom it; PgUp/PgDn
step through every zoomable image on the page):

![Fractions](images/fractions.svg)

Text, CSS stylesheets, markers, patterns and masks (rendered by qwire):

![Features](images/features.svg)

A label in `<text>`:

![Labelled](images/labelled.svg)
