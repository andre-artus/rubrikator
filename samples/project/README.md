# Styled Project Sample (`rubrikator.css` + `macros.tex`)

Open this folder (`rubrikator samples\project`) to see how `rubrikator` discovers project-wide styling and LaTeX math macros automatically for every document under the opened folder.

## What this folder demonstrates

| File | Role |
|---|---|
| `rubrikator.css` | Project stylesheet: warm paper/dark slate palette, Cambria body serif, Segoe UI headings, and `:root` `--accent` / `--diagram-fill` variables forwarded into SVG diagrams |
| `macros.tex` | Project math macros (`\R`, `\vecb`, `\norm`, `\ip`, `\dv`, `\pdv`, `\Tr`, `\rank`, `\proj`, `\argmin`) available to every chapter without repeating YAML front matter |
| `diagram.svg` | Theme-aware SVG reading `var(--accent)` and `var(--diagram-fill)` from `rubrikator.css` (double-click to open the vector zoom lightbox) |
| [chapters/linear-algebra.md](chapters/linear-algebra.md) | Nested chapter inheriting both `../rubrikator.css` and `../macros.tex`, then layering front-matter `css:`, `macros:`, and `header-includes` |

## Project macros in action {#project-macros}

Using macros defined only in `macros.tex` (with zero YAML front matter in this file):

- Orthogonal projection of $\vecb{u} \in \R^n$ onto $\vecb{v} \neq \vecb{0}$:
  $$\proj_{\vecb{v}}(\vecb{u}) = \frac{\ip{\vecb{u}}{\vecb{v}}}{\norm{\vecb{v}}^2}\,\vecb{v}$$
- Least-squares objective and trace identity:
  $$\hat{\vecb{x}} = \argmin_{\vecb{x} \in \R^n} \norm{A\vecb{x} - \vecb{b}}^2, \qquad \Tr(A^\top A) = \sum_{i,j} A_{ij}^2, \qquad \rank(A) \le n$$
- Derivatives with optional order argument (`\dv[2]{f}{x}` and `\pdv{u}{t}`):
  $$\pdv{u}{t} = \alpha \dv[2]{u}{x}$$
- Quadrant disambiguated variant of $\tan^{-1}$. The angle is measured in radians and lies in $(-\pi,\pi]$. No package dependencies.

$$
  \atanTwo{y}{x} = \atanTwoCases{y}{x}
$$  

> Edit `rubrikator.css` or `macros.tex` while this page is open — `rubrikator` watches both files and reloads automatically.

## SVG receiving `:root` CSS variables {#svg-vars}

![Orthogonal projection diagram](diagram.svg)

Try switching light/dark mode (`--light` / `--dark`) or opening [Chapter 1: Linear Algebra](chapters/linear-algebra.md) to see front-matter `extra.css` re-theme both the page and the exact same SVG diagram to purple!
