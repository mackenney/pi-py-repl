# Step 01: Registry read/write primitives — atomic, field-preserving, versioned

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec (`specs/kernel-execution-lifecycle.spec.md`)
in `bin/pyxec`: budgeted execution, soft-cancel/hard-terminate escalation, detached
execution + reattach, and busy/idle status. Several of these require new per-kernel state
persisted in the registry (`~/.local/share/pyxec/<name>.json`), written concurrently by
multiple processes (the start daemon, its observer thread, detached drivers, CLI clients).

### Phase Context
Wave 0 — the foundation. Every later step reads or writes registry fields through the
helpers built here. Land it first, in isolation.

### This Step
Upgrade the registry from plain `write_text` of a 2-field dict to an atomic,
field-preserving, versioned store: a `_update_entry()` merge helper guarded by an advisory
`flock`, temp-file + `os.replace()` writes everywhere, a `schema: 2` marker, and tolerant
reads of legacy v1 entries (missing fields ⇒ capability absent, never a crash).

## Prerequisites
- None.

## Files to Read Before Starting
- `bin/pyxec` — the whole registry section: `REGISTRY_DIR` (line ~30), `_ensure_registry`,
  `_register` (lines ~37-40), `_unregister`, `_load_entry` (~49-53), `_list_entries`
  (~56-64), `_pid_alive`, `_resolve_kernel` (~75-101).
- `plans/pyxec-kernel-lifecycle/PROGRESS.md` — "Final registry schema (v2)" section
  (authoritative field list and ownership rules).

## Implementation

### Task 1: atomic write helper
Add near the registry helpers in `bin/pyxec`:

```python
import tempfile  # add to imports (fcntl too, see Task 2)

def _atomic_write_entry(name, entry):
    _ensure_registry()
    fd, tmp = tempfile.mkstemp(dir=str(REGISTRY_DIR), prefix=f".{name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(entry, f)
        os.replace(tmp, str(REGISTRY_DIR / f"{name}.json"))
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
```

The temp file MUST be in `REGISTRY_DIR` (same filesystem) so `os.replace` is atomic.

### Task 2: locked read-merge-replace helper
```python
import fcntl

def _update_entry(name, **fields):
    """Merge fields into the registry entry for `name`, atomically.

    Multiple processes write disjoint field sets to the same entry (daemon:
    exec_state*; detached driver: last_async_*). The flock serializes the
    read-merge-replace so concurrent writers cannot drop each other's fields.
    Locks a sidecar .lock file, NOT the json itself (os.replace swaps inodes,
    which would break locks held on the data file).
    """
    _ensure_registry()
    lock_path = REGISTRY_DIR / f"{name}.lock"
    with open(lock_path, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        entry = _load_entry(name) or {}
        entry.update(fields)
        _atomic_write_entry(name, entry)
```

### Task 3: schema v2 in `_register`
Change `_register` (bin/pyxec:37-40) to write the full v2 shape via `_atomic_write_entry`:

```python
def _register(name, connection_file, pid):
    entry = {
        "schema": 2,
        "connection_file": connection_file,
        "pid": pid,
        "kernel_pid": None,
        "kernel_pgid": None,
        "exec_state": None,
        "exec_state_msg_id": None,
        "exec_state_ts": None,
        "last_async_msg_id": None,
        "last_async_output_file": None,
        "last_async_state": None,
        "last_async_submitted_at": None,
    }
    _atomic_write_entry(name, entry)
```

`pid` keeps its v1 name and meaning (the daemon pid). Do NOT rename it — `_pid_alive(entry["pid"])`,
`_resolve_kernel`, and `stop` all read it.

### Task 4: tolerant reads
- `_load_entry` (bin/pyxec:49-53): on `json.JSONDecodeError` retry the read once (torn-read
  belt-and-suspenders), then return `None` if still invalid. Missing keys are NOT filled in
  here — readers must use `entry.get(...)`.
- `_unregister`: also unlink the `{name}.lock` sidecar if present (best-effort).
- Grep the file for every `entry["..."]` subscript and confirm each key accessed is one of
  the v1 keys (`connection_file`, `pid`); any access to a NEW field elsewhere in this plan
  must use `.get()`. In this step no other code changes.

## Acceptance Criteria

These must ALL pass before reporting complete. (Spec traceability: this step provisions the
persisted state required by invariants 9, 12, 14, 15 and the concurrency safety they imply;
tolerant v1 reads implement the spec's "absent, not degraded" rule, Known Limitations.)

- [ ] `python3 -c "import ast; ast.parse(open('bin/pyxec').read())"` exits 0.
- [ ] New-schema write: `bin/pyxec start -n t-step01` then
      `jq -e '.schema == 2 and .connection_file != null and .pid != null' ~/.local/share/pyxec/t-step01.json`
      exits 0.
- [ ] Merge preserves foreign fields:
      `python3 - <<'EOF'` (run from repo root)
      ```python
      import json, subprocess, sys, importlib.util, pathlib
      # load bin/pyxec as a module
      spec = importlib.util.spec_from_loader("pyxec", loader=None)
      src = pathlib.Path("bin/pyxec").read_text()
      mod = importlib.util.module_from_spec(spec); exec(compile(src, "pyxec", "exec"), mod.__dict__)
      mod._update_entry("t-step01", exec_state="busy")
      mod._update_entry("t-step01", last_async_msg_id="abc")
      e = mod._load_entry("t-step01")
      assert e["exec_state"] == "busy" and e["last_async_msg_id"] == "abc" and e["schema"] == 2, e
      print("OK")
      EOF
      ```
      prints `OK`.
- [ ] v1 tolerance: `echo '{"connection_file": "/tmp/x.json", "pid": 99999}' > ~/.local/share/pyxec/t-v1.json`
      then `bin/pyxec ls -a` exits 0 and lists `t-v1` without traceback; `rm -f ~/.local/share/pyxec/t-v1.json*`.
- [ ] No temp litter: `ls ~/.local/share/pyxec/ | grep -c '\.tmp$'` outputs `0`.
- [ ] Regression: `bin/pyxec exec t-step01 "print(40+2)"` prints `42`, exit 0.
- [ ] Cleanup: `bin/pyxec stop t-step01` exits 0.

## Reviewer Instructions
You are reviewing Step 01. Verify:
1. Run every acceptance command above verbatim; each must pass as stated.
2. Check `bin/pyxec`: `_update_entry` flocks a `.lock` sidecar (not the json file) around
   read-merge-replace; `_atomic_write_entry` uses `tempfile.mkstemp(dir=REGISTRY_DIR)` +
   `os.replace`.
3. Confirm `_register` writes `schema: 2` and keeps the `pid` key name.
4. Confirm no other behavior of `start`/`exec`/`stop`/`ls` changed in this step.

Report: "PASS" with each criterion confirmed, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-01: registry primitives" commit. v2 entries on disk remain readable
by old code (extra JSON keys are ignored by v1 readers).
