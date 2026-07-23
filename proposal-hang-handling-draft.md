# Draft Proposal: Natural LLM↔Kernel Interaction for pyxec

Context: prior investigation established 3 gaps in `bin/pyxec` (see
`factcheck-hang-investigation.md` and `session-hang-research.md` in this repo):
busy≠wedged (no distinction), destructive-only recovery (hard kill is the only
option), and opaque timeout semantics (uncaught `queue.Empty` crash instead of
a reported outcome).

This draft addresses 5 user requirements. Not yet implemented — proposal only.

## 1. Default timeout — replace idle-timeout with total-duration timeout

Current: `_drain()` calls `client.get_iopub_msg(timeout=60)` in a loop; each
iteration re-arms a fresh 60s window. This is a per-message idle timeout, not
a total execution-duration timeout — a kernel that emits anything at least
every 60s runs unbounded; total silence for >60s raises an uncaught
`queue.Empty` that crashes the CLI process without touching the kernel.

Proposed: `exec` takes a wall-clock **execution budget** measured from
`execute_request` send to `idle` status, defaulting to a fixed value (e.g.
60s), overridable per-call (`--timeout N`) and per-kernel
(`pyxec start --default-timeout N`).

## 2. Near-continuous stdout — heartbeat while draining

Current: nothing is printed unless the kernel emits an iopub message. A
47-minute silent computation looks identical to a wedged kernel for the
entire run (this exact ambiguity was observed in the session research:
Incident 5, a legitimate 46.9-minute run, vs. Incidents 1-3, genuine hangs —
indistinguishable from the outside while in flight).

Proposed: poll `get_iopub_msg(timeout=1)` instead of `timeout=60`. Real
stream/result output passes through immediately. On each ~1s tick with no
message, emit a heartbeat to stderr, e.g. `[12s elapsed, kernel busy]`.

## 3. On timeout → interrupt, not kill

Current: no interrupt exists in `bin/pyxec` at all. Only recourse observed in
the field is `pyxec stop`, which calls `km.shutdown_kernel(now=True)` — a
forced kill (`now=True` skips the graceful shutdown_request and goes straight
to a kill via the provisioner), destroying all kernel state (variables,
imports, open connections).

Proposed staged escalation on timeout:
1. **Soft cancel** — call `interrupt_kernel()` (sends SIGINT to the kernel's
   process group via `os.killpg`). This raises `KeyboardInterrupt` in the
   running cell at the next bytecode check; `finally` blocks run; state may
   survive. Report to the caller: `interrupted after 60s (KeyboardInterrupt
   sent)`.
2. **Grace period** (e.g. 5-10s) waiting for the kernel to reach `idle` /
   emit the interrupt traceback. If it does, the kernel is alive and reusable
   with state intact.
3. **Hard kill only as an explicit fallback** if the grace period also
   expires (e.g. a native call holding the GIL, which SIGINT cannot preempt)
   — and this outcome must be reported distinctly from a clean interrupt, so
   the caller knows whether kernel state was preserved or lost.

## 4. Client cancellation propagates gracefully

Precise framing: SIGSTOP pauses (no useful analog here); the intended
distinction is SIGTERM/cooperative-cancel vs. SIGKILL/force-cancel, applied
to cancellation of the `pyxec exec` client process itself (not just to
timeout expiry).

Current: if the `pyxec exec` client process is killed externally (harness
aborts the tool call, Ctrl-C, an external `timeout` wrapper), the client just
exits. Nothing is sent to the kernel — `get_iopub_msg` is a read-only poll,
so an external client kill orphans the kernel mid-execution with zero
signal.

Proposed: `pyxec exec` installs a `SIGINT`/`SIGTERM` handler that, on
receipt, calls `interrupt_kernel()` (the same soft-cancel path as #3) before
the client exits, rather than exiting silently. A second signal within a
short window (or an explicit `--force` flag) escalates to a hard kill of the
kernel. This makes "harness cancelled this tool call" behave the same as "the
timeout fired internally."

## 5. Optional async exec → file (not default)

Current: some real workloads legitimately run for tens of minutes (S3 batch
fetches, full-population stats — see Incident 4/5 in the session research).
Holding a blocking client open that long has no way to check progress or
detach safely; users are already hand-rolling this (Incident 4: a
`run_batch(max_items, max_workers, time_budget_s)` driver + manifest/results
files + polling loops, built specifically to survive pyxec's assumed ~60s
client timeout).

Proposed: `pyxec exec --async [--out <path>]` submits the `execute_request`
and returns immediately with `{msg_id, kernel, output_file}`. A background
drain loop (daemonized, like `start` already is) keeps writing iopub output
to that file independent of the calling client's lifetime. Add a companion
`pyxec attach <name> [msg_id]` to reattach/poll (or just `tail -f` the file
directly, since it is a plain file). Default `exec` behavior is unchanged
(synchronous, blocking, now with #1-#4's safety net); async is opt-in.

## Summary of new/changed CLI surface

| Command | Change |
|---|---|
| `pyxec exec` | default wall-clock timeout; ~1s stdout heartbeat; on timeout: interrupt→grace→report, not crash; SIGINT/SIGTERM handler propagates interrupt to kernel |
| `pyxec exec --timeout N` | per-call override |
| `pyxec exec --async [--out path]` | fire-and-forget, drains to file, returns immediately |
| `pyxec cancel [name]` *(new)* | explicit on-demand soft-interrupt without waiting for a timeout |
| `pyxec attach name [msg_id]` *(new)* | reattach/poll an async exec's output file |
| `pyxec stop` | unchanged (hard kill), now explicitly the last-resort tier, not the only tier |
| `pyxec ls` | add busy/idle status (from last known iopub status), not just pid-alive/dead |
