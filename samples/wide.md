# Wide content

Code blocks, tables and formulas wider than the column scroll sideways: use a touchpad's
horizontal swipe, Shift + mouse wheel, or drag the thin bar under the block.

## Code

```zig
pub fn main() void {
    const message = "This line is deliberately long, so the code block is wider than the column and scrolls sideways instead of wrapping.";
    std.debug.print("{s}\n", .{message});
}
```

A short block doesn't scroll:

```
ok
```

In a list:

1. Run this:

   ```powershell
   zig build -Doptimize=ReleaseSmall --prefix zig-out/release; & .\zig-out\release\bin\rubrikator.exe --register --verbose --and-a-few-more-flags
   ```

2. Done.

## Tables

| Ingredient | Grams | Cups | Calories | Protein | Fat | Carbs | Fibre | Sugar | Salt | Notes |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|
| Strong white flour | 500 | 4 | 1820 | 59 | 7 | 372 | 15 | 7 | 0.01 | Bread flour, 12–13 % protein |
| Wholemeal flour | 500 | 4 | 1700 | 63 | 11 | 318 | 45 | 9 | 0.02 | Absorbs more water |
| Rye flour | 500 | 4.5 | 1625 | 45 | 9 | 345 | 60 | 5 | 0.01 | Sticky dough; use a banneton |

A table that fits stays as it is:

| A | B |
|---|---|
| 1 | 2 |

> [!NOTE]
> A wide table inside a callout:
>
> | Monday | Tuesday | Wednesday | Thursday | Friday | Saturday | Sunday | Notes for the week |
> |---|---|---|---|---|---|---|---|
> | Sourdough | Soda bread | Focaccia | Rye | Bagels | Brioche | Pancakes | Feed the starter on Sunday night |

## Formulas

$$
f(x) = a_0 + a_1 x + a_2 x^2 + a_3 x^3 + a_4 x^4 + a_5 x^5 + a_6 x^6 + a_7 x^7 + a_8 x^8 + a_9 x^9 + a_{10} x^{10} + a_{11} x^{11} + a_{12} x^{12}
$$

The end.
