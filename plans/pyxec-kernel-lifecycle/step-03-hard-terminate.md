# Step 03: `_hard_terminate()` + fix the inert `pyxec stop` path (Incident 2)

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec in `bin/pyxec` (see
`plans/pyxec-kernel-lifecycle/PROGRESS.md`).

### Phase Context
Wave 2. The escalation loop (step-04) and the detached driver (step-07) both end in a call
to hard-terminate. This step builds that single seam and simultaneously fixes a known,
field-observed defect: `pyxec stop <connection-file>` reports success while leaving the
ipykernel process alive.

### This Step
Why the defect exists: `stop`'s bare-connection-file path (bin/pyxec:340-343) builds
`jupyter_client.KernelManager(connection_file=cf)` and calls `shutdown_kernel(now=True)`.
A manager built from a connection file alone has **no provisioner**, so `has_kernel` is
False and both `shutdown_kernel` and `interrupt_kernel` silently do nothing. The ONLY
sound in-repo kill path is `pyxec stop <name>`'s `os.kill(daemon_pid, SIGTERM)`
(bin/pyxec:331), which lands in the daemon's own SIGTERM handler where `km` *does* hold a
live provisioner (bin/pyxec:246-252).

This step adds `_hard_terminate(name, entry)`: SIGTERM the daemon (primary), verify the
kernel process actually died using the pid persisted by step-02, and escalate to
`os.killpg(kernel_pgid, SIGKILL)` if not. `stop` is re-pointed at it.

## Prerequisites
- Step 01 complete (registry helpers).
- Step 02 complete (reason: `kernel_pid`/`kernel_pgid` fields must be populated for the
  fallback and for death verification).

## Files to Read Before Starting
- `bin/pyxec` — `stop` command (lines ~314-349), `_shutdown` handler in `_run_kernel`
  (~246-252), `_pid_alive` (~67-72), `_list_entries`.

## Implementation

### Task 1: `_hard_terminate`
Add module-level constant `HARD_KILL_WAIT_S = 3` and:

```python
import time

def _hard_terminate(name, entry):
    """Unconditionally destroy the kernel session. DESTROYS ALL SESSION STATE.

    Primary: SIGTERM the daemon (entry['pid']) — its handler runs a working
    km.shutdown_kernel(now=True) (it holds the live provisioner). Fallback:
    SIGKILL the kernel's own process group directly, using the pid/pgid
    persisted at start. Do NOT use KernelManager(connection_file=...) here:
    without a provisioner its shutdown_kernel() is inert (root cause of the
    old stop bug).

    Returns a short string describing which path succeeded.
    """
    daemon_pid = entry.get("pid")
    kernel_pid = entry.get("kernel_pid")
    kernel_pgid = entry.get("kernel_pgid")

    if daemon_pid and _pid_alive(daemon_pid):
        try:
            os.kill(daemon_pid, signal.SIGTERM)
        except OSError:
            pass
        deadline = time.monotonic() + HARD_KILL_WAIT_S
        while time.monotonic() < deadline:
            if kernel_pid is None or not _pid_alive(kernel_pid):
                _unregister(name)
                return "daemon-shutdown"
            time.sleep(0.1)

    if kernel_pid is not None and _pid_alive(kernel_pid):
        try:
            if kernel_pgid and kernel_pgid != os.getpgid(0):
                os.killpg(kernel_pgid, signal.SIGKILL)
            else:
                os.kill(kernel_pid, signal.SIGKILL)
        except OSError:
            pass

    _unregister(name)
    if kernel_pid is not None and _pid_alive(kernel_pid):
        return "failed"
    return "killed"
```

Notes:
- The `kernel_pgid != os.getpgid(0)` guard prevents group-killing our own process group if
  the kernel was not detached into its own group under some launch configuration.
- If `kernel_pid` is absent (v1 entry), the daemon path still works when the daemon is
  alive; otherwise return "failed" — callers report hard-terminate unavailable (spec:
  absent, not degraded).

### Task 2: fix `stop`
Rework the `stop` command (bin/pyxec:314-349):
- Named-entry path (`entry` found): replace the plain `os.kill(entry["pid"], SIGTERM)` +
  `_unregister` with `_hard_terminate(kernel, entry)` and echo which path ran, e.g.
  `Kernel 'x' stopped (daemon-shutdown).`
- Bare-connection-file path: after `cf = _resolve_kernel(kernel)`, find the registry entry
  whose `connection_file == cf` (same match loop as bin/pyxec:345-347) and call
  `_hard_terminate(matched_name, entry)`. **Delete** the
  `KernelManager(connection_file=cf).shutdown_kernel(now=True)` block entirely. If no
  registry entry matches the connection file, raise a `click.ClickException` explaining
  the kernel is not registered and cannot be stopped by connection file alone.
- If `_hard_terminate` returns `"failed"`, exit non-zero with a clear message.

## Acceptance Criteria

(Spec traceability: invariants 9 — hard-terminate required capability; 10 — in-progress
execution stops, state destroyed, caller learns it. Defect fix: session-hang-research.md
Incident 2 regression.)

- [ ] Incident-2 regression (the previously broken path): run
      ```bash
      bin/pyxec start -n t-step03
      KPID=$(jq -r .kernel_pid ~/.local/share/pyxec/t-step03.json)
      CF=$(jq -r .connection_file ~/.local/share/pyxec/t-step03.json)
      bin/pyxec stop "$CF"
      sleep 1; ! kill -0 "$KPID" 2>/dev/null && echo KERNEL-DEAD
      ```
      prints `KERNEL-DEAD` (kernel process actually gone, not just reported stopped).
- [ ] Named stop still works and verifies death:
      `bin/pyxec start -n t-step03b; KPID=$(jq -r .kernel_pid ~/.local/share/pyxec/t-step03b.json); bin/pyxec stop t-step03b; sleep 1; ! kill -0 "$KPID" 2>/dev/null && echo KERNEL-DEAD` prints `KERNEL-DEAD`.
- [ ] Registry cleaned: `test ! -f ~/.local/share/pyxec/t-step03.json && test ! -f ~/.local/share/pyxec/t-step03b.json` exits 0.
- [ ] Fallback path (wedged daemon simulation):
      ```bash
      bin/pyxec start -n t-step03c
      DPID=$(jq -r .pid ~/.local/share/pyxec/t-step03c.json)
      KPID=$(jq -r .kernel_pid ~/.local/share/pyxec/t-step03c.json)
      kill -STOP "$DPID"            # daemon can't service SIGTERM
      bin/pyxec stop t-step03c      # must fall through to pgid SIGKILL
      sleep 1
      STATE=$(ps -o stat= -p "$KPID" 2>/dev/null | tr -d ' ')
      { [ -z "$STATE" ] || [ "${STATE:0:1}" = "Z" ]; } && echo KERNEL-DEAD
      kill -KILL "$DPID" 2>/dev/null || true   # cleanup stopped daemon
      ```
      prints `KERNEL-DEAD` and `bin/pyxec stop` exited 0. (Expect ~3s pause: HARD_KILL_WAIT_S.)

      **Note on this check:** while `$DPID` (the daemon, the kernel's OS parent) remains
      `SIGSTOP`'d, a successfully-`SIGKILL`'d kernel cannot be reaped and lingers as an
      unreaped zombie (state `Z`) until the daemon is killed/resumed and reaped by init.
      Plain `kill -0 "$KPID"` reports **true** (alive) against a zombie — it only detects
      "no such PID", not "zombie" — so a naive `! kill -0` check here would spuriously
      report `KERNEL-DEAD` as absent even though `_hard_terminate` already succeeded
      (returned `"killed"`) and the OS process was actually terminated. The check above
      (via `ps -o stat=`, matching the same zombie-aware semantics as the fixed
      `_pid_alive` in Task 1) is the correct liveness test for this specific
      still-stopped-parent scenario; it is not a change to `_hard_terminate`'s behavior,
      only to how the test observes the outcome.
- [ ] No `KernelManager(connection_file=` construction remains in the `stop` command:
      `grep -n "KernelManager(connection_file" bin/pyxec` shows no match inside `stop`.

## Reviewer Instructions
You are reviewing Step 03. Verify:
1. Run all acceptance commands verbatim (including the SIGSTOP fallback test).
2. Check `_hard_terminate` never constructs a `KernelManager` and guards
   `os.killpg` against the caller's own pgid.
3. Check both `stop` paths route through `_hard_terminate` and the inert
   `shutdown_kernel` block is deleted.
4. Confirm no leftover test kernels/processes: `pgrep -af ipykernel_launcher` shows none
   from `t-step03*`.

Report: "PASS" per criterion, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-03: hard-terminate" commit. This restores the old (broken but
known) `stop` behavior; steps 04+ must then be reverted too since they call
`_hard_terminate`.
