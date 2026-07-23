# Step 06: Daemon busy/idle observer — durable `exec_state` tracking

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec in `bin/pyxec` (see
`plans/pyxec-kernel-lifecycle/PROGRESS.md`).

### Phase Context
Wave 5. Invariants 14-15: busy/idle status must be backed by persisted tracking of
execution-state transitions, because iopub `status` messages are transition-triggered
(emitted once at the change, never re-announced) — a fresh stateless query cannot answer
busy-vs-idle. The tracker must outlive any single CLI invocation. The `pyxec start` daemon
is the only per-session process with that lifetime, it already holds the kernel, and it
exists strictly before any client can submit work — so its iopub subscription has no
slow-joiner gap for any subsequent execution's status frames.

### This Step
In `_run_kernel`, start a background observer thread (a `BlockingKernelClient` on the
daemon's own connection file) that persists every `status.execution_state` transition to
the registry via `_update_entry`. Replace the bare `signal.pause()` (bin/pyxec:253) with a
main-thread `threading.Event().wait()` loop so the SIGTERM/SIGINT `_shutdown` handlers
(bin/pyxec:246-252) keep working on the main thread.

## Prerequisites
- Step 01 complete (`_update_entry`).
- Step 02 complete (registry entry already carries kernel identity; observer only merges
  its own fields).

## Files to Read Before Starting
- `bin/pyxec` — `_run_kernel` (lines ~191-253), especially the setup block and
  `_shutdown`/`signal.pause()`; `_drain`'s status handling for reference.
- `plans/pyxec-kernel-lifecycle/PROGRESS.md` — field ownership: the daemon observer is
  the ONLY writer of `exec_state`, `exec_state_msg_id`, `exec_state_ts`.

## Implementation

### Task 1: observer thread
Add to `_run_kernel`, after `_register`/pid-persist and BEFORE the `--setup` block (so
setup's own busy/idle transitions are captured too):

```python
import threading  # module-level import

def _status_observer(name, cf, stop_event):
    client = jupyter_client.BlockingKernelClient(connection_file=cf)
    client.load_connection_file()
    client.start_channels()
    try:
        client.wait_for_ready(timeout=30)
        _update_entry(name, exec_state="idle", exec_state_msg_id=None,
                      exec_state_ts=time.time())
        while not stop_event.is_set():
            try:
                msg = client.get_iopub_msg(timeout=1)
            except queue.Empty:
                continue
            if msg["msg_type"] != "status":
                continue
            state = msg["content"]["execution_state"]
            if state not in ("busy", "idle"):
                continue  # ignore "starting"
            _update_entry(name, exec_state=state,
                          exec_state_msg_id=msg["parent_header"].get("msg_id"),
                          exec_state_ts=time.time())
    finally:
        client.stop_channels()
```

Start it: `stop_event = threading.Event()`;
`threading.Thread(target=_status_observer, args=(name, cf, stop_event), daemon=True).start()`.

Keep the thread body minimal — read status, write field, nothing else (an observer bug
must not destabilize the daemon).

### Task 2: replace `signal.pause()`
The `_shutdown` handler must still run on the main thread. Replace `signal.pause()`
(bin/pyxec:253) with:

```python
_wait = threading.Event()
signal.signal(signal.SIGTERM, _shutdown)
signal.signal(signal.SIGINT, _shutdown)
while True:
    _wait.wait(60)
```

(`Event.wait` is interruptible by signals on the main thread; `_shutdown` calls
`sys.exit(0)` so the loop never spins forever.) Set `stop_event` inside `_shutdown` before
`km.shutdown_kernel` for a clean observer wind-down (best-effort; the thread is a daemon
thread anyway).

Note on iopub fan-out: ZMQ PUB/SUB copies every frame to every subscriber — the daemon's
observer SUB coexists with foreground `exec` drains and detached drivers without stealing
messages.

## Acceptance Criteria

(Spec traceability: invariants 14, 15; Verifiable Conditions "reports executing, not
merely process alive".)

- [ ] Initial idle: `bin/pyxec start -n t-step06; sleep 2;
      jq -e '.exec_state == "idle"' ~/.local/share/pyxec/t-step06.json` exits 0.
- [ ] Busy during execution (fresh observer, no prior subscription — invariant 14):
      ```bash
      bin/pyxec exec t-step06 "import time; time.sleep(8)" & sleep 3
      jq -e '.exec_state == "busy"' ~/.local/share/pyxec/t-step06.json && echo BUSY
      wait
      sleep 2; jq -e '.exec_state == "idle"' ~/.local/share/pyxec/t-step06.json && echo IDLE-AGAIN
      ```
      prints `BUSY` then `IDLE-AGAIN`. Note the busy check reads only the registry file —
      identical process-liveness in both states (invariant 15).
- [ ] `exec_state_ts` advances: capture `jq .exec_state_ts` before and after an exec; the
      value strictly increases.
- [ ] Clean shutdown regression (daemon loop change must not break `_shutdown`):
      `KPID=$(jq -r .kernel_pid ~/.local/share/pyxec/t-step06.json); bin/pyxec stop t-step06; sleep 1; ! kill -0 "$KPID" 2>/dev/null && test ! -f ~/.local/share/pyxec/t-step06.json && echo CLEAN`
      prints `CLEAN`.
- [ ] Setup transitions captured: `bin/pyxec start -n t-step06b --setup "import time; time.sleep(4)" &`
      then within ~3s `jq -r .exec_state ~/.local/share/pyxec/t-step06b.json` is `busy`;
      after setup completes it returns to `idle`. Cleanup: `bin/pyxec stop t-step06b`.

## Reviewer Instructions
You are reviewing Step 06. Verify:
1. Run all acceptance commands verbatim.
2. Confirm the observer thread writes ONLY `exec_state*` fields via `_update_entry`
   (never `last_async_*`, never a full `_register`).
3. Confirm signal handlers remain installed on the main thread and `signal.pause()` is
   replaced by an interruptible `Event.wait` loop.
4. Confirm the observer starts BEFORE the `--setup` execution is submitted.

Report: "PASS" per criterion, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-06: daemon status observer" commit. `exec_state` fields stay null;
step-08's `ls` must then show status as unavailable (it handles null already).
