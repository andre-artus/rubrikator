# Callouts

GitHub alerts:

> [!NOTE]
> Useful information that users should know, even when skimming content.

> [!TIP]
> Helpful advice for doing things better or more easily.

> [!IMPORTANT]
> Key information users need to know to achieve their goal.

> [!WARNING]
> Urgent info that needs immediate user attention to avoid problems.

> [!CAUTION]
> Advises about risks or negative outcomes of certain actions.

Obsidian callout with a custom title, a list and math inside:

> [!example] Working out $\frac{1}{4} + \frac{1}{6}$
> Find the common denominator:
>
> - $\frac{1}{4} = \frac{3}{12}$
> - $\frac{1}{6} = \frac{2}{12}$
>
> $$\frac{3}{12} + \frac{2}{12} = \frac{5}{12}$$

An ordinary quote stays a quote:

> Just a quote.

LaTeX tcolorbox (as written for Pandoc):

\begin{tcolorbox}[colback=lightgray!25, colframe=darkgray, width=\textwidth, boxrule=0.5pt, auto outer arc]
When working with decimals it is good to keep the result in decimal form
\end{tcolorbox}

\begin{tcolorbox}[title=shift decimal to the right,colback=lightgray!25, colframe=darkgray, width=\textwidth]
\begin{tikzpicture}[scale=2]
    \node at (0,0) {\huge $1\mathbf{.}2\mathit{0}$};
\end{tikzpicture}
\tcblower
shift the dot to the right until you get to a whole number. Keep track of the number of positions moved, in this case 2.
\end{tcolorbox}

\begin{tcolorbox}[title={Colours}, colback=blue!5, colframe=blue!60!black]
A blue box: `colback=blue!5`, `colframe=blue!60!black`.
\end{tcolorbox}
