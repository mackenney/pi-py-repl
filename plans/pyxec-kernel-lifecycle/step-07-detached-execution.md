# Step 07: Detached execution — `--detach` driver, attach-before-submit, escalation

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec in `bin/pyxec` (see
`plans/pyxec-kernel-lifecycle/PROGRESS.md`).

### Phase Context
Wave 6. Detached execution lets the invoking process exit while the execution continues,
with output captured for later reattach (invariants 11-13). The load-bearing constraint is
ordering: iopub is ZMQ PUB/SUB with a slow-joiner gap — a subscriber that connects after
submission silently misses already-published frames. So the output observer MUST be fully
attached and settled BEFORE the `execute_request` is submitted (invariant 11), which
forces submission to happen inside the long-lived driver child, not in the exiting parent.

### This Step
Add `--detach` to `pyxec exec`: double-fork a driver (reusing the `_daemonize` pattern,
bin/pyxec:152-185) whose child (1) starts channels and confirms the iopub SUB is live,
(2) submits the code, (3) records `last_async_*` registry fields, (4) reports
msg_id + output path back through the pipe so the parent can print them and exit, and
(5) drains to a per-execution output file under the SAME 20s/5s escalation contract as
foreground execution (a detached exec is not exempt from invariants 1-10).

## Prerequisites
- Step 01 (`_update_entry`), Step 03 (`_hard_terminate`), Step 04 (`_drain` with `out=`
  sink and `on_hard_terminate`).

## Files to Read Before Starting
- `bin/pyxec` — `_daemonize` (lines ~152-185), `exec_code` (~352-400 as modified by
  step-05), `_drain` (as rewritten by step-04), `_entry_for_cf` (step-05).
- `plans/pyxec-kernel-lifecycle/PROGRESS.md` — schema: driver owns `last_async_*` only.

## Implementation

### Task 1: CLI flag
Add `@click.option("--detach", is_flag=True, help="Submit and return immediately; output goes to a log readable with 'pyxec attach'.")`
to `exec_code`. Foreground path unchanged when absent.

### Task 2: detached driver
When `--detach` is set (after `cf`/`code` resolution and `kname, kentry = _entry_for_cf(cf)`;
require a registry entry — raise `click.ClickException` for bare unregistered connection
files, since reattach state has nowhere to live):

```python
notify_fd = _daemonize_detached()   # see Task 3
if notify_fd is None:
    return   # parent already printed the ready line and exited

# --- child: strict ordering per invariant 11 ---
client = jupyter_client.BlockingKernelClient(connection_file=cf)
client.load_connection_file()
client.start_channels()
client.wait_for_ready(timeout=10)        # shell round-trip (kernel_info) proves
                                         # the connection; combined with the
                                         # settle confirmation below
# settle confirmation: wait_for_ready already performs a kernel_info round-trip
# and flushes iopub until it sees the kernel status; add a short bounded settle
# (time.sleep(0.2)) as belt-and-suspenders for SUB propagation.
time.sleep(0.2)

msg_id = client.execute(code)            # ONLY after the SUB is attached+settled
out_path = str(REGISTRY_DIR / f"{kname}.{msg_id}.out")

prev = kentry.get("last_async_output_file")   # unlink superseded log, best-effort
if prev and prev != out_path:
    try: os.unlink(prev)
    except OSError: pass

_update_entry(kname, last_async_msg_id=msg_id, last_async_output_file=out_path,
              last_async_state="running", last_async_submitted_at=time.time())

os.write(notify_fd, f"Detached: msg_id={msg_id} output={out_path}\n".encode())
os.close(notify_fd)

with open(out_path, "w") as out:
    outcome = _drain(client, msg_id, out=out,
                     on_hard_terminate=lambda: _hard_terminate(kname, kentry))
final = {"completed": "done", "interrupted": "interrupted",
         "hard_terminated": "hard_terminated"}[outcome.status]
if outcome.status == "completed" and outcome.had_error:
    final = "error"
if outcome.status != "hard_terminated":     # registry entry is gone after hard-terminate
    _update_entry(kname, last_async_state=final)
client.stop_channels()
sys.exit(0)
```

Errors written to iopub go into the same `out` file (step-04's sink handles error
tracebacks when `out` is set — verify; if the step-04 implementation routed errors to
`sys.stderr` even with `out`, fix it here so detached error output is captured).

### Task 3: `_daemonize_detached`
Copy the `_daemonize` structure (double fork, pipe handshake, parent reads one line,
prints to stderr, exits) into a variant that: returns `None` semantics for the parent
(parent path calls `sys.exit(0)` after printing, exactly like `_daemonize`'s parent), and
in the child redirects stdout/stderr to `REGISTRY_DIR / f"{name}.detach.log"` (driver
diagnostics only — cell output goes to the per-execution `.out` file). Do not modify the
existing `_daemonize` used by `start`.

### Task 4: invariant-3 coverage for the driver
The driver child is now the "invoking process" for the detached execution. Register the
same SIGTERM/SIGINT → `_soft_cancel(client)` + exit handler as step-05's foreground path
so an externally killed driver best-effort cancels its execution.

## Acceptance Criteria

- [ ] Invariant 11 (no early-output loss — output produced immediately after submission
      is captured):
      ```bash
      bin/pyxec start -n t-step07
      bin/pyxec exec --detach t-step07 'print("FIRST", flush=True)
      import time
      for i in range(5): print(i, flush=True); time.sleep(0.3)' 2>/tmp/t07.submit
      grep -q "msg_id=" /tmp/t07.submit && echo GOT-HANDLE
      sleep 4
      OUT=$(jq -r .last_async_output_file ~/.local/share/pyxec/t-step07.json)
      head -1 "$OUT" | grep -q FIRST && echo FIRST-CAPTURED
      grep -q "^4$" "$OUT" && echo ALL-CAPTURED
      ```
      prints `GOT-HANDLE`, `FIRST-CAPTURED`, `ALL-CAPTURED`.
- [ ] Detached = invoker may exit before completion: the `exec --detach` command above
      returns in < 5s while the cell runs ~1.5s+ in background (check: the submit command
      itself, timed, completes well before a 60s variant would; run
      `time bin/pyxec exec --detach t-step07 "import time; time.sleep(30); print('bg-done')"`
      → real < 5s, and `jq -r .last_async_state ~/.local/share/pyxec/t-step07.json` is
      `running` immediately after).
- [ ] Invariant 12/13 (single most-recent slot):
      `jq -e '.last_async_msg_id != null and .last_async_output_file != null' ~/.local/share/pyxec/t-step07.json`
      exits 0; after submitting a second detached exec (wait for the 30s one to be
      cancelled first — see next criterion), the fields point at the NEW msg_id and the
      old `.out` file is gone.
- [ ] Invariants 1/2/7 apply to detached execution (not fire-and-forget): the 30s sleep
      above is soft-cancelled at ~20s: within ~30s
      `jq -r .last_async_state ~/.local/share/pyxec/t-step07.json` becomes `interrupted`
      (not `running` forever), and the `.out` file contains a `KeyboardInterrupt`
      traceback.
- [ ] Invariant 9/10 for detached: submit a non-cooperative detached exec
      (`signal.signal(signal.SIGINT, signal.SIG_IGN); time.sleep(120)` body); within ~35s
      the kernel process is dead and the registry entry is removed (`bin/pyxec ls` no
      longer lists `t-step07`).
- [ ] Serialized-execution sanity: with a fresh kernel `t-step07b`, submit a detached 5s
      job then immediately `bin/pyxec exec t-step07b "print('queued')"` — it prints
      `queued` only after the detached job finishes (shell-channel serialization; no
      interleaving corruption). Cleanup: `bin/pyxec stop t-step07b`.

## Reviewer Instructions
You are reviewing Step 07. Verify:
1. Run all acceptance commands verbatim (the hard-terminate one destroys the kernel — run
   it last).
2. Read the driver: `client.execute(code)` MUST appear strictly after `start_channels()` +
   `wait_for_ready()` + settle, and the ready-pipe write MUST carry msg_id + output path.
3. Confirm the parent process never calls `client.execute` on the detached path.
4. Confirm the driver's drain call passes both `out=` and `on_hard_terminate=`.
5. Confirm `last_async_*` are the only registry fields the driver writes.

Report: "PASS" per criterion, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-07: detached execution" commit. Foreground behavior is untouched by
the revert; `pyxec attach` (step-08) must be reverted with it.
