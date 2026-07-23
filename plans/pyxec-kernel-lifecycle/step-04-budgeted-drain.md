# Step 04: Budgeted `_drain` — two clocks, soft-cancel, grace, structured outcome

## Context

### Overall Objective
Implement the kernel-execution-lifecycle spec in `bin/pyxec` (see
`plans/pyxec-kernel-lifecycle/PROGRESS.md`).

### Phase Context
Wave 3 — the escalation core. Today `_drain` (bin/pyxec:118-149) blocks on
`get_iopub_msg(timeout=60)` and only exits on `status: idle`; there is no total budget, no
cancellation, no escalation. This conflates "60s with no message" with a time budget
(exactly what invariant 1 prohibits) and lets a hung execution run forever.

### This Step
Rewrite `_drain` as a supervised loop with two independent clocks and a small state
machine, returning a structured outcome:

```
RUNNING --(total elapsed >= 20s)--------> SOFT_CANCEL (send control interrupt_request)
SOFT_CANCEL ---------------------------> AWAIT_GRACE (5s)
AWAIT_GRACE --(idle within grace)------> return "interrupted"  (state preserved)
AWAIT_GRACE --(grace expired)----------> on_hard_terminate(); return "hard_terminated"
RUNNING --(status: idle)---------------> return "completed"
```

Also add an optional file sink (used by step-07's detached driver) so the iopub
message-type handling exists in exactly one place.

## Prerequisites
- Step 03 complete (reason: `_hard_terminate` exists; step-05 injects it as the callback.
  `_drain` itself stays registry-agnostic via the callback).

## Files to Read Before Starting
- `bin/pyxec` — `_drain` (lines ~118-149), its call sites: `_run_kernel` setup block
  (~236-237) and `exec_code` (~395-396).
- `specs/kernel-execution-lifecycle.spec.md` — invariants 1, 2, 4, 6, 7, 8 and Verifiable
  Conditions.

## Implementation

### Task 1: constants and types
Near `REGISTRY_DIR` add:

```python
import time
import queue
from collections import namedtuple

DEFAULT_TOTAL_BUDGET_S = 20   # spec-resolved default total-duration budget
GRACE_PERIOD_S = 5            # spec-resolved soft-cancel grace period
IDLE_POLL_S = 1               # iopub poll window; NOT a cancellation trigger

DrainOutcome = namedtuple("DrainOutcome", ["status", "had_error"])
# status: "completed" | "interrupted" | "hard_terminated"
```

### Task 2: soft-cancel primitive
```python
def _soft_cancel(client):
    """Cooperative interrupt via the control channel. Works from a plain
    session-address-only BlockingKernelClient (no KernelManager/provisioner
    needed): ipykernel handles interrupt_request unconditionally and SIGINTs
    its own process group from inside the kernel."""
    client.control_channel.send(client.session.msg("interrupt_request", content={}))
```
`start_channels()` already opens the control channel by default — no enabling change.

### Task 3: rewrite `_drain`
New signature:

```python
def _drain(client, msg_id, quiet=False, out=None,
           total_budget=DEFAULT_TOTAL_BUDGET_S, on_hard_terminate=None):
```

- `out`: optional file-like. When set, stream/execute_result/error text is written (and
  flushed) to it instead of `sys.stdout`/`sys.stderr`. Preserve the existing per-message
  handling (msg_id filtering bin/pyxec:126, stream/error/execute_result/idle branches,
  quiet branch) verbatim otherwise.
- Loop skeleton:

```python
deadline = None if total_budget is None else time.monotonic() + total_budget
grace_deadline = None
state = "RUNNING"
had_error = False
while True:
    try:
        msg = client.get_iopub_msg(timeout=IDLE_POLL_S)
    except queue.Empty:
        msg = None
    if msg is not None and msg["parent_header"].get("msg_id") == msg_id:
        ... existing handling; set had_error on "error"; on status idle:
            return DrainOutcome("completed" if state == "RUNNING" else "interrupted", had_error)
    now = time.monotonic()
    if state == "RUNNING" and deadline is not None and now >= deadline:
        try:
            _soft_cancel(client)
        except Exception:
            pass
        grace_deadline = time.monotonic() + GRACE_PERIOD_S
        state = "AWAIT_GRACE"
    elif state == "AWAIT_GRACE" and now >= grace_deadline:
        if on_hard_terminate is not None:
            on_hard_terminate()
            return DrainOutcome("hard_terminated", had_error)
        return DrainOutcome("interrupted", had_error)   # no escalation authority
    # (invariant 8: the grace check is a single monotonic comparison; a
    # recovering kernel may still be hard-terminated. Accepted race — do not
    # add slack or retries.)
```

Critical: receiving a message MUST NOT extend `deadline` (invariant 1 — progress resets
nothing on the total clock; the short poll is only a responsiveness window). Catch
`queue.Empty` specifically, not bare `Exception`.

### Task 4: adapt existing call sites minimally (no behavior change yet)
- `exec_code` (bin/pyxec:396): `had_error = _drain(client, msg_id).had_error` — full
  wiring with reporting/hard-terminate is step-05, but exec now enforces the 20s budget
  and soft-cancel with `on_hard_terminate=None`.
- Setup call (bin/pyxec:237): `_drain(client, msg_id, quiet=True, total_budget=None)` —
  setup stays **unbounded** (PROGRESS.md Open Decision default: never auto-kill or
  interrupt a booting kernel; pyxec-django setups legitimately exceed 20s).

## Acceptance Criteria

(Spec traceability cited per criterion.)

- [ ] Syntax: `python3 -c "import ast; ast.parse(open('bin/pyxec').read())"` exits 0.
- [ ] Invariant 1 (no idle-window conflation — silent-but-alive under budget survives):
      `bin/pyxec start -n t-step04; bin/pyxec exec t-step04 "import time; time.sleep(10); print('survived')"`
      prints `survived`, exit 0 (10s silence > IDLE_POLL_S but < 20s budget).
- [ ] Invariant 1 (steady progress does NOT extend the total budget) + invariants 2/6/7
      (soft-cancel at budget, return to idle within grace):
      ```bash
      START=$(date +%s)
      bin/pyxec exec t-step04 'import time
      for i in range(60):
          print(i, flush=True); time.sleep(1)'
      END=$(date +%s); echo "elapsed=$((END-START))"
      ```
      output includes early counters (progress was streamed — invariant 4), a
      `KeyboardInterrupt` traceback appears (soft-cancel delivered), and `elapsed` is
      between 20 and 27.
- [ ] Invariant 6 (state preserved after soft-cancel):
      `bin/pyxec exec t-step04 "x=41" && bin/pyxec exec t-step04 "print(x+1)"` prints `42`
      after the previous cancellation test (same kernel, bindings intact).
- [ ] Invariant 4 (incremental output before completion): run
      `bin/pyxec exec t-step04 'import time; print("first", flush=True); time.sleep(5); print("second")' > /tmp/t04.out &`
      then `sleep 2; grep -q first /tmp/t04.out && echo STREAMED; wait`
      prints `STREAMED` (output observable before the execution finished). This requires
      `_drain`'s own `stream.write(...)`/`print(...)` calls on the default (non-`out=`)
      path to explicitly `.flush()` after each write — CPython fully block-buffers
      `sys.stdout`/`sys.stderr` whenever the destination is not a TTY (e.g. redirected to
      a file, as this test does), so without an explicit flush the client-side write sits
      in a buffer until the process exits, and this test would spuriously fail even though
      the kernel really did stream output incrementally over iopub. Do not work around this
      with `PYTHONUNBUFFERED=1` in the test invocation — fix it at the source: flush after
      every `stream.write`/`print` call in `_drain`'s default-output path (the `out=`
      file-sink path already flushes per Task 3's `out.flush()` calls).
- [ ] Setup unaffected: `bin/pyxec start -n t-step04b --setup "import time; time.sleep(3); y=1"`
      exits 0; then **wait for setup to actually finish before checking** —
      `bin/pyxec start` daemonizes and returns as soon as the kernel itself is ready,
      *before* `--setup` code even begins running (pre-existing behavior, unrelated to
      this step): the ready message is written back to the parent immediately after
      `km.start_kernel()`, and the `if setup:` block that runs the setup code executes
      afterward, inside the now-detached daemon. Racing a check against setup immediately
      after `start` returns does not test "setup wasn't interrupted at 20s" — it tests an
      unrelated bug: a *second*, concurrent `pyxec exec` invocation's own 20s budget/soft-cancel
      can fire while it is still queued behind the kernel's currently-running setup code
      (only one execute_request runs at a time on a kernel); soft-cancel's `interrupt_request`
      has no way to target a specific queued request — it SIGINTs whatever the kernel is
      currently running, so it would incorrectly interrupt setup, not the second exec's own
      (not-yet-started) work. Use a short setup sleep (3s, well under the 20s budget) and a
      real settle wait instead: `sleep 4; bin/pyxec exec t-step04b "print(y)"` must print `1`.
      Then `bin/pyxec stop t-step04b`.
- [ ] Cleanup: `bin/pyxec stop t-step04` exits 0.

## Reviewer Instructions
You are reviewing Step 04. Verify:
1. Run all acceptance commands verbatim; check the elapsed-time bounds.
2. Read the new `_drain`: confirm (a) `deadline` is computed once and never extended on
   message receipt, (b) `queue.Empty` (not `Exception`) is caught, (c) soft-cancel is the
   raw `control_channel.send(session.msg("interrupt_request", content={}))` — no
   `KernelManager` anywhere in the drain/exec path, (d) the grace race is a single
   comparison with a comment referencing invariant 8, no retry/slack logic.
3. Confirm the `out=` sink parameter exists and defaults to current stdout/stderr behavior.
4. Confirm setup call passes `total_budget=None`.

Report: "PASS" per criterion, or "FAIL: <criterion> — <what's wrong> — expected: <what>".

## Rollback
`git revert` the "step-04: budgeted drain" commit (restores the unbounded 60s-idle drain).
