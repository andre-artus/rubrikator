---
title: Linear Algebra — Layered CSS & Macros
css: [../extra.css]
macros: [../extra-macros.tex]
header-includes: |
  \renewcommand{\vecb}[1]{\vec{#1}}
  \newcommand{\F}{\mathbb{F}}
---

# Chapter 1: Layered Stylesheets & Macros

This nested chapter sits inside `samples/project/chapters/`. When you open `samples\project` as a folder, `rubrikator` loads everything in ascending precedence order:

1. **Built-in theme** (light or dark)
2. **Project stylesheet & macros:** `../rubrikator.css` and `../macros.tex` (discovered automatically by walking up to the opened folder root)
3. **Front-matter files:** `css: [../extra.css]` (switches `--accent` to purple) and `macros: [../extra-macros.tex]` (adds `\Mat`, `\diag`, `\spanop`)
4. **Front-matter `header-includes`:** defines `\F` and overrides `\vecb` via `\renewcommand{\vecb}[1]{\vec{#1}}`

## Combined macros from all three layers {#layered-macros}

- From `../macros.tex`: $\R$, $\C$, $\ip{\cdot}{\cdot}$, $\norm{\cdot}$, $\Tr$, $\proj$
- From `../extra-macros.tex`: $A \in \Mat{m}{n}$, $\diag(\lambda_1, \dots, \lambda_n)$, $\spanop\{\vecb{v}_1, \dots, \vecb{v}_k\}$
- From `header-includes`: field $\F \in \{\R, \C\}$ and overridden arrow vector $\vecb{u}$:

$$\ip{\vecb{u}}{\vecb{v}} = \Tr(\vecb{u}\vecb{v}^\top), \qquad A = Q\,\diag(\lambda_1, \dots, \lambda_n)\,Q^\top \in \Mat{n}{n}$$

## Same SVG, re-themed by `extra.css`

![Orthogonal projection diagram re-themed by extra.css](../diagram.svg)

Back to [Project Overview](../README.md#project-macros).
