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

A tall, wide table: scroll down and the header row stays at the top of the window; the scrollbar stays at the bottom of the window until the table ends. Left and Right scroll it from the keyboard (Shift: to the end, Ctrl: a page).

| Ingredient | Grams | Bake 1 | Bake 2 | Bake 3 | Bake 4 | Bake 5 | Bake 6 | Bake 7 | Bake 8 | Bake 9 | Bake 10 | Notes |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|
| Strong white flour | 500 | 125 | 250 | 375 | 500 | 625 | 750 | 875 | 1000 | 1125 | 1250 | Bread flour |
| Wholemeal flour | 500 | 125 | 250 | 375 | 500 | 625 | 750 | 875 | 1000 | 1125 | 1250 | Absorbs more water |
| Rye flour | 500 | 125 | 250 | 375 | 500 | 625 | 750 | 875 | 1000 | 1125 | 1250 | Sticky dough |
| Spelt flour | 450 | 112 | 225 | 337 | 450 | 562 | 675 | 787 | 900 | 1012 | 1125 | Nutty; shorter knead |
| Water | 350 | 87 | 175 | 262 | 350 | 437 | 525 | 612 | 700 | 787 | 875 | Lukewarm |
| Milk | 250 | 62 | 125 | 187 | 250 | 312 | 375 | 437 | 500 | 562 | 625 | Softer crumb |
| Butter | 50 | 12 | 25 | 37 | 50 | 62 | 75 | 87 | 100 | 112 | 125 | Soften first |
| Olive oil | 30 | 7 | 15 | 22 | 30 | 37 | 45 | 52 | 60 | 67 | 75 | For focaccia |
| Salt | 10 | 2 | 5 | 7 | 10 | 12 | 15 | 17 | 20 | 22 | 25 | Add after autolyse |
| Sugar | 20 | 5 | 10 | 15 | 20 | 25 | 30 | 35 | 40 | 45 | 50 | Feeds the yeast |
| Honey | 25 | 6 | 12 | 18 | 25 | 31 | 37 | 43 | 50 | 56 | 62 | Darker crust |
| Dried yeast | 7 | 1 | 3 | 5 | 7 | 8 | 10 | 12 | 14 | 15 | 17 | One sachet |
| Fresh yeast | 15 | 3 | 7 | 11 | 15 | 18 | 22 | 26 | 30 | 33 | 37 | Crumble in |
| Sourdough starter | 100 | 25 | 50 | 75 | 100 | 125 | 150 | 175 | 200 | 225 | 250 | Fed 8 h before |
| Eggs | 100 | 25 | 50 | 75 | 100 | 125 | 150 | 175 | 200 | 225 | 250 | Two medium |
| Seeds | 60 | 15 | 30 | 45 | 60 | 75 | 90 | 105 | 120 | 135 | 150 | Toast first |
| Oats | 40 | 10 | 20 | 30 | 40 | 50 | 60 | 70 | 80 | 90 | 100 | For the top |
| Malt extract | 15 | 3 | 7 | 11 | 15 | 18 | 22 | 26 | 30 | 33 | 37 | Rye loaves |
| Raisins | 80 | 20 | 40 | 60 | 80 | 100 | 120 | 140 | 160 | 180 | 200 | Soak overnight |
| Walnuts | 60 | 15 | 30 | 45 | 60 | 75 | 90 | 105 | 120 | 135 | 150 | Roughly chopped |
| Rosemary | 3 | 0 | 1 | 2 | 3 | 3 | 4 | 5 | 6 | 6 | 7 | Fresh |
| Cinnamon | 4 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | For buns |
| Cardamom | 3 | 0 | 1 | 2 | 3 | 3 | 4 | 5 | 6 | 6 | 7 | Freshly ground |
| Vanilla | 5 | 1 | 2 | 3 | 5 | 6 | 7 | 8 | 10 | 11 | 12 | Brioche |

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
