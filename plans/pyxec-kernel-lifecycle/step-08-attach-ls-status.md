# Step 08: `pyxec attach`, `ls` busy/idle column, absent-capability gating

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec in `bin/pyxec` (see
`plans/pyxec-kernel-lifecycle/PROGRESS.md`).

### Phase Context
Wave 7 — the read-side surface over the state built in steps 01-07: reattach to the most
recent detached execution without having retained its handle (invariant 12), and a status
query that distinguishes busy from idle, never conflating it with process liveness
(invariants 14-15), reporting capabilities as absent (not degraded) when their backing
state is missing (v1 entries, dead daemon).

### This Step
Add a `pyxec attach` command (pure file read — NEVER a fresh iopub subscription, which
would reintroduce the slow-joiner gap invariant 11 forbids) and extend `pyxec ls` with a
busy/idle column, with staleness gating.

## Prerequisites
- Step 01 (tolerant reads), Step 06 (`exec_state*` populated), Step 07 (`last_async_*`
  populated and `.out` files produced).

## Files to Read Before Starting
- `bin/pyxec` — `ls` command (lines ~403-423), `_resolve_kernel`, `_entry_for_cf`.
- `bin/pyxec-django` line 137: `pyxec ls -a 2>/dev/null | grep "^${NAME}\t" | grep -q dead`
  — the HARD compatibility constraint on `ls` output format.

## Implementation

### Task 1: staleness-gated status reader
```python
def _read_exec_state(entry):
    """busy/idle from daemon-maintained fields; 'unknown' when the backing
    state is absent or untrustworthy (v1 entry, daemon dead). Spec: absent
    capability, not a degraded guess."""
    state = entry.get("exec_state")
    if state not in ("busy", "idle"):
        return "unknown"
    if not _pid_alive(entry.get("pid", -1)):
        return "unknown"   # observer is dead; last cached value is untrustworthy
    return state
```

### Task 2: `ls` column — append-only
In `ls`, change the output line to append the state as a FINAL tab-separated column:

```python
click.echo(f"{name}\tpid={pid}\t{status}\t{entry['connection_file']}\t{_read_exec_state(entry)}")
```

Constraint: `bin/pyxec-django` greps `^${NAME}\t` and `dead` anywhere in the line — the
existing columns MUST keep their order and the new column MUST be appended at the end.
Do not rename the `running`/`dead` liveness column values.

### Task 3: `pyxec attach`
New command:

```python
@cli.command()
@click.argument("kernel", required=False, default=None)
@click.option("--follow", "-f", is_flag=True, help="Keep reading as output is appended (tail -f).")
def attach(kernel, follow):
    """Show output of the most recent detached execution."""
    cf = _resolve_kernel(kernel)
    kname, entry = _entry_for_cf(cf)
    if entry is None or not entry.get("last_async_output_file"):
        raise click.ClickException(
            "No detached execution recorded for this kernel. "
            "Submit one with: pyxec exec --detach ...")
    out_path = entry["last_async_output_file"]
    if not os.path.exists(out_path):
        raise click.ClickException(f"Recorded output file missing: {out_path}")
    state = entry.get("last_async_state") or "unknown"
    click.echo(f"msg_id={entry.get('last_async_msg_id')} state={state}", err=True)
    with open(out_path) as f:
        ...  # print existing content; if --follow and state == "running",
             # poll the registry + file (0.5s cadence) until last_async_state
             # leaves "running", printing appended content as it arrives
```

`attach` reads ONLY the registry and the output file — no ZMQ client, no channels.

## Acceptance Criteria

- [ ] Invariant 12 (reattach without retained handle):
      ```bash
      bin/pyxec start -n t-step08
      bin/pyxec exec --detach t-step08 'print("hello-detached")' >/dev/null 2>&1
      sleep 3
      bin/pyxec attach t-step08 | grep -q hello-detached && echo REATTACHED
      ```
      prints `REATTACHED` — note the attach call passed no msg_id/path.
- [ ] Attach reports state metadata: `bin/pyxec attach t-step08 2>&1 >/dev/null | grep -qE "state=(done|idle)" && echo STATE-OK` prints `STATE-OK`.
- [ ] Invariant 15 (busy/idle distinct from liveness in `ls`):
      ```bash
      bin/pyxec exec --detach t-step08 "import time; time.sleep(8)" >/dev/null 2>&1
      sleep 3; bin/pyxec ls | grep "^t-step08	" | grep -q "	busy$" && echo LS-BUSY
      sleep 8; bin/pyxec ls | grep "^t-step08	" | grep -q "	idle$" && echo LS-IDLE
      ```
      prints `LS-BUSY` then `LS-IDLE`; the `running` liveness column is present and
      unchanged in both lines.
- [ ] Absent-not-degraded (v1 entry / dead-daemon gating): the `ls -a` half of this test
      MUST use a **dead** pid (v1 registry entries with no live daemon are the only way
      `unknown` is exercised via the pid-liveness gate in `_read_exec_state`), but `attach`
      MUST be tested separately against a **live**-daemon v1 entry, because `attach`
      resolves the kernel via `_resolve_kernel` first, which already raises its own
      pre-existing "Kernel '<name>' is dead (pid ... gone). Cleaned up." error for a dead
      pid — before `attach`'s own "No detached execution recorded" message is ever reached.
      Conflating both checks into one dead-pid entry is not observable as written; use two
      separate fixtures:
      ```bash
      echo '{"connection_file": "/tmp/x.json", "pid": 99999}' > ~/.local/share/pyxec/t-v1.json
      bin/pyxec ls -a | grep "^t-v1	" | grep -q "unknown$" && echo GATED
      rm -f ~/.local/share/pyxec/t-v1.json*
      ```
      prints `GATED` (no fabricated busy/idle for a dead-daemon entry), and separately:
      ```bash
      bin/pyxec start -n t-v1live
      python3 -c "
      import json, os
      p = os.path.expanduser('~/.local/share/pyxec/t-v1live.json')
      e = json.load(open(p))
      json.dump({'connection_file': e['connection_file'], 'pid': e['pid']}, open(p, 'w'))
      "
      bin/pyxec ls -a | grep "^t-v1live	" | grep -q "unknown$" && echo LIVE-GATED
      bin/pyxec attach t-v1live 2>&1 | grep -q "No detached execution recorded" && echo NO-ASYNC
      bin/pyxec stop t-v1live
      ```
      prints `LIVE-GATED` (v1 entry with a live daemon still correctly reports `unknown`,
      not a fabricated guess — this is the actual invariant-14/15 case: a real, currently-
      running legacy-schema kernel) and `NO-ASYNC` (attach's own absent-capability message,
      reached because the daemon is alive and `_resolve_kernel` does not short-circuit).
- [ ] pyxec-django compatibility: with `t-step08` running,
      `NAME=t-step08; bin/pyxec ls -a | grep "^${NAME}	" | grep -q dead; echo "match=$?"`
      prints `match=1` (alive ⇒ no dead-match), and after `bin/pyxec stop t-step08` the
      overall `ls` output format still passes:
      `bin/pyxec ls -a; echo "exit=$?"` prints `exit=0`.
- [ ] `attach --follow` terminates: submit a 5s detached exec, run
      `timeout 20 bin/pyxec attach -f t-step08x` (fresh kernel) — it prints the output and
      exits 0 on its own (before the timeout) once state leaves `running`.
      Cleanup: `bin/pyxec stop t-step08x`.

## Reviewer Instructions
You are reviewing Step 08. Verify:
1. Run all acceptance commands verbatim.
2. Confirm `attach` opens no ZMQ channels (grep the command body: no
   `BlockingKernelClient`, no `start_channels`).
3. Confirm the `ls` line keeps `name\tpid=\tstatus\tconnection_file` prefix order with the
   state appended last (pyxec-django's grep contract).
4. Confirm `_read_exec_state` returns `unknown` when the daemon pid is dead even if
   `exec_state` says `busy` (simulate: edit a test entry's pid to 99999).

Report: "PASS" per criterion, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-08: attach + ls status" commit. Steps 01-07 remain functional
(detached output files are still written; only the convenience readers disappear).
