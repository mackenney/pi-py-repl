# Step 05: `exec` wiring — caller-signal soft-cancel + outcome reporting + escalation

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec in `bin/pyxec` (see
`plans/pyxec-kernel-lifecycle/PROGRESS.md`).

### Phase Context
Wave 4. Step-04 gave `_drain` the budget/escalation machinery but `exec_code` still passes
`on_hard_terminate=None` and discards the outcome. This step completes the foreground
contract: hard-terminate actually fires on grace expiry, the caller learns which outcome
occurred, and an externally cancelled `pyxec exec` process itself best-effort soft-cancels
before dying.

### This Step
Wire `exec_code` (bin/pyxec:352-400): resolve the registry entry alongside the connection
file, inject `_hard_terminate` as the drain callback, map `DrainOutcome.status` to stderr
messages + exit codes, and register SIGINT/SIGTERM handlers that send the control-channel
interrupt before exiting.

## Prerequisites
- Step 03 complete (`_hard_terminate`).
- Step 04 complete (`DrainOutcome`, `on_hard_terminate` param, `_soft_cancel`).

## Files to Read Before Starting
- `bin/pyxec` — `exec_code` (lines ~352-400), `_resolve_kernel` (~75-101),
  `_list_entries` (~56-64), `stop`'s connection-file→entry match loop (~345-347).

## Implementation

### Task 1: entry resolution helper
`_resolve_kernel` returns only the connection-file string; the hard-terminate callback
needs the entry (daemon pid, kernel pid/pgid) and its name. Add:

```python
def _entry_for_cf(cf):
    """Return (name, entry) for the registry entry whose connection_file == cf,
    or (None, None). Same match rule stop already uses."""
    for name, entry in _list_entries().items():
        if entry.get("connection_file") == cf:
            return name, entry
    return None, None
```

### Task 2: wire the drain call
In `exec_code`, after `cf = _resolve_kernel(...)`:

```python
kname, kentry = _entry_for_cf(cf)
on_ht = (lambda: _hard_terminate(kname, kentry)) if kentry else None
```

Replace the drain call with `outcome = _drain(client, msg_id, on_hard_terminate=on_ht)`.
(When the kernel was addressed by a bare connection file with no registry entry,
escalation-to-hard-terminate is unavailable; `_drain` then returns "interrupted" after
grace — spec invariant 7's documented-unavailable boundary.)

### Task 3: outcome reporting (invariant 10)
After the existing `finally: client.stop_channels()`:

```python
if outcome.status == "interrupted":
    click.echo(
        f"Execution exceeded {DEFAULT_TOTAL_BUDGET_S}s budget; soft-cancel sent, "
        "kernel returned to idle. Session state preserved.", err=True)
    sys.exit(1)
if outcome.status == "hard_terminated":
    click.echo(
        f"Execution did not stop within the {GRACE_PERIOD_S}s grace period after "
        "soft-cancel; kernel HARD-TERMINATED. ALL SESSION STATE DESTROYED "
        "(variables, imports, open resources). Restart with: pyxec start", err=True)
    sys.exit(1)
if outcome.had_error:
    sys.exit(1)
```

### Task 4: caller-side SIGINT/SIGTERM handler (invariant 3)
Immediately after `msg_id = client.execute(code)`:

```python
def _caller_cancel(signum, frame):
    try:
        _soft_cancel(client)     # best-effort; never block exit
    except Exception:
        pass
    raise KeyboardInterrupt

old_int = signal.signal(signal.SIGINT, _caller_cancel)
old_term = signal.signal(signal.SIGTERM, _caller_cancel)
```

Wrap the drain in `try/except KeyboardInterrupt` → echo
`"Cancelled; soft-cancel sent to kernel (session state preserved)."` to stderr and
`sys.exit(130)`. Restore `old_int`/`old_term` in the `finally` (before `stop_channels()`).
The handler does NOT wait a grace period or escalate — the process is being torn down;
this is the spec's "best-effort basis bounded by the same signal-handling constraints"
(invariant 3). It also must NOT call `stop_channels()` itself (the `finally` does).

## Acceptance Criteria

- [ ] Invariant 9/10 (hard-terminate on non-cooperative code + caller learns it):
      ```bash
      bin/pyxec start -n t-step05
      KPID=$(jq -r .kernel_pid ~/.local/share/pyxec/t-step05.json)
      bin/pyxec exec t-step05 'import signal, time
      signal.signal(signal.SIGINT, signal.SIG_IGN)
      time.sleep(120)' 2>/tmp/t05.err; echo "exit=$?"
      grep -q "HARD-TERMINATED" /tmp/t05.err && echo REPORTED
      sleep 1; ! kill -0 "$KPID" 2>/dev/null && echo KERNEL-DEAD
      ```
      prints `exit=1`, `REPORTED`, `KERNEL-DEAD`, and total runtime is ~25-32s
      (20 budget + 5 grace + kill wait).
- [ ] Invariant 10 (post-fact discoverability): after the previous test,
      `bin/pyxec ls` does NOT list `t-step05` (registry entry removed by hard-terminate).
- [ ] Invariant 10 (interrupted ≠ hard_terminated messaging):
      `bin/pyxec start -n t-step05b; bin/pyxec exec t-step05b "import time; time.sleep(60)" 2>&1 | grep -q "state preserved" && echo SOFT` prints `SOFT`
      (cooperative sleep → interrupted, distinct message, kernel survives:
      `bin/pyxec exec t-step05b "print('alive')"` prints `alive`).
- [ ] Invariant 3 (external cancellation of the invoking process):
      ```bash
      bin/pyxec exec t-step05b "import time; time.sleep(60)" & P=$!
      sleep 3; kill -TERM $P; wait $P; echo "exit=$?"
      bin/pyxec exec t-step05b "print('still-alive')"
      ```
      exec exits promptly (well before 60s) with `exit=130`, and `still-alive` prints —
      i.e. the kernel received the soft-cancel (it is idle again, not stuck busy: the
      follow-up exec returns immediately rather than queueing for ~57s. Verify with
      `time`: the follow-up completes in < 5s).
- [ ] Normal path regression: `bin/pyxec exec t-step05b "print(1+1)"` prints `2`, exit 0;
      `bin/pyxec exec t-step05b "raise ValueError('x')"` exits 1 with traceback on stderr.
- [ ] Cleanup: `bin/pyxec stop t-step05b` exits 0; `pgrep -af ipykernel_launcher` shows no
      `t-step05*` leftovers.

## Reviewer Instructions
You are reviewing Step 05. Verify:
1. Run all acceptance commands verbatim, timing the hard-terminate case.
2. Confirm the signal handler only sends the control-channel interrupt + raises
   KeyboardInterrupt (no grace wait, no stop_channels inside the handler), and original
   handlers are restored in `finally`.
3. Confirm `exec_code` contains no `KernelManager` usage.
4. Confirm the three outcome messages are distinct and the hard-terminate one names the
   state loss (invariant 10).

Report: "PASS" per criterion, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-05: exec wiring" commit (budget/soft-cancel from step-04 remain,
without hard-terminate escalation or signal handling).
