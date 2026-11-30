# Changelog

## Unreleased

### Added

- `Solver#add_edit(expression)` edits an expression, such as a right edge
  `left + width`, through a variable it returns; `Solver#edit` accepts expressions too.
- `Solver#[](expression)` reads an expression's value in the solution.
- `Solver#add_edit(variable)` returns the variable.

### Fixed

- `add_edit` holds the variable at its current value until the first `suggest`; it
  pulled the variable towards 0 before.
- Coefficients far from 1 (`x * 1e-12 == 1`) were dropped as zero and made satisfiable
  constraints unsatisfiable; each constraint's row is now divided by its largest
  coefficient.
- NaN and infinite coefficients, constants, strength components and suggested values
  raise `ArgumentError` instead of corrupting the solver; dividing by zero raises
  `DivisionByZeroError`.
- Long sessions that keep replacing constraints and re-suggesting edits, such as a
  tiling layout rebuilt window by window, could make the simplex cycle forever or raise
  `InternalError` ("Objective function is unbounded", "Failed to find leaving row"). Pivots
  now skip pivot elements that are rounding noise, objective residue is zeroed, and when
  rounding still stalls the solver it rebuilds its tableau from its constraints and edits.

## 0.1.0 (2026-11-27)

First release.

### Solver

- Adds and removes constraints one at a time or in batches; a rejected constraint or
  failed batch leaves the solver unchanged.
- Edit variables with `add_edit`, `suggest`, `suggest(values)` and the `edit` block.
- `update` writes the solution into the variables and can yield the ones that changed;
  `solver[variable]` reads a value without writing it.
- `constraints`, `has?`, `has_edit?`, `reset` and `dump` for inspection.
- `UnsatisfiableConstraint#conflicts` and `Solver#explain` name the required
  constraints a rejected one conflicts with.
- Strengths are weighed level by level: no amount of weak violation outweighs a medium
  one.
- Tolerances scale with the magnitude of the constants in the solver.

### Constraints

- Built with `+ - * / == <= >=` on variables, terms, expressions and numbers; `!=` is
  a compile-time error.
- `Constraint#violated?` and readable `to_s` for constraints, expressions and
  strengths.

### Changed during development

- `Strength#value` is removed; `Strength#strong`, `#medium` and `#weak` return the
  components.
