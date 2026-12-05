---
title: Sample
tags: [test]
---

# rubrikator sample

A paragraph with **bold**, *italic*, ***both***, ~~strike~~, `inline code`, and a [link to a heading](#tables).
Autolinks work too: https://commonmark.org. Entities: &copy; &rarr; &#x1F600; and emoji 🎉.

## Lists

- First item
- Second item with `code`
  - Nested bullet
    - Deeper bullet
- [ ] An open task
- [x] A finished task

1. One
2. Two
   1. Two point one
3. Three

> A blockquote with *emphasis*.
>
> > And a nested quote.

## Code

```zig
const std = @import("std");

pub fn main() void {
	std.debug.print("hello\n", .{});
}
```

    indented code block
    second line

## Tables

| Language | Typing   | Year |
|----------|:--------:|-----:|
| Zig      | static   | 2016 |
| Odin     | static   | 2016 |
| D        | static   | 2001 |
| A longer cell that should wrap when the window is narrow | `code` in a cell | **1999** |

## Math

Inline math $e^{i\pi} + 1 = 0$ and display math:

$$\int_0^1 x^2\,dx = \frac{1}{3}$$

```math
\sum_{k=1}^{n} k = \frac{n(n+1)}{2}
```

## HTML

<p align="center">
  <b>Centered</b> HTML block with a line<br>break.
</p>

<!-- a comment that should not render -->

---

Links to [another file](other.md#section-two) and [back to top](#rubrikator-sample).
