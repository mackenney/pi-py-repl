# Step 02: Capture the kernel's real pid/pgid at start

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec in `bin/pyxec` (see
`plans/pyxec-kernel-lifecycle/PROGRESS.md`).

### Phase Context
Wave 1. Hard-terminate (step-03) needs a guaranteed way to kill the kernel OS process even
if the daemon is wedged. That requires the kernel's own pid/pgid — state that only exists
in the daemon's live `KernelManager` right after `start_kernel()` and is currently never
persisted (the registry `pid` is the *daemon's* pid, bin/pyxec:221).

### This Step
In `_run_kernel`, after `km.start_kernel()` (bin/pyxec:218), resolve the kernel subprocess
pid from the live provisioner, compute its pgid, and persist both via step-01's
`_update_entry`.

## Prerequisites
- Step 01 complete (reason: `_update_entry` must exist; `_register` writes schema v2).

## Files to Read Before Starting
- `bin/pyxec` — `_run_kernel` (lines ~191-253), especially `km.start_kernel()` and the
  `_register(name, cf, os.getpid())` call.
- `plans/pyxec-kernel-lifecycle/PROGRESS.md` — schema and field-ownership rules.

## Implementation

### Task 1: pid probe helper
The exact attribute holding the kernel pid varies across jupyter_client versions. Add:

```python
def _kernel_pid_from_km(km):
    """Resolve the kernel subprocess pid from a live, just-started KernelManager.

    Probes known accessors across jupyter_client versions. Fails loudly rather
    than persisting a wrong pid (a wrong pid would make hard-terminate kill the
    wrong process).
    """
    candidates = []
    prov = getattr(km, "provisioner", None)
    if prov is not None:
        candidates.append(getattr(prov, "pid", None))
        proc = getattr(prov, "process", None)
        if proc is not None:
            candidates.append(getattr(proc, "pid", None))
    kern = getattr(km, "kernel", None)
    if kern is not None:
        candidates.append(getattr(kern, "pid", None))
    for pid in candidates:
        if isinstance(pid, int) and pid > 0 and pid != os.getpid() and _pid_alive(pid):
            return pid
    raise RuntimeError("Could not determine kernel subprocess pid from KernelManager")
```

### Task 2: persist after start
In `_run_kernel`, immediately after the existing `_register(name, cf, os.getpid())`
(bin/pyxec:221), add:

```python
kernel_pid = _kernel_pid_from_km(km)
try:
    kernel_pgid = os.getpgid(kernel_pid)
except OSError:
    kernel_pgid = None
_update_entry(name, kernel_pid=kernel_pid, kernel_pgid=kernel_pgid)
```

If `_kernel_pid_from_km` raises, let the exception propagate (fail loudly at start; a
kernel we cannot hard-terminate violates invariant 9). Note: in daemon mode
stdout/stderr are already redirected to `<name>.log`, so the traceback lands there and the
parent's pipe read returns empty — acceptable.

## Acceptance Criteria

(Spec traceability: invariant 9 — hard-terminate requires "additional identifying state
about the session's underlying process ... established as part of the component's normal
operation (e.g., at session creation)".)

- [ ] `bin/pyxec start -n t-step02` exits 0.
- [ ] `jq -e '.kernel_pid != null and .kernel_pid != .pid' ~/.local/share/pyxec/t-step02.json` exits 0.
- [ ] The persisted pid is a real ipykernel process:
      `ps -p "$(jq -r .kernel_pid ~/.local/share/pyxec/t-step02.json)" -o args= | grep -q ipykernel` exits 0.
- [ ] `jq -e '.kernel_pgid != null' ~/.local/share/pyxec/t-step02.json` exits 0 and equals
      `os.getpgid(kernel_pid)`:
      `python3 -c "import json,os,sys; e=json.load(open(os.path.expanduser('~/.local/share/pyxec/t-step02.json'))); sys.exit(0 if os.getpgid(e['kernel_pid'])==e['kernel_pgid'] else 1)"` exits 0.
- [ ] Regression: `bin/pyxec exec t-step02 "print('ok')"` prints `ok`, exit 0.
- [ ] Cleanup: `bin/pyxec stop t-step02` exits 0.

## Reviewer Instructions
You are reviewing Step 02. Verify:
1. Run the acceptance commands verbatim.
2. Check `_kernel_pid_from_km` rejects a pid equal to the daemon's own pid and dead pids,
   and raises (does not return None) when nothing resolves.
3. Check the persist happens via `_update_entry` (merge), not a full `_register` rewrite
   (which would reset other fields).

Report: "PASS" per criterion, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-02: kernel pid capture" commit. Entries lacking `kernel_pid` simply
report hard-terminate's direct-kill fallback as unavailable (handled in step-03).
