# Skill Description Spec — pi-py-repl

## Purpose

This document defines the expected format, length, and content criteria for the
`description` frontmatter field of the `py-repl` skill. Apply these rules when
updating `skills/py-repl/SKILL.md`.

## Format

Single inline string (no YAML block scalar). No line breaks.

```yaml
description: <session type and tooling>. <persistence semantics as feature>. <use cases>.
```

## Length

- **Target:** 150–220 characters
- **Hard limit:** 1024 characters (spec max)
- **Never exceed 280 characters.** This is a single-purpose REPL wrapper.

## Content Criteria

### Include

- **Session type** — "persistent Python REPL" conveys the stateful nature that
  distinguishes this from bare `bash` Python invocations.
- **Underlying tooling** — `pyxec` and Jupyter kernels, so the user knows what
  they're connecting to.
- **Persistence as a feature** — state (imports, variables, connections) persists
  across executions. Frame this positively as a capability, not as a warning.
  The full behavioral note ("never re-import what was already set") belongs in
  the skill body.
- **Key use cases** — interactive exploration, Django shell access, live data
  inspection. These differentiate the skill from `bash` for Python tasks.

### Exclude

- **Runtime warnings in the description.** "IMPORTANT: state persists across ALL
  exec calls — never re-import or redefine..." is a behavioral instruction. It
  belongs in the body's ## Usage or ## Behavior section, not in the frontmatter
  description that the model reads before deciding to activate the skill.
- **Trigger phrase lists.** Do not list "python repl, start a kernel, django
  shell, interactive python, run python, persistent python, ..." — users invoke
  by name (`skill:py-repl`). 11-item lists are pure noise.
- **Redundant closing sentences.** Do not repeat the opening in different words
  ("Use when you need to run Python code interactively with preserved state...").

## Example

**Good:**
```yaml
description: Persistent Python REPL via pyxec and Jupyter kernels. State (imports,
  variables, connections) persists across executions — suited for interactive
  exploration, Django shell access, and live data inspection.
```

**Poor — runtime warning in description, trigger list, redundant close:**
```yaml
description: "Persistent Python REPL using pyxec and Jupyter kernels. IMPORTANT:
  state (imports, variables, connections) persists across ALL exec calls — never
  re-import or redefine what was already set in a previous exec. Trigger phrases:
  python repl, start a kernel, django shell, interactive python, run python.
  Use when you need to run Python code interactively with preserved state."
```
