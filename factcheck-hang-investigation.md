# Fact-check: pyxec hang/timeout/interrupt claims

Scope: verified against
- `bin/pyxec` in this repo (read directly)
- installed `jupyter_client` and `ipykernel` source at
  `/home/ignacio/.cache/uv/environments-v2/pyxec-b7c3d08854966418/lib/python3.13/site-packages/{jupyter_client,ipykernel}/`
- `uv` source at `/home/ignacio/s/uv` (git tag `0.11.8`, matching the installed
  `uv --version` → `uv 0.11.8`), specifically `crates/uv/src/commands/project/run.rs`
  and `crates/uv/src/child.rs`

No `plan.md` / `progress.md` exist in this repo (checked at the given paths — not found).
This is a standalone fact-check; no repo files were modified.

---

## Cluster A — pyxec CLI behavior (bin/pyxec)

### 1. `_drain()` uses `get_iopub_msg(timeout=60)` in a loop — per-message idle timeout, not total execution timeout
**CONFIRMED.**
`bin/pyxec:118-149`:
```python
def _drain(client, msg_id, quiet=False):
    had_error = False
    while True:
        msg = client.get_iopub_msg(timeout=60)
        ...
```
`jupyter_client/blocking/client.py` docstring: *"`get_[channel]_msg()` methods wait for and
return messages on channels, raising `queue.Empty` if no message arrives within `timeout`
seconds."* The underlying implementation (`jupyter_client/channels.py`, `ZMQSocketChannel.get_msg`,
lines ~226-235) does `self.socket.poll(timeout_ms)`; if nothing arrives it `raise Empty`. Every
loop iteration re-arms a fresh 60s window, so 60s is an idle/per-message gap timeout — a
long-running execution that keeps emitting stdout at least every 60s (or any iopub traffic)
will never trip it, no matter its total wall-clock duration. Confirmed exactly as claimed.

### 2. Uncaught `queue.Empty` crashes `pyxec exec`; kernel keeps running server-side
**CONFIRMED.**
`bin/pyxec` has no `try/except` around `_drain`'s `get_iopub_msg` call, nor around the call
site in `exec_code` (`bin/pyxec:390-399`, `_run_kernel`'s setup path at 236-237). `Empty` is
`queue.Empty` (imported as `from queue import Empty` in `jupyter_client/channels.py:9`), and
it propagates uncaught out of `pyxec exec`, producing a traceback and non-zero exit for the
CLI process. This is a pure client-side read timeout: nothing in this path sends any
message to the kernel to interrupt/cancel it (`get_msg` is a read-only poll+recv), so the
kernel process continues executing the submitted code after the client dies. Confirmed.

### 3. Shell channel processes execute_requests serially/FIFO; a subsequent `pyxec exec` queues behind a stuck one
**CONFIRMED.**
`ipykernel/kernelbase.py:596-621` (`shell_main`): each shell message (including
`execute_request`) is processed under `async with asyncio_lock:` before calling
`dispatch_shell`. The comment at 613-616 states explicitly:
*"Whilst executing a shell message, do not accept any other shell messages on the same
subshell, so that cells are run sequentially."* `jupyter_client`'s `BlockingKernelClient.execute()`
does not pass a `subshell_id`, so all `pyxec exec` invocations against one kernel share the
main subshell's single asyncio lock — a second `execute_request` cannot begin until the
kernel finishes (or is interrupted out of) the first. A new `pyxec exec` process would
start its own fresh 60s idle-window `_drain` loop, but since the kernel is still busy on the
prior request and won't emit a `status: idle` for the new `msg_id` until the queue clears,
the new process is equally exposed to claims 1–2. Confirmed.

### 4. No `--timeout`, no `cancel`/`interrupt` subcommand, no busy/idle reporting; `ls` only shows pid alive/dead
**CONFIRMED.**
Full CLI surface enumerated (`bin/pyxec`, `@cli.command()` decorators at lines 275(`start`),
314(`stop`), 352(`exec`), 403(`ls`)): only `start`, `stop`, `exec`, `ls` exist. No `timeout`
option anywhere in the file (`grep -n "timeout"` hits are only the two hardcoded
`get_iopub_msg(timeout=60)` / `wait_for_ready(timeout=...)` calls internal to `_drain` and
setup/exec). No `interrupt`/`cancel`/`kill -INT` subcommand. `ls` (lines 403-417) calls
`_pid_alive(pid)` (`os.kill(pid, 0)` liveness probe, lines 67-72) and reports only
`running`/`dead` — it never queries iopub `status` messages or any busy/idle state.
Confirmed exactly as claimed.

### 5. Only recovery path is `pyxec stop` (hard SIGTERM → `shutdown_kernel(now=True)`) + fresh `pyxec start`, losing all state
**CONFIRMED.**
`_run_kernel`'s installed handler (`bin/pyxec:246-252`):
```python
def _shutdown(*_):
    _unregister(name)
    km.shutdown_kernel(now=True)
    sys.exit(0)
signal.signal(signal.SIGTERM, _shutdown)
signal.signal(signal.SIGINT, _shutdown)
```
`pyxec stop` (lines 328-343) sends `SIGTERM` to the daemon pid directly, or calls
`km.shutdown_kernel(now=True)` on the resolved connection file. In
`jupyter_client/manager.py:522-561` (`_async_shutdown_kernel`), `now=True` explicitly
*"skips the first, nice shutdown attempt"* and goes straight to `_async_kill_kernel()` —
a forceful kill via the provisioner (SIGKILL-class termination, `provisioner.kill()`), not
a graceful `shutdown_request`. There is no partial-restart or state-preserving path in
`bin/pyxec`; `start` always begins a brand-new kernel process, so all variables/imports/
open connections from the killed kernel are lost. Confirmed exactly as claimed.

---

## Cluster B — jupyter_client capabilities

### 6. `interrupt_kernel()` for `interrupt_mode: "signal"` sends SIGINT to the kernel process; raises `KeyboardInterrupt` in running code at the next bytecode check
**CONFIRMED** (mechanism); the "next bytecode check" phrasing is standard CPython behavior, not jupyter_client-specific.
`jupyter_client/manager.py:646-677` (`_async_interrupt_kernel`):
```python
if interrupt_mode == "signal":
    await self._async_signal_kernel(signal.SIGINT)
elif interrupt_mode == "message":
    ...
```
`_async_signal_kernel` (679-694) delegates to `provisioner.send_signal(signum)`.
`LocalProvisioner.send_signal` (`provisioning/local_provisioner.py:70-93`) prefers
`os.killpg(self.pgid, signum)` (process-group signal), falling back to
`self.process.send_signal(signum)` (single pid) only if no pgid or `killpg` raises `OSError`.
This is indeed the same mechanism Jupyter's classic "Interrupt Kernel" UI action uses
(same `KernelManager.interrupt_kernel()` API, used identically by `jupyter_server`/
`notebook`). SIGINT delivered to a CPython process raises `KeyboardInterrupt` at the next
point the interpreter checks pending signals (between bytecode instructions on the main
thread) — this is documented CPython `signal` module behavior, not something
jupyter_client controls or overrides. Confirmed.

### 7. `interrupt_mode: "message"` kernels get an `interrupt_request` over a separate control channel instead of a signal
**CONFIRMED.**
Same block, `manager.py:669-672`:
```python
elif interrupt_mode == "message":
    msg = self.session.msg("interrupt_request", content={})
    self._connect_control_socket()
    self.session.send(self._control_socket, msg)
```
This uses `self._control_socket` — a distinct ZMQ socket/channel from the shell channel
used for `execute_request`. Confirmed exactly as claimed. (Regular ipykernel-based Python
kernels use `interrupt_mode: "signal"` by default; `interrupt_mode: "message"` is for
kernels that can't be signaled, e.g. some remote/Windows kernel setups.)

### 8. SIGINT-based interrupt works independent of shell-channel backlog
**CONFIRMED** (by construction/mechanism, not a runtime experiment).
The signal path (`os.killpg`/`process.send_signal`) is an OS-level signal delivered directly
to the kernel process (or its process group) via `os.kill`-family syscalls — it does not
travel over the ZMQ shell socket or go through the kernel's shell-message dispatch queue at
all. It is delivered and processed by the OS/interpreter's signal-handling path regardless
of how many `execute_request`s are queued on the shell channel. This is consistent with the
whole point of using signals for interrupt (documented in the jupyter_client source comment
at `manager.py:647-651`: *"Unlike `signal_kernel`, this operation is well supported on all
platforms"* — i.e., signal delivery bypasses the message protocol entirely). Confirmed.

### 9. SIGINT does not preempt native/C-extension GIL-holding calls or genuinely uninterruptible blocking syscalls
**CONFIRMED** — this is standard CPython/OS semantics, not jupyter_client-specific, and is
not something jupyter_client's source can override. Python signal handlers only run on the
main thread between bytecode instructions; a C extension that holds the GIL in a long
`Py_BEGIN_ALLOW_THREADS`-free loop, or a blocking syscall that doesn't get interrupted
(varies by syscall/OS — some syscalls restart or ignore delivered-but-unhandled signals
under certain conditions), will not yield to the pending `KeyboardInterrupt` until it
returns control to the interpreter loop. No claim contradicts this; it's a correct general
caveat about the limits of SIGINT-based interrupt for CPython kernels. Confirmed as
generally true; no jupyter_client/CPython documentation found asserting otherwise.

### 10. iopub broadcasts `status` busy/idle asynchronously; pollable without waiting behind shell channel
**CONFIRMED.**
`ipykernel/kernelbase.py`: `_publish_status` (lines 647-658) sends `{"execution_state": status}`
over `self.iopub_socket` — a distinct ZMQ PUB socket, separate from the shell
ROUTER/DEALER socket. Status transitions are published at multiple points independent of
shell-channel state, e.g. `_publish_status("busy", "shell")` at request start (line 429)
and `_publish_status_and_flush("idle", ...)` at completion (lines 449/462/494), plus a
separate busy/idle pair for the control channel (365/385). Because iopub is a separate ZMQ
socket/channel object in both `jupyter_client` (`iopub_channel` vs `shell_channel`,
`channels.py`) and the kernel side, a client can call `get_iopub_msg()` (or poll it) at any
time without needing anything from the shell channel to unblock first. Confirmed.

### 11. No built-in per-execution wall-clock timeout in jupyter_client; must be hand-built
**CONFIRMED.**
Searched `client.py`, `blocking/client.py`, `manager.py`, `channels.py` for any
cumulative/wall-clock execution timeout API — none exists. The only timeout primitives are
per-`get_msg` idle timeouts (`timeout` param on `get_iopub_msg`/`get_shell_msg`/etc.,
raising `Empty` per call) and `wait_for_ready(timeout=...)` (start-up only,
`client.py` `_async_wait_for_ready`). There is no `execute(..., timeout=...)` parameter that
enforces total duration, and no automatic call to `interrupt_kernel()` on timeout anywhere
in the library. The claimed pattern (poll iopub with short per-message timeouts, accumulate
elapsed wall time across the loop, call `interrupt_kernel()` once a budget is exceeded) is
exactly the kind of code a caller has to write themselves — nothing in this library does it
for you. Confirmed.

---

## Cluster C — `uv run` process/signal model (speculative claim, now resolved)

### 12. Does SIGINT reach the actual `ipykernel_launcher` process when launched via `uv run python -m ipykernel_launcher`, given `uv run` doesn't `execve`-replace itself?

**Verified — the claimed risk does not materialize, for two independent reasons. Overall: REFUTED as a practical failure mode, though the claim's factual premise (uv doesn't exec-replace) is correct.**

**a) uv's process model:** `uv run` (`crates/uv/src/commands/project/run.rs:1341-1345`, in
the checked-out `~/s/uv` repo at tag `0.11.8`, matching installed `uv 0.11.8`) does a plain
`Command::spawn()` and then calls `run_to_completion(handle)` — it does **not** `execve`
itself into the target interpreter. So the process tree really is `uv` → child
`python -m ipykernel_launcher`, confirming the claim's premise.

**b) But signal delivery is doubly covered, so it doesn't matter:**
- `jupyter_client`'s `launcher.py` (lines ~144-151) explicitly sets `start_new_session=True`
  when spawning the kernel command (i.e. the `uv run ...` process becomes a new session/
  process-group leader), with the comment: *"This makes it easier to interrupt the kernel,
  because we want to interrupt the whole process group."* `LocalProvisioner.launch_kernel`
  then records `self.pgid = os.getpgid(self.process.pid)` — the pgid of that `uv run`
  process/session.
- `LocalProvisioner.send_signal` preferentially does `os.killpg(self.pgid, signum)` —
  signaling the **entire process group**, not just the top pid.
- `uv run`'s own child (`ipykernel_launcher`) is spawned as a plain `Command::spawn()` with
  no `process_group`/`setsid` override anywhere in `crates/uv/src/commands/project/run.rs`
  or `crates/uv/src/child.rs` (grepped for `process_group|new_session|setsid` — no hits). By
  default a spawned child inherits its parent's process group, so `ipykernel_launcher`
  stays in the *same* process group as `uv run` (the group created by jupyter_client's
  `start_new_session=True`). `os.killpg` therefore delivers SIGINT directly to
  `ipykernel_launcher` regardless of what `uv` itself does with the signal.
- Independently, `uv`'s own signal handler (`crates/uv/src/child.rs:139-169`) *also*
  explicitly forwards SIGINT to its child when it determines the child wasn't already
  reached by the terminal driver: `if child_pgid == parent_pgid && is_interactive { continue }`
  else forward via `signal::kill(child_pid, SIGINT)` after a 200ms grace delay. Since the
  kernel process's stdin is not a TTY (`is_interactive = stdin().is_terminal()` is false for
  a daemonized/piped kernel process), `uv` takes the "forward" branch and redundantly
  re-signals its child ~200ms later.

Net effect: `ipykernel_launcher` receives SIGINT (a) immediately via `killpg` targeting the
shared process group, and (b) again ~200ms later via uv's own explicit forwarding logic.
Both paths independently guarantee delivery to the actual Python interpreter process, so the
speculative failure mode in claim 12 (signal stuck at the `uv run` wrapper, never reaching
the target code) does not occur with the current uv/jupyter_client combination. This was
verified by reading the actual uv source at the exact installed version (`0.11.8`), not
assumed from docs/changelog.

**Caveats / residual risk (not fully verified, flagged rather than asserted):**
- Not run as a live experiment — this is a static-code-path proof (uv source + jupyter_client
  source), not an empirical trace of an actual `pyxec start --cmd 'uv run python -m
  ipykernel_launcher'` process tree confirming pgid inheritance at runtime. `strace`/`ps
  -o pid,pgid,cmd` on a live kernel would be the empirical confirmation; not performed here
  (task scope was source-level fact-checking).
- If a future `uv` version starts creating a new session/process group for its own child
  (e.g., for job-control reasons), this analysis would need re-checking — the mitigation
  currently relies on both `killpg`'s process-group scope *and* uv's own forwarding logic
  agreeing that the child stays in-group.
- This analysis applies to Unix/Linux specifically (`#[cfg(unix)]` block in `child.rs`); no
  claim made about Windows kernels using `uv run`.

---

## Summary table

| # | Claim | Verdict |
|---|-------|---------|
| 1 | `_drain` timeout is per-message idle, not total | CONFIRMED |
| 2 | Uncaught `Empty` crashes client; kernel keeps running | CONFIRMED |
| 3 | Shell channel serial/FIFO → next exec queues behind stuck one | CONFIRMED |
| 4 | No `--timeout`/`cancel`/interrupt/status in pyxec | CONFIRMED |
| 5 | Only recovery = hard `stop` (`now=True`) + fresh `start`, state lost | CONFIRMED |
| 6 | `interrupt_kernel()` signal mode = SIGINT → KeyboardInterrupt | CONFIRMED |
| 7 | `interrupt_mode: "message"` → control-channel `interrupt_request` | CONFIRMED |
| 8 | Signal-based interrupt bypasses shell-channel backlog | CONFIRMED |
| 9 | SIGINT can't preempt GIL-holding native calls/uninterruptible syscalls | CONFIRMED (general CPython/OS fact) |
| 10 | iopub status busy/idle async, independent of shell channel | CONFIRMED |
| 11 | No built-in execution wall-clock timeout in jupyter_client | CONFIRMED |
| 12 | `uv run` non-exec model could strand SIGINT at wrapper | Premise CONFIRMED, but practical risk REFUTED — `killpg` (process-group scope) + uv's own SIGINT-forwarding logic both independently ensure `ipykernel_launcher` receives the signal. Not empirically traced live; static source analysis only. |

## What's unresolved

- Claim 12's conclusion rests on static source reading (uv `0.11.8` tag + installed
  jupyter_client), not a live `strace`/`ps` trace of a real `pyxec start --cmd 'uv run
  python -m ipykernel_launcher'` session. If empirical certainty is required, run the
  daemon and inspect `ps -o pid,pgid,ppid,cmd --forest` on the process tree, then send
  `SIGINT` to the recorded pgid and confirm `ipykernel_launcher` observes a
  `KeyboardInterrupt`.
- No repo `plan.md`/`progress.md` existed to cross-reference; if those were expected to
  exist, confirm the intended path with whoever authored the task.
