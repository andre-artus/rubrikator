# Footnotes

The Basel problem[^basel] asks for the sum of the reciprocals of the squares. Euler[^euler]
solved it in 1734, and the answer, $\frac{\pi^2}{6}$, surprised everyone[^surprise].
Hover a number to preview its note; click it to jump there, then click ↩ to come back.

Pandoc's inline notes work too.^[An inline note is written right where it's used, like this.]
A reference to a note that isn't defined stays as text: [^missing].

## Second section

Euler again[^euler], with the same number as before. Notes can hold more than one paragraph,
code and lists[^long].

Inside code, references are left alone: `x[^basel]`.

```
array[^basel] in a code block is untouched
```

[^euler]: Leonhard Euler (1707–1783), Swiss mathematician.

[^basel]: Named after Basel, the hometown of Euler and of the Bernoulli family, who had
tried and failed to solve it.

[^surprise]: Nobody expected $\pi$ to show up in a sum of squares.

[^long]: This note has a first paragraph.

    And a second, indented by four spaces.

    - a list item
    - another

    ```
    code in a note
    ```

The end of the document.
