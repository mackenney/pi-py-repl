# pyxec / Jupyter Kernel Hang — Session Log Research

Scope: `find /home/ignacio/.pi/agent/sessions -type f -name '*.jsonl' -mtime -14` → 333 files.
Files mentioning `pyxec` literal: 28 (`/tmp/pyxec_files.txt` during investigation).
All 28 files inspected; tool call/result pairs matched by `toolCallId`, wall-clock
duration computed from message timestamps. Full per-call duration table generated in
`/tmp/pyxec_analysis/results.json` (throwaway, not committed).

Record schema (session.jsonl, v3): one JSON object per line.
- `{"type":"message", "message":{"role":"assistant"|"user"|"toolResult", "content":[...] }}`
- assistant content items: `{"type":"text"|"thinking"|"toolCall", ...}`
- toolCall: `{"type":"toolCall","id":<toolCallId>,"name":"bash"|"process"|"read"|...,"arguments":{...}}`
- toolResult message: `{"role":"toolResult","toolCallId":<id>,"content":[{"type":"text","text":...}]}`
- pyxec is always invoked via the `bash` tool (no dedicated `pyxec` tool) — either directly
  (`pyxec exec ...`, `~/bin/pyxec exec ...`) or via `pyxec-django` wrapper.

## Executive Findings

Out of 299 correlated pyxec bash-tool call/result pairs across 28 files, **5 distinct
incidents across 3 files constitute strong, concrete evidence of the hang→stop→restart
pattern** the proposal targets. One additional file (this repo's own session) contains the
user's own problem statement framing the issue directly. One long-run (46 min) is a clean
counter-example (successful, not a hang) useful for contrast. One file shows the user/agent
having already invented ad-hoc mitigations (resumable batch + time-budget + client-side
`timeout`) that a native pyxec feature would obsolete.

| # | File | Classification | One-line summary |
|---|------|----------------|-------------------|
| 1 | `--home-ignacio-r-backend-ai-.wt-feature-discussion--/2026-07-14T17-39-05-194Z_019f61b5-ff69-709c-aa4b-6cca23092742.jsonl` | **CONFIRMED HANG** | Two separate kernels (`kikuyu-ro4`, `kikuyu-ro5`) each go silently unresponsive mid N+1-query workload; agent probes with `sleep N; timeout M pyxec exec ... "print('alive')"`, gets `pyxec` CLI tracebacks, concludes "kernel is stuck", does `pyxec stop` + restart, loses all ORM state, falls back to raw `psql`. |
| 2 | `--home-ignacio-r-carbon-dashboard-.wt-taiga-hfi-fix--/2026-07-22T19-09-28-696Z_019f8b3b-a0f8-7a4c-9958-da0767389ac8.jsonl` | **CONFIRMED HANG** (x2) + **false-hang** | Kernel `luna` hangs twice on S3-payload fetches (`Command timed out`), stopped + restarted both times, once even `kill -9`'d the orphaned ipykernel process directly. Includes a critical false-positive: a call the CLI reported as "timed out after 60s" had *actually completed in the kernel* (file appeared on disk afterward) — proof the CLI-side timeout does not reflect true kernel liveness, only client patience. |
| 3 | `--home-ignacio-r-carbon-dashboard-.wt-taiga-hfi-fix--/2026-07-22T19-27-31-256Z_019f8b4c-25b8-7f2a-bc99-73210792be77.jsonl` | **CONFIRMED HANG** | Kernel `taiga-hfi` hangs on an S3-backed loop; agent's own follow-up probe surfaces jupyter_client's actual failure mode: `RuntimeError("Kernel did not respond...")` from `jupyter_client/client.py:_async_wait_for_ready`. Confirms root cause is kernel-side unresponsiveness, not just CLI impatience. Stopped + restarted; had to rebuild all query state. |
| 4 | `--home-ignacio-r-carbon-dashboard-.wt-taiga-hfi-fix--/2026-07-22T19-33-16-090Z_019f8b51-68ba-740d-8e5d-b0da8a5ca426.jsonl` | **LIKELY HANG-AVOIDANCE / WORKAROUND** | Same overarching task, later session. Agent proactively designs a *resumable, time-budgeted batch driver* (`run_batch(max_items, max_workers, time_budget_s)` + `as_completed(timeout=...)` inside the kernel, wrapped in outer shell `timeout 55`) specifically to survive `pyxec`'s own ~60s client timeout without losing kernel state. This is a hand-rolled userland substitute for the timeout/interrupt/progress primitives the tool lacks. |
| 5 | `--home-ignacio-r-carbon-dashboard-.wt-ignacio--/2026-07-14T16-48-50-154Z_019f6187-fdea-7c68-90b1-a6498d25b343.jsonl` | **BENIGN LONG-RUN** | A `pyxec exec` call over a remote-replica Django tunnel legitimately ran for **2813s (~47 min)** computing full-population gap statistics; succeeded, no error, no restart. Useful counter-example: distinguishing "kernel busy doing real work" from "kernel wedged" is exactly what's currently impossible from outside — the agent had no way to know which case it was in until the result eventually returned. |
| 6 | `--home-ignacio-pr-pi-py-repl--/2026-07-22T19-48-04-473Z_019f8b5e-f6f9-76ad-838b-66a08307d59c.jsonl` | **META / PROBLEM STATEMENT** | This exact repo's own session — the user directly articulates the motivating gap: *"if a process runs for long it hangs the kernel and the agent using it has no other recourse but to cancel and start again. does jupyter expose 'cancel', get the status, etc... can a command be sent with a timeout to cancel the execution?"* Not an incident transcript, but corroborates the proposal's premise as the user's own stated intent. |

## Detailed Evidence

### Incident 1 — backend-ai `.wt-feature-discussion`, kikuyu-ro4 / kikuyu-ro5 (CONFIRMED HANG)

File: `/home/ignacio/.pi/agent/sessions/--home-ignacio-r-backend-ai-.wt-feature-discussion--/2026-07-14T17-39-05-194Z_019f61b5-ff69-709c-aa4b-6cca23092742.jsonl`
Approx. lines 90–230 (raw jsonl), timestamps ~2026-07-14T17:47–18:10Z (session-embedded time; system clock is skewed, per task instructions — treat relative ordering as authoritative).

Sequence:
1. `pyxec-django -n kikuyu-ro4 -e .env-prod-replica-readonly .` started as a background `process` tool run (kernel had died once already as a plain `pyxec-django` foreground call under `timeout 90`).
2. First heavy query (`Batch.objects.exclude(...)` with per-row N+1 `Submission` lookups over an SSM-tunneled prod replica) submitted via `pyxec exec kikuyu-ro4 <<'EOF' ...` — no `timeout` wrapper on the call itself.
3. Result: `pyxec` CLI itself threw a `click`/`Traceback` (visible truncated stack from `~/bin/pyxec` — the CLI's own client-side wait logic failing/erroring, not a graceful timeout message).
   - Assistant's own diagnosis at the time: *"Timeout (N+1 queries over replica via SSM tunnel, slow). Let's do it with an annotated aggregate query instead of per-batch queries."*
4. `pyxec ls -a` shows `kikuyu-ro4 pid=... running` — process alive, but exec is still failing.
5. Retried with `timeout 90 pyxec exec kikuyu-ro4 <<'EOF' ...` (single aggregated query) — same CLI traceback.
6. `pyxec ls -a; sleep 15; pyxec ls -a` — kernel process still shows `running` both times.
7. `sleep 60; timeout 30 pyxec exec kikuyu-ro4 "print('alive')"` — same traceback (i.e. even a trivial `print` cannot get a response).
8. Assistant's verdict: *"Kernel likely stuck. Restart fresh and be careful with query cost this time."*
9. Recovery: `pyxec stop kikuyu-ro4` → kill background `process` (`proc_3`) → start fresh kernel `kikuyu-ro5` via `pyxec-django`. **All previously-established ORM/QuerySet state (imports, connections, in-progress computation) is lost** — has to redo Django setup from scratch.
10. Same exact pattern repeats on `kikuyu-ro5`: heavy `Subquery`/`OuterRef` annotate query → `pyxec` traceback → `sleep 30/45; timeout 20 pyxec exec ... "print('alive check')"` twice, both fail identically → assistant: *"Kernel is stuck. Kill it and use the DB directly via psql through the tunnel instead — more reliable, no ORM overhead."*
11. Final recovery is a full **fallback out of pyxec entirely** to raw `psql` over the same tunnel for the rest of the investigation — pyxec/kernel usage abandoned for this task after two stop+restart cycles failed to yield a working ORM path for this query shape.

This is the cleanest, most complete "confirmed hang forcing stop+restart, twice, then total tool abandonment" transcript in the corpus.

### Incident 2 — carbon-dashboard `.wt-taiga-hfi-fix`, kernel `luna` (CONFIRMED HANG, x2, plus false-hang)

File: `/home/ignacio/.pi/agent/sessions/--home-ignacio-r-carbon-dashboard-.wt-taiga-hfi-fix--/2026-07-22T19-09-28-696Z_019f8b3b-a0f8-7a4c-9958-da0767389ac8.jsonl`

Task: fetch and inspect ~9 large S3-backed JSON payloads (`ExternalProject.get_payload()`) one comparison-thread at a time, via Django-mode kernel `luna`.

Hang #1 (~line 136–170):
- `pyxec exec luna <<'EOF' ... payloads.append((r.data_id, raw)) ... EOF` with `timeout: 60` — fetches into an in-kernel list variable for multiple rows in one call.
- Follow-up `pyxec exec luna "print(len(payloads))"` with `timeout: 120` → CLI traceback.
- Retried after `sleep 15` with `timeout: 180` → same traceback.
- **User intervened directly** (not the agent): *"you need to go incrementally. when the kernel hangs you need to kill and restart. some payloads may be big"* — i.e. the user has already internalized this failure mode as routine/expected pyxec behavior.
- Recovery: `pyxec stop luna; sleep 1; pyxec-django ...` — fresh kernel, state lost, had to reload `ExternalProject`, re-query `rows`, etc.

Hang #2 (~line 195–248):
- After restart, fetching payloads **one row at a time** (mitigation attempt): first fetch (`rows[0]`) succeeds in ~30s producing a 312KB file.
- Second fetch (`rows[1]`) → `Command timed out after 30 seconds`.
- Alive-check probes: `pyxec exec luna "print('alive?')"` with `timeout: 20` → traceback; `sleep 30; ... timeout: 20` → `Command timed out after 20 seconds`; `sleep 60; ... timeout: 30` → `Command timed out after 30 seconds` again.
- Assistant: *"Kernel likely stuck (e.g. S3 call hanging). Restart it and fetch one payload per call with a longer timeout, checking process health between calls."*
- Recovery: `pyxec stop luna; ps aux | grep ipykernel` shows the **underlying ipykernel process still alive** even after `pyxec stop` reported success — required an explicit `kill -9 <pid>` before a clean fresh kernel would start. This is itself a secondary defect: `pyxec stop` did not guarantee the kernel process actually terminated.

False-hang / misleading-timeout evidence (~line 372–394):
- A `process`-tool-backed background fetch (`proc_1`) was reported by `pyxec exec` as failed/exited(1) after CLI-side timeout.
- Immediately after, `ls -la /tmp/taiga_payloads/*.json` shows the target file **already written, 1.6MB**, i.e. the kernel-side execution had in fact completed successfully — the CLI's client-side timeout fired before the (slow but successful) execution returned, and the CLI surfaced this as a hard failure rather than "still running, poll again."
- Assistant's own conclusion: *"It actually completed (1.6MB file) after the CLI gave up at 60s. The kernel is just slow on some fetches... Good, kernel is fine after the CLI-side timeout (it doesn't kill the kernel)."*
- This is direct evidence that **pyxec's timeout semantics conflate "no response yet" with "kernel/task dead,"** with no way to distinguish or to re-attach/poll for the original result once the CLI call has returned.

Later in the same file (~line 420–530), a shell-loop-driven sequential batch fetch shows repeated `sleep 45–90; ls -la <target>.json; pyxec exec luna "print('alive')"` polling cycles used as a manual, ad-hoc "is it done yet" mechanism — again a user-built substitute for a real status/progress API.

### Incident 3 — carbon-dashboard `.wt-taiga-hfi-fix`, kernel `taiga-hfi` (CONFIRMED HANG, root cause captured)

File: `/home/ignacio/.pi/agent/sessions/--home-ignacio-r-carbon-dashboard-.wt-taiga-hfi-fix--/2026-07-22T19-27-31-256Z_019f8b4c-25b8-7f2a-bc99-73210792be77.jsonl`

- Kernel `taiga-hfi` runs a large S3-backed comparison loop (`for (ctid, worker), projects in multi.items(): ... payload = _TAIGA_PAYLOAD_ADAPTER.validate(...)`) under `timeout 120 ~/bin/pyxec exec taiga-hfi <<'EOF' ...`.
- `pyxec ls` shows kernel process still `running`; assistant: *"Kernel's still alive, just running a long S3-backed loop. Let's check progress and reduce scope."*
- Follow-up probe `timeout 20 ~/bin/pyxec exec taiga-hfi "print(checked, len(found))" | tail -5` surfaces the actual underlying exception this time (not just a `click` stack — the real payload):
  ```
  File ".../jupyter_client/client.py", line 208, in _async_wait_for_ready
      raise RuntimeError("Kernel did not respond...
  ```
- Retried `sleep 30`/`sleep 60` + shorter `timeout` probes — same `jupyter_client` `RuntimeError` both times.
- Assistant: *"Kernel's stuck. Restarting with a much narrower, inline-only, small-sample query to avoid slow S3/SSO fetches."*
- Recovery: `pyxec stop taiga-hfi; pyxec-django -n taiga-hfi -e ... ` — fresh kernel; re-verified with a deliberately tiny query and an explicit `time.time()` instrumented single-payload fetch (`fetch took 7.746194124221802 s`) before resuming larger work.

This is the strongest evidence for *root cause*: `jupyter_client`'s own `_async_wait_for_ready` raising `RuntimeError("Kernel did not respond...")` is the underlying signal pyxec surfaces as an opaque CLI traceback rather than a clean, actionable status.

### Incident 4 — carbon-dashboard `.wt-taiga-hfi-fix`, kernel `narwhal-taiga` (workaround engineering, not a raw hang)

File: `/home/ignacio/.pi/agent/sessions/--home-ignacio-r-carbon-dashboard-.wt-taiga-hfi-fix--/2026-07-22T19-33-16-090Z_019f8b51-68ba-740d-8e5d-b0da8a5ca426.jsonl`

Same overarching taiga-payload investigation, evening session with a differently-named kernel (`narwhal-taiga`, per user's request to use distinct names for parallel-agent kernels). After being burned in incidents 2–3, the agent builds explicit hang-avoidance machinery *inside* the kernel:

- A `run_batch(max_items, max_workers, time_budget_s)` driver using `ThreadPoolExecutor` + `as_completed(timeout=...)`, writing results incrementally to `/tmp/taiga_scan/results.jsonl` (append-only, resumable, skips already-done ids).
- Each invocation wrapped in an outer shell `timeout 55`/`timeout 65`, deliberately kept *under* what the agent believes is "pyxec's own ~60s client timeout" (assistant's words: *"Resuming with the remaining ~87, smaller time budget to stay under pyxec's own 60s client timeout."*).
- One call still hit `Command exited with code 1` due to `Connection pool is full` warnings; a subsequent call still hangs — probed with `sleep 15/30/45; wc -l results.jsonl; pyxec ls` polling, then a `timeout 15 ... "print('ping')"` liveness check before resuming.
- Result log lines like `as_completed timed out; processed=36/40 (resumable)` show the *kernel-internal* code deliberately swallowing its own sub-timeouts and returning partial progress, precisely because there is no way to ask pyxec itself "how far did you get" after an external timeout/kill.

This is not a hang forcing a restart — it's the clearest evidence that engineers are already hand-rolling the timeout/progress/resume semantics a native pyxec feature should provide, at the cost of significant one-off code (the `run_batch` driver, manifest/results files, polling loops).

### Incident 5 — carbon-dashboard `.wt-ignacio` (BENIGN LONG-RUN, useful counter-example)

File: `/home/ignacio/.pi/agent/sessions/--home-ignacio-r-carbon-dashboard-.wt-ignacio--/2026-07-14T16-48-50-154Z_019f6187-fdea-7c68-90b1-a6498d25b343.jsonl`, lines ~789–790.

- `cat > /tmp/full_gap_stats.py <<'EOF' ...` piped into `pyxec exec deep-elapsed` (kernel against a remote read-only Django tunnel), computing full-population session-gap statistics over ~218 multi-turn sessions with per-session payload fetches.
- Tool-call → tool-result wall time: **2813.3 seconds (~46.9 minutes)**.
- Result returned successfully: `processed 50/218 ... processed 200/218 === FULL POPULATION STATS ===` — no error, no restart, kernel used normally afterward, later cleanly `pyxec stop deep-elapsed`.
- Significance: this run and the hangs in incidents 1–3 are **indistinguishable from the calling agent's point of view while in flight** — both look like "no response yet." The agent has no way to query progress, confirm the kernel is still making forward progress vs. truly wedged, or safely interrupt-and-resume. In this case patience paid off; in incidents 1–3 it didn't, and the only differentiator was trial-and-error probing over minutes with `sleep`+`timeout`+`print('alive')`.

### Incident 6 — this repo's own session (problem statement, not an incident)

File: `/home/ignacio/.pi/agent/sessions/--home-ignacio-pr-pi-py-repl--/2026-07-22T19-48-04-473Z_019f8b5e-f6f9-76ad-838b-66a08307d59c.jsonl`, first user message.

> "I think there is a gap in this tool/library regarding long running processes in a kernel, if a process runs for long it hangs the kernel and the agent using it has no other recourse but to cancel and start again. does jupyter expose 'cancel', get the status, etc so this is 'better'? also, can a command be sent with a timeout to cancel the execution? no changes, just investigation for now"

This is the literal ask that produced the current research task — surfaced here for completeness since it lives in the scoped-in session set, not because it's independent field evidence.

## Other Files Checked, No Incident Found

- `--home-ignacio-r-carbon-dashboard--/2026-07-08T21-56-48-603Z_...jsonl`, `2026-07-09T15-53-22-675Z_...jsonl`, `2026-07-10T19-32-53-121Z_...jsonl`, `2026-07-14T20-41-23-124Z_...jsonl`: pyxec used for routine Django-shell querying; no hangs, no stop/restart triggered by unresponsiveness (some deliberate `pyxec stop` at end-of-task teardown, which is normal, not a recovery).
- `--home-ignacio-r-carbon-dashboard-.wt-ignacio--/.../run-0/session.jsonl` (multiple subagent runs under the same parent session): mentions of `pyxec` are mostly subagents re-reading the py-repl skill doc or short queries; one 96s call (`5e8e31b3/run-0`) is a normal multi-statement script run, not a hang.
- `--home-ignacio-r-carbon-dashboard-.wt-dharmin--/2026-07-09T17-34-30-443Z_...jsonl`: matched on `SIGKILL`/`is stuck`-adjacent tokens but concerns a **Celery worker OOM/SIGKILL RCA** (unrelated production incident, no pyxec kernel involved) — false positive from the coarse grep, confirmed by reading full context.
- `--home-ignacio-pr-pi-subagents--/.../b0ebcaae/run-0/session.jsonl`: `pyxec` appears only in copied skill-doc text (subagent context), no actual invocation issues.

## Assessment for the Proposal

The transcripts converge on the same three concrete gaps, each independently corroborated:

1. **No distinction between "busy" and "wedged."** `pyxec ls` reports `running` (process alive) in every hang case right up to and including total unresponsiveness — process liveness is not execution liveness. Incident 5 shows a 47-minute legitimate run that would look identical to a hang from the outside.
2. **No safe interrupt/cancel.** The only recovery path observed anywhere in the corpus is `pyxec stop` (kill kernel process) + `pyxec-django`/`pyxec start` (cold restart), which **destroys all kernel state** — imports, DB connections, in-progress variables, partial results held only in kernel memory. Every confirmed hang in this corpus required rebuilding query context from scratch after restart.
3. **Client-side timeout ≠ execution outcome, and the failure surfaces as an unhelpful Python traceback from `pyxec`'s own CLI**, not a structured/interpretable status. Incident 2's false-hang shows a call reported as failed/timed-out whose result nonetheless landed on disk seconds later — the CLI has no way to say "still running, here's how to check back in" or to re-attach to the original `execute_request` and retrieve its result once it completes.

Engineers already hand-roll partial mitigations in-session (Incident 4: resumable driver + `time_budget_s` + outer `timeout` kept under an assumed internal limit; Incident 2 tail: manual `sleep+ls+alive-check` polling loops) — both are exactly the shape of feature a native `pyxec status`/`pyxec exec --timeout`/interrupt-without-kill primitive would replace.

## Unresolved / Caveats

- Session timestamps embedded in filenames and message `timestamp` fields are internally consistent for relative ordering within a file but should not be treated as wall-clock-accurate against system time (per task instructions) — durations reported here are relative (tool-call → tool-result deltas within the same file), which is valid regardless of absolute clock skew.
- I did not have access to `~/bin/pyxec` source in this repo checkout to confirm the exact default client-side timeout value the agents in incidents 2 and 4 assumed to be "~60s" — that number is the *agents' own inference* from observed behavior, not verified against pyxec's source. Worth confirming against the actual CLI implementation before citing a specific number in the proposal.
- No incident in this corpus shows a full **agent session crash** (process death) attributable to pyxec — all recoveries were graceful (agent noticed non-response and recovered via stop/restart) rather than the agent's own process crashing. If "crash out of pyxec exec" in the original task framing meant the *agent process* crashing, no such case was found in the last 14 days; the corpus instead robustly supports the "silent stall requiring manual stop+restart, losing kernel state" framing.
