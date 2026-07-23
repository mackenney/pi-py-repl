# PROGRESS.md — pyxec kernel execution lifecycle

## Status
Complete

## Objective
Implement the 15 invariants of `specs/kernel-execution-lifecycle.spec.md` in `bin/pyxec`:
budgeted foreground execution with soft-cancel→hard-terminate escalation (20s budget / 5s
grace), a working hard-terminate capability (fixing the known `pyxec stop`
leaves-ipykernel-alive defect), detached execution with attach-before-submit ordering,
reattach via `pyxec attach`, and daemon-maintained busy/idle status.

## Architecture summary (validated — do not relitigate)

Three independent plans converged on this; the unifier confirmed it against
`factcheck-proposal-feasibility.md`:

1. **Soft-cancel** is a raw control-channel send from the plain `BlockingKernelClient`
   already used by `exec`:
   `client.control_channel.send(client.session.msg("interrupt_request", content={}))`.
   `KernelManager(connection_file=cf).interrupt_kernel()/shutdown_kernel()` are INERT from
   a separate CLI process (no provisioner → `has_kernel` is False) and MUST NOT be used.
2. **Hard-terminate authority is the long-lived `pyxec start` daemon** (the only process
   holding a live provisioner). Primary path: `os.kill(daemon_pid, SIGTERM)` — the daemon's
   existing SIGTERM handler runs a *working* `km.shutdown_kernel(now=True)`. Fallback path:
   `os.killpg(kernel_pgid, SIGKILL)` using pid/pgid newly persisted in the registry at
   kernel start. No new signal number (SIGUSR1 rejected: killing the kernel without killing
   the daemon has no value — a daemon with a dead kernel is useless).
3. **Busy/idle status** is maintained by the daemon itself: it subscribes to iopub at
   kernel start (structurally before any client can submit work → no slow-joiner gap) and
   persists `status` transitions to the registry.
4. **Registry file is the shared state medium.** All writers use one atomic
   read-merge-replace helper (`flock` + temp file + `os.replace`) with disjoint field
   ownership per writer.
5. **Detached execution**: a double-forked driver child attaches its iopub subscriber and
   settles it *before* submitting the `execute_request`, drains to a per-execution output
   file, and runs under the same 20s/5s escalation loop. `pyxec attach` is a pure file
   read — never a fresh iopub subscription.

## Final registry schema (v2)

```json
{
  "schema": 2,
  "connection_file": "/tmp/....json",
  "pid": 12345,
  "kernel_pid": 12346,
  "kernel_pgid": 12346,
  "exec_state": "idle",
  "exec_state_msg_id": null,
  "exec_state_ts": 1730000000.0,
  "last_async_msg_id": null,
  "last_async_output_file": null,
  "last_async_state": null,
  "last_async_submitted_at": null
}
```

- `pid` keeps its v1 name and meaning (the **daemon** pid) — every existing call site
  (`_pid_alive(entry["pid"])`, `stop`'s `os.kill`) keeps working unchanged.
- Field ownership (concurrency contract): start-time fields (`schema`, `connection_file`,
  `pid`, `kernel_pid`, `kernel_pgid`) written once by the daemon at start; `exec_state*`
  written only by the daemon observer thread; `last_async_*` written only by the detached
  driver. No writer ever writes a field it does not own.
- v1 entries (`{"connection_file", "pid"}` only) remain readable: missing fields ⇒ the
  corresponding capability is reported **absent** (spec Known Limitations: absent, not
  degraded). No migration of files on disk is performed.

## Open Decisions

- **`--setup` budget** (flagged by the escalation planner): setup code (e.g. Django boot)
  legitimately exceeds 20s. **Default taken by this plan: setup drain stays unbounded
  (current behavior), no escalation applied to it.** Rationale: the spec's invariants govern
  execution requests against an existing session, not session-creation setup; auto-killing a
  kernel at boot is worse than the hang it prevents; `bin/pyxec-django` depends on long
  setup. If the user wants a (larger) setup budget instead, only step-04's constants and one
  call site change. Not blocking — proceed with the default unless the user overrides.

## Wave Map

All steps modify the single file `bin/pyxec`; steps are therefore strictly sequential —
no intra-wave parallelism.

| Wave | Steps | Can Parallelize | Depends On |
|------|-------|-----------------|------------|
| 0 | step-01 | No | — |
| 1 | step-02 | No | Wave 0 |
| 2 | step-03 | No | Wave 1 |
| 3 | step-04 | No | Wave 2 |
| 4 | step-05 | No | Wave 3 |
| 5 | step-06 | No | Wave 4 |
| 6 | step-07 | No | Wave 5 |
| 7 | step-08 | No | Wave 6 |

## Dependency Table

| Step | File(s) | Depends On | Depended By |
|------|---------|------------|-------------|
| step-01 registry primitives | bin/pyxec | — | 02,03,06,07,08 |
| step-02 kernel pid/pgid capture | bin/pyxec | step-01 | 03,06 |
| step-03 hard-terminate + stop fix | bin/pyxec | step-01,02 | 04,05,07 |
| step-04 budgeted _drain + escalation | bin/pyxec | step-03 (uses `_hard_terminate`) | 05,07 |
| step-05 exec wiring: signals + reporting | bin/pyxec | step-03,04 | — |
| step-06 daemon busy/idle observer | bin/pyxec | step-01,02 | 07 (ordering only), 08 |
| step-07 detached execution + driver | bin/pyxec | step-01,03,04 | 08 |
| step-08 attach + ls status + v1 compat | bin/pyxec | step-01,06,07 | — |

## Executor Protocol
1. Read this file to identify current wave.
2. Dispatch the single step of the current wave (no parallelism — same file).
3. After each step: dispatch a reviewer agent with the step file's Reviewer Instructions.
4. Mark step complete only after the reviewer passes.
5. Advance to the next wave only when the current step is complete.
6. Blockers: stop and report to user with full context.

## Subagent Contract
- Workers: Read the step file fully before acting. Implement only what the step specifies.
- Workers: Commit changes with message "step-NN: <name>".
- Workers: Report back: "Step NN complete ✅ (commit <hash>)" or "Step NN FAILED: <reason>".
- Workers: acceptance criteria involving a live kernel must be run for real (`bin/pyxec`
  is directly executable; use throwaway kernel names like `t-stepNN` and always
  `pyxec stop`/`kill` them in cleanup).
- Reviewers: Run acceptance criteria commands verbatim. Pass or fail with specifics.

## Non-goals / compatibility notes
- `bin/pyxec-django` needs **no code change**. It only shells out to `pyxec start/ls/stop`
  and greps `pyxec ls` output with `grep "^${NAME}\t" | grep -q dead` — step-08 MUST
  append the new busy/idle column at the END of the `ls` line (tab-separated) so this
  grep keeps matching. This is a stated constraint in step-08, not a separate step.
- The repo-root `SPEC.md` governs an unrelated concern (skill-description format). Do not
  touch it.
- No new CLI timeout/grace flags in this plan; constants only (spec-resolved 20s/5s).
- The soft-cancel→hard-terminate grace race (invariant 8) is accepted; no step attempts
  to eliminate it.

## Steps

- [x] [step-01-registry-primitives](./step-01-registry-primitives.md) — atomic, field-preserving registry read/write + schema v2 + v1 tolerance (commit 3d046d2)
- [x] [step-02-kernel-pid-capture](./step-02-kernel-pid-capture.md) — persist the kernel's real pid/pgid at start (commit 93d1c05)
- [x] [step-03-hard-terminate](./step-03-hard-terminate.md) — `_hard_terminate()` (daemon SIGTERM + pgid SIGKILL fallback); fix the `pyxec stop` Incident-2 defect (commits b4b17ad, 846af60 — includes zombie-aware `_pid_alive` fix + settle-wait race fix, both surfaced during implementation and validated live)
- [x] [step-04-budgeted-drain](./step-04-budgeted-drain.md) — rewrite `_drain`: two clocks, 20s budget, soft-cancel, 5s grace, DrainOutcome, file sink (commit 5cc7009 — includes stdout/stderr flush fix + corrected racy setup-unaffected test)
- [x] [step-05-exec-wiring](./step-05-exec-wiring.md) — SIGINT/SIGTERM soft-cancel handler + outcome reporting in `exec` (commit cf0ceb8)
- [x] [step-06-daemon-status-observer](./step-06-daemon-status-observer.md) — daemon iopub observer thread maintaining `exec_state*` (commit 703b221)
- [x] [step-07-detached-execution](./step-07-detached-execution.md) — `--detach` driver with attach-before-submit ordering + escalation (commit 12a884f)
- [x] [step-08-attach-ls-status](./step-08-attach-ls-status.md) — `pyxec attach`, `ls` busy/idle column, absent-capability gating, v1-entry compat test (commit 86ecce0 — corrected the plan's own v1-entry attach test, which conflated a dead-daemon fixture with a live-daemon fixture; split into two)
