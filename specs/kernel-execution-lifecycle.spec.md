# Kernel Execution Lifecycle Specification

> The key words MUST, MUST NOT, SHOULD, SHOULD NOT, MAY are used per RFC 2119.

## Purpose

This component provides a persistent execution session: a long-lived interpreter
process that accepts execution requests across multiple, separate invoking
processes and retains state (bindings, open resources, prior computation) between
requests. It defines the behavioral contract for submitting work to that session,
observing its progress, cancelling work that is misbehaving or no longer wanted,
and inspecting execution/session status — all from short-lived, stateless client
invocations that do not themselves persist between calls.

The problem this solves: without a defined contract, a caller submitting a
long-running or stuck execution has no way to tell "still working" apart from
"wedged," no way to safely stop only the current execution without destroying the
session's accumulated state, and no way to reliably learn the session's current
condition from a fresh, short-lived observation.

## Non-Goals

- This spec does not define how the persistent execution session is implemented,
  launched, or supervised as an operating-system process.
- This spec does not define a wire protocol, message format, or channel/transport
  mechanism used to communicate with the session.
- This spec does not define CLI syntax, flag names, output formats, or any
  consumer-facing invocation surface.
- This spec does not guarantee interruption of computation that is not
  cooperatively interruptible (e.g., work that never yields control back to a
  point where cancellation can be observed). See Known Limitations.
- This spec does not define resource limits (memory, CPU, wall-clock caps on the
  session itself) beyond the per-execution time budget described below.
- This spec does not cover multi-session orchestration, scheduling across
  multiple independent sessions, or session-to-session communication.

## Core Mental Model

- **Execution session**: a persistent, addressable unit of state that outlives
  any single invoking process. Multiple, temporally separate invocations MAY
  address the same session and observe state left behind by prior invocations.
- **Foreground (synchronous) execution request**: a request that is submitted
  and whose invoking process remains attached, waiting to observe the
  execution's progress and outcome before that process exits.
- **Detached (background) execution request**: a request that is submitted and
  whose triggering process is permitted to exit before the execution completes;
  the execution continues within the session, and its progress/outcome becomes
  observable later through a separate reattach/inspect operation.
- **Soft-cancel**: a cooperative request that computation currently in progress
  stop, without terminating the session or discarding session state. Soft-cancel
  requires the computation to reach a point where it can observe and act on the
  request; it is not guaranteed to succeed against non-cooperative computation.
- **Hard-terminate**: a non-cooperative, destructive action that ends the
  session's underlying process, unconditionally stopping any computation but
  also discarding all session state accumulated up to that point.
- **Status observation**: a query, from a fresh invocation with no memory of
  prior invocations, into the session's current condition (e.g., whether it is
  currently executing something or idle, whether its process is alive).

## Behavioral Invariants

### Execution time budgeting

1. A foreground execution request MUST be subject to a default total-duration
   time budget distinct from any per-message or per-progress-event idle window.
   A budget expressed purely as "no progress signal observed within N seconds"
   MUST NOT be conflated with "total execution exceeded N seconds" — an
   execution that continues to emit progress signals SHOULD NOT be treated as
   over-budget purely because of elapsed wall-clock time, unless a total-duration
   budget (separate from the idle window) is explicitly what is being enforced.
2. When a foreground execution exceeds its applicable time budget, the
   component MUST initiate the soft-cancel-then-hard-terminate escalation
   contract defined below, rather than silently abandoning observation while
   leaving the execution running unmanaged in the session.
3. The invoking process's own termination or disconnection (e.g., external
   cancellation of the process making the foreground request) MUST be treated
   as an implicit cancellation signal for the escalation contract, not ignored.
   A soft-cancel attempt MUST be made on behalf of an invoking process that is
   itself being externally cancelled, on a best-effort basis bounded by the
   same signal-handling constraints as any other cancellation trigger.

### Progress observability

4. During a foreground execution, the component MUST make incremental progress
   signals (e.g., streamed output, intermediate status) observable to the
   invoking process as they occur, rather than only after the execution
   completes. Progress observability MUST NOT depend on the execution having
   already finished.
5. Progress observation MUST be possible without first requiring any
   unrelated, queued work ahead of the current execution to complete or be
   drained.

### Soft-cancel / hard-terminate escalation contract

6. Soft-cancel MUST be achievable using only capabilities reachable from a
   session-address-only client — that is, a client that has only been given
   enough information to locate and communicate with the session, without
   assuming it also has ongoing management authority (such as ownership of the
   process that originally created the session) over the session's underlying
   process. The guarantee that soft-cancel works MUST be scoped to what such a
   minimally-privileged client can do; it MUST NOT be described as depending on
   process-level control that is not actually available to that client.
7. If soft-cancel does not result in the session returning to an idle,
   cancellable-request-accepting condition within a defined grace period, the
   component MUST escalate to hard-terminate as a fallback, where hard-
   terminate capability is available per invariant 9. Where invariant 9's
   required additional state/channel is not satisfied for a given deployment,
   this escalation contract MUST be documented as unavailable rather than
   silently unmet; invariant 7's MUST does not apply beyond that documented
   boundary.
8. The escalation contract in (7) is subject to an inherent, irreducible race:
   a soft-cancel signal MAY succeed and the session MAY return to idle at
   almost exactly the moment the grace period is judged to have expired. This
   spec explicitly accepts that hard-terminate MAY be invoked against a session
   that was, in fact, recovering. This is a documented trade-off, not a defect,
   and MUST NOT be treated as something a correct implementation is expected to
   fully eliminate.
9. Hard-terminate MUST be a required capability of any implementation of this
   component — it MUST NOT be offered as an optional or best-effort-only
   fallback. Reaching hard-terminate capability (i.e., being able to
   unconditionally end the underlying process regardless of its cooperative
   state) requires the component to hold or obtain additional identifying
   state about the session's underlying process, or a channel to whatever
   longer-lived entity retains that state — this state/channel MUST be
   established as part of the component's normal operation (e.g., at session
   creation), not treated as an optional add-on. Soft-cancel (invariant 6)
   remains achievable from a minimally-privileged, session-address-only
   client; hard-terminate's additional requirement MUST NOT be described as
   satisfiable from that same minimal capability without the additional
   state/channel in place.
10. Hard-terminate MUST cause any in-progress execution to stop and MUST be
    documented as destroying all session state. A caller MUST be able to learn,
    after the fact, that hard-terminate (rather than soft-cancel) is what
    occurred, since the state-loss consequence differs materially between the
    two outcomes.

### Detached execution ordering and reattach state

11. For a detached execution request, any mechanism intended to observe that
    execution's output MUST be fully attached and ready to receive output
    *before* the execution request that triggers that output is submitted. An
    implementation MUST NOT submit the triggering request first and attach an
    observer afterward, because output produced between submission and
    observer-attachment MAY be permanently unobservable (a subscribe-after-
    publish ordering gap, not a total-loss risk, but a real and avoidable one).
    This ordering constraint MUST be treated as an invariant of any detached-
    execution capability, not an incidental implementation detail.
12. A reattach/inspect operation for a detached execution MUST be able to
    identify, at minimum, the most recently submitted or currently in-flight
    detached execution for a given session. This requires the component to
    retain some minimal identifying state about that execution beyond what
    ordinary per-session identity already provides — a component MUST NOT
    claim reattach/inspect capability while relying only on identity
    information that was available before any detached execution was ever
    submitted.
13. Because a session accepts only one execution at a time (foreground and
    detached executions against the same session are always mutually exclusive
    in time — never concurrent), tracking a single "most recent/current"
    detached execution per session is the correct and sufficient scope for
    reattach/inspect, not merely a provisional assumption. The component MUST
    NOT be required to retain a history of past detached executions per
    session to satisfy this invariant.

### Status observation state

14. A status query that distinguishes "currently executing" from "idle" (as
    opposed to merely "underlying process alive" vs. "not alive") MUST be
    backed by some persisted tracking of execution-state transitions. A fresh,
    short-lived status query MUST NOT be assumed to reliably answer
    busy-vs-idle purely by observing the session at the moment of the query,
    because state-transition signals are transition-triggered (emitted once,
    at the moment of change) rather than continuously or periodically
    re-announced — a query arriving with no prior subscription MAY miss the
    signal that established the current state entirely.
15. A component that offers a busy/idle status capability MUST maintain that
    tracking state somewhere with a longer lifetime than a single stateless
    query invocation (e.g., a persistently-running observer or a durable
    record of the last known transition). A component MUST NOT claim
    busy/idle status capability while only implementing process-alive
    liveness checking.

## Known Limitations / Accepted Trade-offs

- Soft-cancel cannot preempt computation that does not cooperate with
  cancellation signals (e.g., computation that never returns control to a
  point where such a signal can be observed, or that is blocked in a way that
  is not responsive to the cancellation mechanism used). This is an accepted
  limitation, not a defect to be engineered around by this spec.
- The soft-cancel-to-hard-terminate grace-period race (invariant 8) is
  accepted as irreducible for any timeout-based escalation heuristic.
- Hard-terminate's destruction of all session state is accepted as the
  necessary cost of guaranteeing termination when soft-cancel fails or is
  unavailable; this spec does not require or promise any partial-state-
  preserving alternative to hard-terminate.
- Detached-execution reattach/inspect state (invariant 12) and busy/idle
  status tracking (invariant 14) both require the component to carry
  additional persisted state that a stateless, connection-only client cannot
  synthesize on its own. Until that state exists, the corresponding
  capabilities MUST be treated as absent, not as degraded versions of
  themselves.
- Hard-terminate (invariant 9) is a required capability of this component;
  this spec does not permit a deployment that offers soft-cancel with no
  hard-terminate fallback.

All previously open questions are now resolved: the default total-duration
budget (invariant 1) is 20 seconds, the grace period (invariant 7) is 5
seconds, single-most-recent detached-execution tracking (invariant 13) is a
permanent structural consequence of serialized execution rather than a
provisional scope choice, and hard-terminate (invariant 9) is a required
capability, not optional. No Open Questions section follows; none remain.

## Verifiable Conditions

- Given a foreground execution that continues to emit progress signals for a
  duration longer than any idle window but shorter than the total-duration
  budget (20 seconds by default), the execution is not cancelled on the basis
  of elapsed time alone.
- Given a foreground execution that exceeds the total-duration budget, a
  soft-cancel attempt is observably made before any hard-terminate action is
  taken.
- Given a foreground execution and an external cancellation of the invoking
  process, a soft-cancel attempt is observably made against the session before
  the invoking process's own exit is complete.
- Given a client that holds only session-address information (no process-level
  management authority), a soft-cancel request submitted by that client
  successfully delivers a stop signal to the in-progress execution.
- Given a soft-cancel signal that succeeds just after the grace period (5
  seconds by default) is judged to have expired, a hard-terminate action may
  still occur; this outcome is not treated as a contract violation.
- Given a hard-terminate action, the session's prior state (bindings, open
  resources, prior computation) is not observable in any subsequent execution
  against that session.
- Given a detached execution request, an output-observing mechanism fully
  attached and ready to receive output before the request is submitted
  observes all output produced by that execution, including output produced
  immediately after submission.
- Given a detached execution request, a subsequent reattach/inspect operation
  against the same session (with no other execution submitted in between)
  identifies that execution without requiring the caller to have retained the
  execution's identifying information from the original submission.
- Given a session that has just transitioned from idle to executing, a status
  query issued immediately afterward (by an observer with no prior connection
  to the session) reports "executing," not merely "process alive."
- Given a session status capability, a status query correctly distinguishes a
  session that is executing from one that is idle, in a case where both would
  report identical process-liveness.
