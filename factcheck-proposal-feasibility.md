# Fact-check: feasibility claims in `proposal-hang-handling-draft.md`

Scope: NEW feasibility claims made by the draft proposal (not already covered/CONFIRMED
in `factcheck-hang-investigation.md` or `session-hang-research.md`). Evidence sources:
- `bin/pyxec` (read in full, this repo)
- `jupyter_client`/`ipykernel` installed source at
  `/home/ignacio/.cache/uv/environments-v2/pyxec-b7c3d08854966418/lib/python3.13/site-packages/{jupyter_client,ipykernel}/`
- ZMQ PUB/SUB semantics (inferred from `connect.py`'s socket-type mapping + standard
  documented ZMQ behavior, not a live libzmq doc fetch)

No repo files modified; this is a standalone research artifact.

---

## Claim 1 — `get_iopub_msg(timeout=1)` polling instead of `timeout=60` is low-risk

**Verdict: CONFIRMED, no material downside.**

`jupyter_client/channels.py:226-235` (`ZMQSocketChannel.get_msg`):
```python
def get_msg(self, timeout=None):
    timeout_ms = None if timeout is None else int(timeout * 1000)
    ready = self.socket.poll(timeout_ms)
    if ready:
        return self._recv()
    else:
        raise Empty
```
- `socket.poll(timeout_ms)` blocks (libzmq/epoll under the hood) for up to `timeout_ms`;
  it does **not** busy-spin. Shortening the timeout from 60000ms to 1000ms means, in the
  worst case (no messages), one poll syscall per second instead of one per minute — a
  negligible overhead (bounded, not busy-wait).
- Real messages still return **immediately** the instant they're ready (`ready` becomes
  truthy the moment libzmq's internal queue has data) — shortening the idle-timeout
  branch does not add latency to real output. The draft's claim that "real
  stream/result output passes through immediately" is correct.
- No message-ordering risk: iopub delivery order between a single PUB (kernel) and a
  single SUB (client) connection is FIFO regardless of poll granularity; a shorter
  poll interval only affects how quickly *absence* of a message is noticed, not the
  order in which present messages are returned.
- No race condition specific to this change: `_drain`'s existing `msg_id` filter
  (`bin/pyxec:126`) already discards messages from other executions; that logic is
  untouched by the timeout value.

Net: this is a pure client-side loop-granularity change with no behavioral downside
found. Safe as described.

---

## Claim 2 — `interrupt_kernel()` + grace period + escalate to `shutdown_kernel(now=True)` is implementable with current jupyter_client API surface

**Verdict: PARTIALLY REFUTED as literally described — a load-bearing architectural gap not mentioned in the draft. The underlying *goal* is achievable, but not via the API call the draft names.**

The draft's mechanism section (and its own §3/§4 text) implies a `KernelManager`-style
`interrupt_kernel()` call from the `pyxec exec` client process. This does not work, for a
reason specific to `bin/pyxec`'s architecture:

- `interrupt_kernel()` is a method of `jupyter_client.KernelManager`
  (`manager.py:646-677`, `_async_interrupt_kernel`), and it is gated by
  `self.has_kernel`, defined at `manager.py:611-613` as:
  ```python
  @property
  def has_kernel(self):
      return self.provisioner is not None and self.provisioner.has_process
  ```
  `self.provisioner` is only ever set inside `_async_launch_kernel` (the `start_kernel()`
  code path, `manager.py:400-406`). **`load_connection_file()`/`load_connection_info()`**
  (`connect.py:522-596`) only populate `ip`/ports/`key` from the JSON file — they never
  touch `self.provisioner`.
- `bin/pyxec exec_code` (`bin/pyxec:390-398`) never constructs a `KernelManager` at all —
  only a `jupyter_client.BlockingKernelClient(connection_file=cf)`. Even if the proposal's
  implementation constructed a fresh `KernelManager(connection_file=cf)` (mirroring what
  `pyxec stop`'s fallback path already does at `bin/pyxec:341-343`), that manager's
  `has_kernel` would be `False` (no provisioner), so:
  - `interrupt_kernel()` hits the `else` branch of `_async_interrupt_kernel`
    (`manager.py:665-668`) and **raises `RuntimeError("Cannot interrupt kernel. No kernel
    is running!")`** — it does not signal anything.
  - `shutdown_kernel(now=True)` (`manager.py:521-556`) is *not* a clean no-op either but is
    effectively inert here: `if self.has_kernel: await self._async_interrupt_kernel()`
    (skipped) then `if now: await self._async_kill_kernel()` — and `_async_kill_kernel`
    (`manager.py:622-641`) itself is guarded by `if self.has_kernel:`, so it also does
    nothing. The provisioner/process info needed to actually signal the OS process lives
    **only in the memory of the daemon process** that originally called `start_kernel()`
    (the `pyxec start` process running `_run_kernel`'s `signal.pause()` loop,
    `bin/pyxec:191-253`) — it is not persisted to the connection file or the pyxec
    registry (`{"connection_file":..., "pid":...}`, `bin/pyxec:37-40`, where `pid` is the
    **daemon** process's pid, not necessarily distinguishable process info usable by
    `KernelManager.load_connection_file()` in a separate process).

  **This is very likely the root cause of a defect already observed empirically in
  `session-hang-research.md` Incident 2**: *"`pyxec stop luna; ps aux | grep ipykernel`
  shows the underlying ipykernel process still alive even after `pyxec stop` reported
  success — required an explicit `kill -9 <pid>`."* `pyxec stop`'s code path for a
  bare/auto-resolved connection file (`bin/pyxec:340-343`) is exactly the
  `KernelManager(connection_file=cf).shutdown_kernel(now=True)` pattern shown above to be
  an inert no-op when there's no live provisioner — consistent with the field evidence.
  (`pyxec stop <name>` for a registered name instead does `os.kill(pid, SIGTERM)` directly
  at `bin/pyxec:331`, bypassing this bug — but that pid is the **daemon** process, which
  installs its own `SIGTERM`→`km.shutdown_kernel(now=True)` handler,
  `bin/pyxec:246-252`; that call *does* run inside the daemon process, where `km` *does*
  have a live provisioner, so that path is sound. The broken path is specifically
  the "resolve straight to connection file, build a throwaway `KernelManager`, and expect
  it to control the kernel process" pattern — exactly what claim 2/3's proposed
  interrupt-on-timeout logic would need from inside a separate, short-lived `pyxec exec`
  process, since `pyxec exec` has no channel back into the daemon's live `KernelManager`.)

**There is, however, a genuinely working alternative mechanism, not mentioned in the
draft, that achieves the same goal without touching `KernelManager` at all:**

`ipykernel`'s control-channel handler for `interrupt_request` is registered
unconditionally, independent of `kernel_spec.interrupt_mode`
(`ipykernel/kernelbase.py:286,291,315-317,370`, dispatch table built from
`control_msg_types` which includes `"interrupt_request"` regardless of interrupt mode).
The handler itself (`kernelbase.py:1057-1075`, `interrupt_request`) calls
`self._send_interrupt_children()` (`kernelbase.py:1040-1055`), which does
`os.killpg(pgid, SIGINT)` (falling back to `os.kill(pid, SIGINT)`) **against the kernel's
own process/pgid, from inside the kernel process itself**. Crucially, sending this
message requires only:
- A `session` object (present on any `BlockingKernelClient`), and
- A `control_channel` (already started by `bin/pyxec:392`'s existing
  `client.start_channels()` call, whose default arguments include `control=True`,
  `jupyter_client/client.py:290-315`) — **no code change needed to enable this channel**.

i.e. the fix is: `client.control_channel.send(client.session.msg("interrupt_request",
content={}))` from the plain `BlockingKernelClient` already constructed in
`exec_code` — no `KernelManager`, no provisioner, no pid tracking required. This is
exactly the mechanism `KernelManager._async_interrupt_kernel`'s `interrupt_mode ==
"message"` branch uses internally (`manager.py:669-672`), just invoked manually by a
plain client instead of routed through a `KernelManager` that (per above) can't be
constructed with live process state from a separate CLI invocation anyway.

**Grace-period / idle-matching mechanism itself: CONFIRMED implementable, race
acknowledged but not fatal.** `_drain`'s existing `parent_header.msg_id` filter
(`bin/pyxec:126`) already gives exact matching of "does *this* execution's `status:idle`
arrive" — no new infrastructure needed for that part. `KeyboardInterrupt` surfaces as a
normal `error` iopub message + traceback + `idle`, exactly like any other exception
(`ipykernel`'s standard execute-request error/idle publishing path, already CONFIRMED in
`factcheck-hang-investigation.md` claims 6/10) — no special-casing needed. The genuine,
irreducible race the draft doesn't call out: if `idle` is emitted by the kernel a moment
*after* the grace period is judged to have expired (e.g. iopub delivery/GC jitter), the
caller could hard-kill a kernel that was in fact recovering — inherent to any
timeout-based heuristic, not a blocker, but should be documented as an accepted
trade-off, not treated as race-free.

**Escalation to `shutdown_kernel(now=True)` after a failed grace period has the same
provisioner-less-KernelManager problem as above** — if implemented from a fresh
`pyxec exec`-side `KernelManager(connection_file=cf)`, this call will silently do
nothing (see above), not actually kill the process. A working hard-kill fallback needs
either (a) a message/IPC path into the daemon process (which holds the live
`KernelManager`) to ask it to kill its own kernel, or (b) direct OS-level
`os.killpg`/`os.kill(pid, SIGKILL)` using a pgid/pid that the registry would need to
additionally track (see Claim 5 below — this is new state not currently in
`{"connection_file","pid"}`). **This is the single most important correction to the
draft**: the escalation path as described ("shutdown_kernel(now=True) only if...") is not
implementable as a literal `KernelManager` call from the `exec` client; it requires new
plumbing to reach either the daemon's live manager or the actual kernel subprocess pid.

---

## Claim 3 — SIGINT/SIGTERM handler in the `pyxec exec` client calling `interrupt_kernel()` before exit is safe/sound

**Verdict: Mechanism sound *once corrected to use the control-channel `interrupt_request` send from Claim 2*, not literal `interrupt_kernel()`. No new reentrancy/cleanup hazard found beyond the general ones already common to Python CLI signal handling.**

- Python signal handlers registered via `signal.signal()` execute as ordinary Python
  bytecode on the main thread, dispatched at the next bytecode-boundary check — not true
  hardware-interrupt-context execution. This means arbitrary Python/ZMQ calls (session
  message construction, `control_channel.send()`) are safe to make from inside the
  handler, unlike the strict async-signal-safety constraints on C-level signal handlers.
  This is standard, well-documented CPython behavior, not something specific to
  jupyter_client.
- Worst-case latency before the handler runs: bounded by how long the main thread is
  blocked in a C call between bytecode checks. The dominant blocking call in `exec_code`'s
  path is `client.get_iopub_msg(timeout=...)` (`_drain`'s loop) — with Claim 1's proposed
  1s poll timeout, this bounds signal-handling latency to ~1s worst case, a positive
  synergy between claims 1 and 3/4 not called out in the draft but worth noting as a
  reason to land them together.
- Reentrancy: the draft already accounts for a second signal within a short window
  escalating to hard kill — this is the standard, correct pattern (no gap found).
- Interaction with the existing `finally: client.stop_channels()` (`bin/pyxec:397-398`):
  no conflict found. `stop_channels()` (`client.py:317-333`) individually checks
  `is_alive()` per channel before stopping — idempotent enough that calling
  `control_channel.send()` from the handler and then falling through to the existing
  `finally` block's `stop_channels()` is safe sequencing, provided the handler doesn't
  itself call `stop_channels()` (it shouldn't need to — sending on an already-open
  control channel is enough; cleanup can be left to the `finally` as today).
- The one correction needed (inherited from Claim 2): the handler must call the
  raw `client.control_channel.send(client.session.msg("interrupt_request", content={}))`
  path, not `KernelManager.interrupt_kernel()` — the latter is not constructible with live
  process state from the `exec` client process as shown above.

---

## Claim 4 — Async exec-to-file (daemonized background drain) is architecturally consistent with existing `_daemonize`

**Verdict: CONFIRMED as a reusable pattern; one concrete, previously-unflagged implementation risk identified (ZMQ PUB "slow joiner" race), plus a correctly-anticipated design choice in the draft that avoids a second risk.**

- `_daemonize(name)` (`bin/pyxec:152-185`) is a generic double-fork-detach helper already
  decoupled from kernel-launch specifics — it takes a `name` (used only for the log file
  path) and returns a write-fd for the "ready" handshake back to the parent. Nothing in
  it is kernel-manager-specific; it's directly reusable for a detached drain-to-file loop
  (fork, `setsid()`, redirect stdout/stderr, then loop draining iopub to the target file
  instead of stdout). This part of the claim holds structurally.
- **Multi-subscriber safety, confirmed via source-level ZMQ semantics**: iopub is a
  kernel-side `zmq.PUB` socket; every client (`jupyter_client/connect.py:310`,
  `port_names` mapping `"iopub": zmq.SUB`) connects its own independent `zmq.SUB` socket
  and subscribes to everything (`connect.py:663-666`, `sock.setsockopt(zmq.SUBSCRIBE,
  b"")`). Standard ZMQ PUB/SUB fan-out semantics mean multiple concurrent SUB sockets
  each receive their own independent copy of every published message — a foreground
  `pyxec exec`'s drain loop, a background async drain daemon, and a future `pyxec attach`
  reader can all subscribe concurrently to the same kernel's iopub PUB socket without
  contention or mutual interference. No conflict with the existing kernel daemon.
- **Unflagged risk: ZMQ PUB "slow joiner" problem.** A `zmq.SUB` socket's subscription
  handshake is not instantaneous relative to socket creation; messages published by a
  `PUB` socket before a given `SUB` socket's connection has fully settled are not
  retroactively delivered to that subscriber (no buffering/replay across the connect
  gap for messages published prior to the subscriber's join). For `--async`, if the
  implementation sends `execute_request` (on the shell channel) *before* the
  detached drain loop's iopub `SUB` socket has connected and settled, the earliest
  `status:busy` and any immediate stream output could be silently dropped. The
  correct sequencing is: construct and start the drain process's iopub channel (and
  ideally let it settle briefly) **before** submitting the `execute_request`, not
  after forking a daemon post-submission. This is a concrete implementation
  constraint the draft does not mention.
- **Design choice in the draft that correctly sidesteps a related risk**: the draft
  proposes `pyxec attach` as mostly "tail -f the file directly, since it is a plain
  file" rather than a fresh iopub subscription per `attach` invocation. This is the
  right call — if `attach` instead opened a new, separate iopub `SUB` socket after the
  fact, it would suffer the same slow-joiner gap for anything already published,
  and would also duplicate the effort of the drain loop already writing to the file.
  Delegating to the drain loop's file output (already-fully-buffered by the time
  `attach` reads it) avoids re-litigating the subscription-timing problem per reattach.

---

## Claim 5 — `pyxec cancel`/`pyxec attach` fit the existing registry model without new state-tracking infrastructure

**Verdict: PARTIALLY REFUTED. `cancel` needs no new infrastructure. `attach` (and the `ls` busy/idle status line also listed in the draft's CLI-surface table) does require new state beyond `{"connection_file","pid"}`.**

- **`pyxec cancel [name]`**: fits cleanly. It only needs to resolve a kernel the same way
  `stop`/`exec` already do (`_resolve_kernel`, `bin/pyxec:75-101`) and then send the raw
  control-channel `interrupt_request` (Claim 2/3's corrected mechanism) — no
  `KernelManager`, no provisioner, no new registry fields. Zero new state-tracking
  infrastructure needed for this one, confirming that part of the claim.
- **`pyxec attach <name> [msg_id]`**: the draft itself hedges with an optional `[msg_id]`
  argument and an escape hatch ("or just `tail -f` the file directly"), which suggests
  awareness that this isn't fully free — but doesn't spell out what's actually missing.
  Concretely: the current registry entry (`_register`, `bin/pyxec:37-40`) stores only
  `{"connection_file": ..., "pid": ...}` per kernel name. There is no field for "the most
  recent (or currently in-flight) async execution's `msg_id`/output file path." For
  `pyxec attach <name>` to work **without** requiring the caller to already have the
  `msg_id`/path from the original `--async` submission's returned JSON (i.e., for it to
  be a genuinely convenient reattach primitive and not just a documented `tail -f`
  wrapper), `bin/pyxec` needs new persistent state per kernel: at minimum
  `{"last_async_msg_id": ..., "last_async_output_file": ...}` written on each
  `--async` submit. This is a small, additive change (the registry already stores
  arbitrary JSON dicts, `_register`/`_load_entry`, so schema extension is low-risk/
  low-effort) — but it is new infrastructure, not something the existing
  `_resolve_kernel`/`_load_entry` model already provides. Because the shell channel
  serializes execution per kernel (already CONFIRMED in `factcheck-hang-investigation.md`
  claim 3), only one async execution can plausibly be in flight per kernel at a time, so
  a single "last async" field (not a list/history) is sufficient — worth noting as a
  scope-bounding simplification, not a gap.
- **Adjacent, not-one-of-the-5-headline-claims but present in the draft's own
  summary table**: `pyxec ls` adding "busy/idle status (from last known iopub status)".
  This has the same class of gap, arguably worse: `ls` is a short-lived, stateless CLI
  invocation (`bin/pyxec:405-419`) with no mechanism today to know "the last iopub status"
  because nothing persists iopub status transitions anywhere between invocations. This
  requires either (a) the long-lived kernel daemon process itself maintaining a small
  iopub-subscriber thread that caches the last `status` transition to a state file
  (new infrastructure: a background subscriber inside `_run_kernel`, plus a status
  cache file), or (b) `ls` opening a fresh iopub `SUB` connection per invocation and
  polling briefly — which, per Claim 4's slow-joiner analysis, will not reliably see
  "current" status unless the kernel periodically re-broadcasts it (it does not; iopub
  `status` messages are transition-triggered, not heartbeat-repeated,
  `ipykernel/kernelbase.py` `_publish_status` call sites are all tied to request
  start/finish, not a timer). This is a real, non-trivial feasibility gap for the `ls`
  status column specifically, separate from and larger in scope than the `attach` gap.

---

## Summary table

| # | Claim | Verdict |
|---|-------|---------|
| 1 | `timeout=1` polling is low-risk vs `timeout=60` | CONFIRMED — bounded overhead (~1 poll syscall/s), no latency cost to real output, no ordering/race issue |
| 2 | `interrupt_kernel()` + grace period + `shutdown_kernel(now=True)` escalation implementable as described | PARTIALLY REFUTED — `KernelManager(connection_file=cf)` has no provisioner from a separate CLI process (`has_kernel` False), so both `interrupt_kernel()` and `shutdown_kernel(now=True)` are inert/erroring when built that way (likely root cause of the observed `pyxec stop` leaving the ipykernel process alive in Incident 2). A working alternative exists — raw control-channel `interrupt_request` via the existing `BlockingKernelClient`, needing no `KernelManager` — but the draft doesn't name it, and the hard-kill escalation tier still needs new plumbing (daemon IPC or tracked pid/pgid) not present today. Grace-period msg_id matching itself is sound and already supported by `_drain`'s existing filter. |
| 3 | SIGINT/SIGTERM handler calling `interrupt_kernel()` before exit is safe | Mechanism sound (Python signal handlers run as regular bytecode-boundary calls, no C-level async-signal-safety constraint; no conflict with existing `finally: stop_channels()`), *conditional* on using the corrected control-channel send from Claim 2 rather than literal `interrupt_kernel()`. Bonus: pairs well with Claim 1's shorter poll, bounding signal-handling latency to ~1s. |
| 4 | Async exec-to-file reusing `_daemonize`, safe multi-subscriber iopub | CONFIRMED reusable `_daemonize` pattern; CONFIRMED ZMQ PUB/SUB fan-out makes concurrent subscribers (foreground drain + async daemon + attach) safe. New risk identified: PUB "slow joiner" — drain loop's iopub SUB must be connected/settled *before* `execute_request` is sent, or early messages can be silently dropped. Draft's choice to make `attach` a file-tail rather than a fresh iopub subscription correctly avoids a second instance of this same risk. |
| 5 | `cancel`/`attach` need no new infrastructure beyond `_resolve_kernel`/`_load_entry` | PARTIALLY REFUTED — `cancel` needs nothing new. `attach` needs a new per-kernel registry field (`last_async_msg_id`/`last_async_output_file`) to work without requiring the caller to already hold that info; low-effort but real. The draft's own CLI-surface table also lists an `ls` busy/idle status column requiring materially larger new infrastructure (a persistent iopub-status cache, maintained by either the daemon or a periodic subscriber), not covered by existing registry/connection-file mechanisms at all. |

## What's unresolved / residual risk

- No live experiment was run (no kernel was started/interrupted/killed during this
  review) — all conclusions are static source-path analysis of the installed
  `jupyter_client`/`ipykernel` at the pinned environment
  (`pyxec-b7c3d08854966418`), consistent with how `factcheck-hang-investigation.md`
  scoped its own analysis. If empirical certainty is wanted before implementing, the
  highest-value experiment is: start a real kernel via `pyxec start`, from a *separate*
  process construct `BlockingKernelClient(connection_file=cf)`, call
  `client.control_channel.send(client.session.msg("interrupt_request", content={}))`
  during a long-running cell, and confirm (a) `KeyboardInterrupt` surfaces on iopub and
  (b) a parallel attempt via `KernelManager(connection_file=cf).interrupt_kernel()`
  indeed raises `RuntimeError` as predicted from source.
- Did not independently verify pyzmq's exact behavior when a signal arrives while a
  Python thread is blocked inside `socket.poll()`'s C call (i.e., whether libzmq's poll
  is interrupted promptly on EINTR or only checked at fixed intervals) — the claim in
  Claim 3 about ~1s worst-case latency assumes reasonably prompt signal delivery through
  that C call; not traced at the libzmq/pyzmq C-extension level, only inferred from
  general Python signal-handling documentation.
- Whether `bin/pyxec`'s `_default_name()`/registry model would need any change to
  disambiguate multiple concurrent async execs *across different kernels* (not within
  one kernel — already argued to be moot given shell-channel serialization) was not
  examined in depth; likely fine as one-registry-entry-per-kernel-name already handles
  this, but worth a second look when actually implementing `attach`.
