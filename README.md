# pi-py-repl

Persistent Python REPL skill and `pyxec` tool for [pi](https://github.com/mariozechner/pi-coding-agent).

Provides a persistent Python kernel (Jupyter-backed) you can execute code against across multiple calls.
State (variables, imports, DB connections) survives between invocations.

## Skills

| Skill | Description |
|-------|-------------|
| `py-repl` | Persistent Python kernel for interactive exploration, Django shell access, live data inspection |

## Tools

| Binary | Description |
|--------|-------------|
| `pyxec` | Start/exec/stop named Jupyter kernels |
| `pyxec-django` | Django-aware wrapper: validates manage.py, sets PYTHONPATH + DJANGO_SETTINGS_MODULE |

## Prerequisites

- [`uv`](https://docs.astral.sh/uv/) — manages `pyxec`'s own Python dependencies inline (no install step)
- `ipykernel` in your project environments: `uv add --dev ipykernel`

## Install

```bash
bash install.sh
```

This symlinks `~/bin/pyxec` and `~/bin/pyxec-django` to `bin/`.

**pi (native, skills only):**
```bash
pi install ~/pr/pi-py-repl
```

**Claude Code fallback (skills only):**
```bash
bash claude-install.sh
```

**Uninstall:**
```bash
bash install.sh --uninstall
bash claude-install.sh --uninstall
```
