---
name: py-repl
description: Persistent Python REPL via pyxec and Jupyter kernels. State (imports, variables, connections) persists across executions — suited for interactive exploration, Django shell access, and live data inspection.
user_invocable: true
---

# Persistent Python REPL (pyxec)

## Purpose

Provides a persistent Python kernel you can execute code against across multiple bash calls. State (variables, imports, DB connections) survives between invocations. Built on Jupyter's kernel protocol via `~/bin/pyxec`.

Kernels are registered by name and auto-discovered — no need to pass connection file paths around.

## State Persistence — Read This First

> ⚠️ **Every `pyxec exec` call runs in the same kernel namespace.** Imports, variables, functions, and database connections from previous calls are still alive. Treat each exec like the next cell in a Jupyter notebook — not a new script. Never re-import a module or redefine a variable that already exists in the kernel.

```bash
# ✅ Import once — subsequent execs reuse it
pyxec exec "import pandas as pd; df = pd.read_csv('data.csv')"
pyxec exec "df.describe()"            # pd and df are still in scope
pyxec exec "df.groupby('col').size()" # no re-import needed

# ❌ Never do this — redundant and obscures intent
pyxec exec "import pandas as pd; df = pd.read_csv('data.csv'); df.describe()"
pyxec exec "import pandas as pd; df = pd.read_csv('data.csv'); df.groupby('col').size()"
```

## When to Use

- Running exploratory Python code where state must persist across calls
- Inspecting Django models, querysets, or live database data
- Iterative data analysis or debugging
- Any time you'd reach for `python3 -c` but need to build up state incrementally
- When the user asks to "open a python shell", "start a repl", "inspect the data", "django shell"

**Do NOT use when:**
- A single stateless `python3 -c '...'` suffices
- Running tests (use pytest/test runners)
- The user explicitly wants a script file, not interactive exploration

## Prerequisites

- `~/bin/pyxec` must exist and be executable
- `uv` must be installed (manages pyxec's own dependencies automatically)
- For project kernels: `ipykernel` must be installed in the target environment

## CLI Reference

```
pyxec --help              # Show all commands
pyxec start --help        # Start command options
pyxec exec --help         # Exec command options
pyxec stop --help         # Stop command options
pyxec ls --help           # List command options
pyxec attach --help       # Attach command options
```

| Command | Purpose |
|---------|---------|
| `pyxec start [-n name] [--cmd '...'] [--setup '...']` | Boot a named kernel (daemonizes automatically) |
| `pyxec exec [name] <code>` | Execute code (auto-selects if one kernel running) |
| `pyxec exec --detach [name] <code>` | Submit code and return immediately; output captured for later `pyxec attach` |
| `pyxec stop [name]` | Shut down a kernel (auto-selects if one kernel running) |
| `pyxec ls [-a]` | List registered kernels and their status (includes busy/idle) |
| `pyxec attach [name] [-f/--follow]` | Show output of the most recent detached execution; `--follow` tails it live |

| Option (start) | Purpose |
|-----------------|---------|
| `-n, --name` | Kernel name. Defaults to git repo or cwd directory name. |
| `--cmd '<command>'` | Override kernel launch command (`-f` appended automatically) |
| `--setup '<code>'` | Run initialization code once after kernel boots |
| `-f, --foreground` | Run in foreground instead of daemonizing (for debugging) |

## Workflow

### Step 1: Check for Running Kernels

```bash
pyxec ls
```

This shows all registered kernels with name, pid, status, connection file, and current busy/idle state. Dead kernels are auto-cleaned from the registry.

### Step 2: Start a Kernel

`pyxec start` daemonizes automatically — no `&` or `sleep` needed. It blocks until the kernel is ready, prints the status, then returns.

**Plain Python kernel:**

```bash
pyxec start
```

**Named kernel:**

```bash
pyxec start -n myproject
```

**Project kernel with uv:**

```bash
cd /path/to/project
pyxec start --cmd 'uv run python -m ipykernel_launcher'
```

**Project kernel with poetry:**

```bash
cd /path/to/project
pyxec start --cmd 'poetry run python -m ipykernel_launcher'
```

**Django kernel — use `pyxec-django` (see Django section below).**

Verify the kernel started:

```bash
pyxec exec "print('kernel alive')"
```

If start fails silently, use `--foreground` / `-f` to see the error output directly.

### Step 3: Execute Code

If only one kernel is running, the name is optional:

```bash
pyxec exec "x = 42"
pyxec exec "print(x * 2)"
```

With multiple kernels, specify the name:

```bash
pyxec exec myproject "x = 42"
pyxec exec django "User.objects.count()"
```

Multiline code — use heredoc (preferred over inline strings):

```bash
pyxec exec <<'EOF'
import os
for k, v in sorted(os.environ.items()):
    if 'DB' in k:
        print(f'{k}={v}')
EOF
```

With a named kernel:
```bash
pyxec exec myproject <<'EOF'
import os
for k, v in sorted(os.environ.items()):
    if 'DB' in k:
        print(f'{k}={v}')
EOF
```

Expression results (no `print()` needed):

```bash
pyxec exec "User.objects.filter(is_active=True).count()"
```

**State persists between calls** — see [State Persistence — Read This First](#state-persistence--read-this-first) above.

### Step 4: Stop a Kernel

Auto-select (if only one running):

```bash
pyxec stop
```

By name:

```bash
pyxec stop myproject
```

### Step 5: Restart a Kernel

```bash
pyxec stop myproject
# Then repeat Step 2
```

## Django Kernels (`pyxec-django`)

`~/bin/pyxec-django` is a wrapper that handles all Django-specific setup. It validates preconditions before starting and fails with a clear message if something is missing.

### What it checks

1. `manage.py` exists in the project directory
2. `DJANGO_SETTINGS_MODULE` can be extracted from `manage.py`
3. A `.venv/bin/python` exists (walks up from project dir to find it)
4. `ipykernel` is installed in that venv
5. The env file exists (if `-e` was passed)
6. The settings module's top-level package is importable with the configured `PYTHONPATH`

### What it configures

- `PYTHONPATH` — set to the project directory so Django apps are importable
- `DJANGO_SETTINGS_MODULE` — extracted from `manage.py`
- `DJANGO_ALLOW_ASYNC_UNSAFE=1` — required because ipykernel runs an async event loop
- Env file variables (if `-e` was passed)
- Working directory set to the project directory

### Usage

```
pyxec-django [OPTIONS] [PROJECT_DIR]

Options:
  -n, --name NAME      Kernel name (default: directory basename)
  -e, --env FILE       Env file to source before launching the kernel
  -f, --foreground     Run kernel in foreground (for debugging)
```

### Examples

```bash
# From within the Django project directory
pyxec-django

# Point to a specific project
pyxec-django /path/to/apps/myapp

# With an env file (for DB tunnels, secrets, etc.)
pyxec-django -e .env-remote-shell

# Named kernel with env file
pyxec-django -n myapp -e /path/to/.env-remote-shell /path/to/apps/myapp
```

### Read-only mode (default)

All Django kernels start in read-only mode by default. The PostgreSQL connection is configured with `default_transaction_read_only=on` — any attempt to write will raise `InternalError: cannot execute UPDATE in a read-only transaction`.

To enable writes, pass `--write-access`:

```bash
pyxec-django --write-access -e .env-remote-shell /path/to/project
```

**⚠ Agents: you MUST confirm with the user before passing `--write-access`. Never enable write access unilaterally.**

### Typical Django workflow

```bash
# Start the kernel
pyxec-django -e .env-remote-shell /path/to/apps/myapp

# Import once — ExternalProject stays in scope for all subsequent execs
pyxec exec "from myapp.models import MyModel"

# State persists: no re-import needed for any of the calls below
pyxec exec "MyModel.objects.count()"
pyxec exec "MyModel.objects.filter(status='active').values_list('name', flat=True)[:10]"

# Still no re-import — connection and model are still alive in the kernel
pyxec exec <<'EOF'
from django.db import connection
with connection.cursor() as c:
    c.execute('SELECT count(*) FROM myapp_mymodel')
    print(c.fetchone())
EOF

# Done
pyxec stop
```

## Setting Up ipykernel in a Project

If `ipykernel` is not installed in the target environment, `--cmd` start will fail. Install it:

**uv projects:**
```bash
uv add --dev ipykernel
```

**poetry projects:**
```bash
poetry add --group dev ipykernel
```

**pip/venv:**
```bash
pip install ipykernel
```

## Troubleshooting

**Start fails silently (kernel dies immediately):**
Run in foreground to see the error:
```bash
pyxec start -f --cmd '/path/to/.venv/bin/python -m ipykernel_launcher'
# or for Django:
pyxec-django -f /path/to/project
```

**"No module named ipykernel":**
Install ipykernel in the target environment (see "Setting Up ipykernel" above).

**`--setup` code failed (warning printed):**
pyxec reports setup errors as warnings. The kernel is still running but may be in an incomplete state. Check the error, fix the cause, then `pyxec stop` and restart.

**Kernel reported as dead:**
The registry auto-cleans dead entries. Just start a new one.

**Django "No module named 'myapp'":**
The project directory isn't in `sys.path`. Use `pyxec-django` which sets `PYTHONPATH` automatically. If using `pyxec` directly, set `PYTHONPATH` in your wrapper script.

**Django "SynchronousOnlyOperation":**
ipykernel runs an async event loop. Set `DJANGO_ALLOW_ASYNC_UNSAFE=1`. `pyxec-django` does this automatically.

**"Multiple kernels running" error on exec:**
Specify the kernel name: `pyxec exec myproject "code"`.

## Best Practices

- Keep one kernel per project. The default name (git repo name) enforces this naturally.
- Use `--setup` for imports needed immediately at boot (e.g., Django models). All imports persist regardless of whether they come from `--setup` or a regular `exec` call.
- **Never re-import or redefine state already in the kernel.** Each exec is a continuation, not a new script.
- Foreground `pyxec exec` enforces a 20s total-duration budget: if execution is still running at 20s, a cooperative interrupt is sent, and if it hasn't returned to idle within a further 5s grace period, the kernel is hard-terminated (all session state lost). For work that genuinely needs longer than 20s, use `pyxec exec --detach` to submit it in the background and `pyxec attach [-f]` to read/tail its output later — detached executions run under the same budget/escalation contract, so genuinely long-running work should be chunked or structured to make periodic progress rather than relying on an unbounded single call.
- Clean up kernels when done — they hold memory and potentially DB connections.
- Use `pyxec ls` to audit running kernels before starting new ones.
- For Django projects, always use `pyxec-django` instead of configuring `pyxec` manually.
