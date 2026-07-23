# Fact-check: `kernel-execution-lifecycle.spec.md` vs. protocol feasibility ground truth

Scope: every MUST/MUST NOT/SHOULD behavioral invariant, the Known Limitations, and the
Verifiable Conditions in `specs/kernel-execution-lifecycle.spec.md`, checked against:
- `factcheck-proposal-feasibility.md` (already-verified feasibility findings — treated as
  authoritative ground truth for what the underlying protocol/implementation can actually do)
- `bin/pyxec` (read in full)
- `jupyter_client/manager.py` (`KernelManager.shutdown_kernel`, `_async_kill_kernel`,
  `_async_interrupt_kernel`, `has_kernel`), read directly to independently confirm the
  hard-terminate mechanics the feasibility doc describes
- The specifier skill's own Step-6 validation checklist (boundary/neutrality/falsifiability)

No files modified other than this report. No live kernel experiments run (static analysis
only, consistent with how the feasibility doc itself was scoped).

---

## Method

For each numbered invariant (1–15), Known Limitation, Open Question, and Verifiable
Condition, I checked: (a) does it contradict a feasibility finding already on record, (b)
does it implicitly assume a capability shown not to exist for free (manager-level process
control, periodic status re-announcement, message replay to late subscribers), (c) does it
state a known race as guaranteed-solved rather than accepted. Then a separate pass for
boundary/neutrality violations (named tech/library/class/path leaking into invariants) and
falsifiability, per the specifier skill's Step-6 checklist.

---

## Per-invariant verdicts

### 1. Total-duration budget MUST be distinct from idle-window budget
**CONFIRMED achievable.** Nothing in the underlying client/protocol conflates these —
`get_iopub_msg(timeout=N)` (feasibility Claim 1) is a pure polling-loop parameter; a
total-duration budget is an orthogonal client-side wall-clock check the caller is free to
implement independently. No capability gap.

### 2. Exceeding budget MUST trigger soft-cancel-then-hard-terminate escalation, not silent abandonment
**CONFIRMED achievable**, contingent on invariant 9's conditioning (see below). The
feasibility doc's corrected mechanism (raw control-channel `interrupt_request` via a plain
client, no manager/provisioner needed) makes the soft-cancel leg of this achievable from a
session-address-only client. The hard-terminate leg requires the additional state/channel
invariant 9 already flags — this invariant is consistent with, not contradicting, that
requirement.

### 3. Invoking process's own cancellation MUST be treated as implicit cancel signal, best-effort
**CONFIRMED achievable.** Matches feasibility Claim 3: Python signal handlers run as
ordinary bytecode-boundary calls (not C-level async-signal-safe-constrained), so issuing a
control-channel send from a signal handler is safe. "Best-effort ... bounded by the same
signal-handling constraints" correctly avoids over-promising (feasibility notes ~1s
worst-case latency bound tied to poll granularity, not zero-latency).

### 4. Progress signals MUST be observable during execution, not only after completion
**CONFIRMED achievable.** Matches feasibility Claim 1: real messages return immediately
regardless of poll-timeout value; iopub delivery is FIFO for a given PUB→SUB pair, so
streaming observability during execution is not something the current mechanism has to
newly earn.

### 5. Progress observation MUST NOT require unrelated queued work to drain first
**CONFIRMED achievable** — largely by construction. Given invariant 13 (a session accepts
only one execution at a time), there is never "unrelated queued work ahead" in the sense
this invariant guards against; the observability channel (iopub) is independent of the
request-submission channel regardless. Not contradicted by anything in the feasibility doc,
but worth noting it is close to vacuous given invariant 13 — not a defect, just a
redundant-but-harmless invariant.

### 6. Soft-cancel MUST be achievable using only session-address-only capabilities; MUST NOT be described as depending on process-level management authority
**CONFIRMED, and directly validated by the feasibility doc's central correction.**
Feasibility Claim 2 found that the *originally proposed* mechanism
(`KernelManager.interrupt_kernel()` from a fresh, connection-file-only manager) does **not**
work — `has_kernel` is gated on a `provisioner` that is only ever populated by
`start_kernel()`, never by `load_connection_file()`. But it also found a genuinely working
alternative: a raw control-channel `interrupt_request` send using only a plain client
(`session` + `control_channel`, both present on any connection-file-only client). This
invariant's requirement — soft-cancel achievable from minimal session-address capability —
is exactly what that alternative mechanism satisfies, and exactly the trap the spec
correctly warns against ("MUST NOT be described as depending on process-level control that
is not actually available"). Independently confirmed against `manager.py:611-613`
(`has_kernel` property) and the surrounding `_async_interrupt_kernel`/`_async_kill_kernel`
gating.

### 7. If soft-cancel fails within grace period, component MUST escalate to hard-terminate
**PARTIAL — internally under-conditioned relative to invariant 9.** Read in isolation,
invariant 7 is an unconditional MUST: soft-cancel failing within the grace period
*requires* hard-terminate to follow. Invariant 9, three items later, establishes that
hard-terminate capability itself is not guaranteed to exist for a given deployment ("Hard-
terminate MUST NOT be assumed to be reachable using only the same minimal session-address
capability... where it is not yet satisfied, the escalation contract MUST be documented as
unavailable"). The two invariants are not contradictory if read together — invariant 7's
MUST is implicitly scoped to deployments where invariant 9's precondition is satisfied — but
invariant 7's own text does not state that scoping. A reader taking invariant 7 in isolation
(plausible: it's listed first, in its own subsection, and each invariant is nominally
supposed to be independently falsifiable) could reasonably read it as an absolute guarantee
that ignores invariant 9's caveat. The Verifiable Conditions section sidesteps this well —
its corresponding condition only asserts ordering ("a soft-cancel attempt is observably made
before any hard-terminate action is taken"), not that hard-terminate definitely occurs — but
the invariant itself lacks that same hedge.
**Recommendation:** add an explicit cross-reference in invariant 7, e.g. "...MUST escalate
to hard-terminate as a fallback, when hard-terminate capability is available per invariant
9; where it is not, this escalation contract MUST be documented as unavailable rather than
silently unmet."

### 8. The soft-cancel/hard-terminate grace-period race is irreducible and accepted, not a defect
**CONFIRMED, and a near-verbatim restatement of a feasibility finding.** Feasibility
Claim 2 explicitly calls this out: "if `idle` is emitted by the kernel a moment *after* the
grace period is judged to have expired..., the caller could hard-kill a kernel that was in
fact recovering — inherent to any timeout-based heuristic, not a blocker, but should be
documented as an accepted trade-off, not treated as race-free." Invariant 8 and the matching
Known Limitations bullet correctly encode this as accepted rather than solved. No gap.

### 9. Hard-terminate MUST NOT be assumed reachable via the same minimal capability as soft-cancel; requires additional state/channel
**CONFIRMED, directly validated by both the feasibility doc and independent source
inspection.** Feasibility Claim 2 traced the exact mechanism: a fresh, connection-file-only
`KernelManager` has no provisioner (`has_kernel` False), so both `interrupt_kernel()` and
`shutdown_kernel(now=True)` are inert/erroring when built that way — the provisioner/process
state needed to actually kill the process lives only in the memory of whatever process
originally launched the kernel. I independently re-confirmed this by reading
`manager.py`'s `_async_shutdown_kernel`/`_async_kill_kernel`/`has_kernel`: `_async_kill_kernel`
is unconditionally gated on `if self.has_kernel:` before calling `provisioner.kill()` (SIGKILL
under the hood), and `has_kernel` requires `self.provisioner is not None`. This exactly
matches invariant 9's abstract requirement of "additional identifying state... or a channel
to whatever longer-lived entity retains that state" — in the current implementation, that
longer-lived entity is the daemon process that called `start_kernel()` and still holds a live
provisioner in memory. No gap; invariant 9 is a correct implementation-neutral
generalization of a concretely-verified constraint.

### 10. Hard-terminate MUST stop in-progress execution and destroy session state; caller MUST be able to learn afterward which path occurred
**CONFIRMED achievable.** `provisioner.kill()` (SIGKILL path, confirmed above) unconditionally
ends the process regardless of cooperative state — execution stops and state is destroyed by
construction (process death). "Caller MUST be able to learn... that hard-terminate... is
what occurred" is trivially satisfiable since the component doing the escalating already
knows, at the moment it escalates, which branch it took — no new capability required, just a
requirement to surface information the escalating logic already possesses.

### 11. Detached-execution observer MUST be fully attached and ready to receive before the triggering request is submitted
**CONFIRMED, and a precise implementation-neutral translation of a feasibility finding not
otherwise stated in the spec.** Feasibility Claim 4 identifies the ZMQ PUB "slow joiner"
problem: a SUB socket's subscription handshake is not instantaneous, and messages published
before a subscriber has "settled" are not retroactively delivered (no buffering/replay
across the connect gap). The spec's phrasing — "MUST be *fully attached and ready to
receive* output *before*" — correctly captures the "settled," not merely "subscribed,"
requirement the feasibility doc calls out, without naming ZMQ, PUB/SUB, or "slow joiner."
This is the correct behavioral abstraction of that constraint.
**Minor note:** the corresponding Verifiable Condition ("an output-observing mechanism
*attached* before the request is submitted observes all output...") drops the "and ready to
receive" qualifier present in invariant 11, reverting to bare "attached." Read literally,
this VC is slightly weaker than the invariant it's meant to verify and could be
(mis)satisfied by an observer that is attached-but-not-yet-settled. Recommend restoring the
"ready to receive" phrasing in the VC to keep it aligned with invariant 11.

### 12. Reattach/inspect MUST identify the most recent/current detached execution; requires retained identifying state beyond ordinary session identity
**CONFIRMED, directly validated by feasibility Claim 5.** The feasibility doc found exactly
this gap in the current implementation: the existing registry stores only
`{"connection_file", "pid"}` per kernel name, with no field for "the most recent async
execution's msg_id/output path" — for `attach` to work without the caller already holding
that info from the original submission, new persisted state
(`last_async_msg_id`/`last_async_output_file`) is required. Invariant 12's abstract framing
("requires the component to retain some minimal identifying state... beyond what ordinary
per-session identity already provides") is a correct generalization of that concrete finding.

### 13. Single "most recent" detached execution is sufficient scope (no full history required)
**CONFIRMED, matches feasibility's scope-bounding argument.** Feasibility Claim 5 notes that
because the shell channel serializes execution per kernel (already confirmed in
`factcheck-hang-investigation.md`), only one async execution can plausibly be in flight per
kernel at a time, so a single "last async" field — not a list/history — is sufficient. This
invariant states the same conclusion as an explicit, permanent-until-revisited scope
decision, correctly flagged as revisitable in Open Questions.

### 14. A busy/idle status query MUST be backed by persisted transition tracking; a stateless fresh query MUST NOT be assumed to reliably answer busy-vs-idle from the moment of query alone
**CONFIRMED, directly validated by feasibility Claim 5's `ls`-status discussion.** The
feasibility doc's independent read of `ipykernel/kernelbase.py`'s `_publish_status` call
sites found they are "all tied to request start/finish, not a timer" — i.e., status is
transition-triggered, not periodically re-announced, and a late/fresh subscriber has no
mechanism to recover a status transition that already happened before it connected. This
invariant's core claim — a fresh, no-memory status query cannot reliably distinguish
busy/idle without some persisted tracking — is exactly this finding, generalized correctly
without naming ZMQ, iopub, or `_publish_status`. This is also precisely the "periodic status
re-announcement" capability the task brief asked to check was not silently assumed to exist
— confirmed the spec does NOT assume it; it explicitly states the opposite.

### 15. A component offering busy/idle status MUST maintain state longer-lived than a single query; MUST NOT claim busy/idle capability while only doing process-alive checks
**CONFIRMED, and matches a concrete, currently-true gap in the existing implementation.**
`bin/pyxec ls` (`bin/pyxec:405-419`) currently reports only `running`/`dead` derived from
`_pid_alive`, i.e. exactly the "process-alive liveness checking" this invariant prohibits
being conflated with busy/idle status. Feasibility Claim 5 independently flags this as "a
real, non-trivial feasibility gap for the `ls` status column specifically," requiring either
a daemon-side status-caching subscriber or accepting the capability doesn't exist yet. The
spec's MUST NOT correctly rules out claiming this capability until the required persisted
state actually exists — consistent with the feasibility doc's conclusion, and does not
overclaim anything the current implementation can't back up.

---

## Known Limitations / Accepted Trade-offs section
All four bullets are directly supported by feasibility findings already covered above
(non-cooperative computation, grace-period race, hard-terminate state destruction,
reattach/status requiring new persisted state). No unsupported claims found. The bullet
"Until that state exists, the corresponding capabilities MUST be treated as absent, not as
degraded versions of themselves" is an accurate summary of the feasibility doc's own framing
(new infrastructure required, not a documentation-only fix).

## Open Questions section
All four questions (default time budget value, grace-period length, single-vs-history
detached-execution scope, whether hard-terminate is a required capability) are genuinely
undecided per the feasibility doc — none of them were resolved by that document, so leaving
them open is correct. No premature closure found.

## Verifiable Conditions section
Reviewed each condition against the corresponding invariant:
- All eight conditions are falsifiable behavioral assertions (no test-runner/implementation
  language leaked in).
- One wording concern: "Given a client that holds only session-address information..., a
  soft-cancel request submitted by that client **successfully signals** the in-progress
  execution to stop." This is ambiguous between "successfully transmits a stop-signal"
  (weaker, matches invariant 6 + Known Limitations' non-cooperative-computation carve-out)
  and "successfully makes the execution stop" (stronger, would contradict the Known
  Limitations bullet that soft-cancel cannot preempt non-cooperative computation). The
  intended reading is almost certainly the weaker one (this VC is meant to verify invariant
  6's capability claim, not invariant-8's success guarantee), but the phrasing doesn't hedge
  the way invariant 6 and the Known Limitations section do. Recommend rewording to
  "...successfully delivers a stop signal to the in-progress execution" to remove the
  ambiguity.
- The "attached" vs. "attached and ready to receive" gap noted under invariant 11 above
  applies here too.

---

## Boundary / neutrality check (specifier skill Step 6 checklist)

- **Named technology/library/class/file-path leakage into invariants:** none found. Scanned
  all of Purpose, Non-Goals, Core Mental Model, Behavioral Invariants, Known Limitations,
  Open Questions, and Verifiable Conditions for `jupyter_client`, `ipykernel`,
  `KernelManager`, `pyxec`, `ZMQ`/`PUB`/`SUB`/iopub, `msg_id`, `pid`, `SIGTERM`/`SIGINT`,
  connection-file, Python, or any other implementation-specific term. None present. The spec
  consistently uses generic terms ("session-address-only client," "progress signals,"
  "control channel" is notably *not* used — "escalation contract" instead). Passes.
- **Consumer/wrapper mentions:** none found (no CLI, no "invoking script," framed entirely
  as "invoking process"/"client"). Passes.
- **Every MUST falsifiable:** 13 of 15 numbered invariants are directly behavior-observable
  (per the Verifiable Conditions section, which maps to most of them). Two invariants (6 and
  9) contain a MUST that constrains *how the guarantee may be described/claimed* rather than
  a directly observable runtime behavior ("MUST NOT be described as depending on...", "MUST
  NOT claim a hard-terminate escalation guarantee unless..."). These are still falsifiable in
  a documentation-audit sense (inspect whether the implementation's soft-cancel path actually
  requires manager-level authority; inspect whether hard-terminate is claimed as guaranteed
  in the absence of the required state/channel) but are a different falsifiability *kind*
  than the others — worth flagging as a minor pattern inconsistency, not a violation, since
  both are load-bearing given the feasibility doc's central finding (the very trap of
  claiming a capability the underlying mechanism doesn't actually provide) and are the two
  invariants most directly protecting against silently reintroducing the KernelManager
  provisioner bug the feasibility doc found.
- **Implementation-neutral (no how-to-implement steps):** confirmed — every invariant states
  a required/forbidden observable outcome, never a step sequence (e.g., invariant 11
  requires attach-before-submit ordering as an *outcome constraint*, not "open a socket, call
  subscribe(), sleep 50ms, then send").

No boundary or neutrality violations found.

---

## Summary

| Count | Category |
|---|---|
| 13 | CONFIRMED (numbered invariants 1–6, 8–15 directly achievable and/or directly validated against feasibility-doc findings) |
| 1 | PARTIAL (invariant 7 — unconditional phrasing under-references invariant 9's conditioning; recommend explicit cross-reference) |
| 0 | REFUTED |
| 0 | UNVERIFIABLE |

Additional notes (not separate invariant verdicts, but affecting precision):
- Verifiable Conditions section: 2 wording notes (VC for invariant 11 drops "ready to
  receive"; VC for invariant 6 uses ambiguous "successfully signals... to stop" phrasing
  that should be tightened to "delivers a stop signal").
- No instance found where the spec implicitly assumes manager-level process control,
  periodic status re-announcement, or message replay to late subscribers "for free" — all
  three of those specific traps (named in the task brief) are explicitly and correctly
  guarded against by invariants 6/9, 14/15, and 11 respectively.
- No contradiction found between any spec invariant and any feasibility-doc verdict.

## What's unresolved

- Invariant 7's conditioning gap (above) is a wording/cross-reference fix, not a
  feasibility problem — the underlying behavior it describes is achievable once scoped
  correctly.
- The two Verifiable-Condition wording notes are precision issues, not feasibility
  blockers.
- Neither this fact-check nor the feasibility doc it's checked against involved a live
  kernel experiment; both are static source-path analyses. If empirical certainty is wanted
  before planning proceeds, the feasibility doc's own "highest-value experiment" suggestion
  (start a real kernel, send a raw control-channel `interrupt_request` from a separate
  process, confirm `KeyboardInterrupt` surfaces on iopub) still stands and would also
  exercise invariant 6/11's claims directly.

## What needs a decision

None of these findings block proceeding to planning — invariant 7 and the two VC wording
notes are precision edits within the spec itself, not open questions requiring your
resolution before planning starts. Recommend applying the invariant 7 cross-reference and
the two VC wording tweaks in a follow-up specifier pass; no re-investigation needed.
