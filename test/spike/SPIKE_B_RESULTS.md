# Spike B: driver and claims (2026-12-03)

`test/spike/chat_driver_spike_test.rb`: 17 cases. Threads stand in for jobs, so these tests aren't
transactional. Spikes A and B together pass on 5 seeds (37 runs).

| Case | Result | Plan change |
|---|---|---|
| The storage spike's 8 cases (busy chat, crashed claim taken over, complete on an answered chat, approval clicked twice, queued without steering, usage per attempt, cancel before the run, two jobs racing) | All pass on 2.2.3 and Sure's tables. | none |
| #1664: a tool that raises | The error propagates, `reply_error` is set and the claim is released, but **the round stays open: the next `complete` runs the same tool again.** | `SureTool` turns every error into a result (as `FunctionToolCaller` does), with a test that a raising function is never run twice |
| Plan 1: `step` while `complete` runs elsewhere | `step` returns nil and runs nothing. | none |
| Plan 2: round cap | `rounds: 1` raises `ToolRoundLimitError` after the round's results are saved, with the claim released and `reply_error` set. The next `complete` with `choice: :none` answers and clears `reply_error`. | The driver rescues `ToolRoundLimitError` and completes again at once, so the error never reaches the page |
| Plan 3: cancel mid-stream (the deadline) | Another process's cancel is polled at most once a second, at each chunk or step. The text so far stays, `CancelledError` is raised, the claim is released and the request is consumed. | Stop latency is up to 1 s; the deadline timer in the job's own process calls `cancel` on its own record, so it's seen at the next chunk |
| Plan 3: cancel while a tool runs | The tool finishes and keeps its result, and the model isn't asked again. | none |
| Plan 4: an error raised mid-stream after a tool round (Sure's gate preempting) | A retry doesn't run the tool again; one final answer. | none |
| Recovery | `Chat.interrupted` finds an expired claim, not an unanswered message nobody claimed. | Confirms the reaper's second query (last message from the user, older than 1 minute, no claim) |
| Sidekiq shutdown | `RunClaims.process_exits_by(time)` is public and caps live claims at once. | `config.on(:shutdown) { RunClaims.process_exits_by(Time.current + Sidekiq timeout) }` in the Sidekiq initializer |
| Capsule | Tool threads (`concurrency: :threads`) inherit Fiber storage, so `Fiber[:ai_capsule]` and the lane follow. | `SureTool` needn't carry the lane |
| Query cache | Tests and jobs run under the query cache; a claim written by another thread reads stale through `find`. The gem reads its own state uncached. | Sure code reads `chat.running?`, never `claimed_until` through `find` |
| Registry (from A) | `RubyLLM.models` is loaded once per process from `ruby_llm_models`; `RubyLLM.models.load_from_store` reloads it. After that, local models resolve without `assume_model_exists`. | `Ai::ModelRegistry.sync!` writes Sure's rows, then calls `load_from_store` |
| Tool-call ids | When a server reuses a tool-call id within a chat, the gem gives the call a new one (`ToolCallIds`). | Answers spike A's open question; the per-message unique index stays for ids reused across chats |

Not covered offline: the heartbeat renewing the claim while a job waits at Sure's gate for longer
than the 15 s renewal, and `around_claim_renewal`. Both move to the live gate case in spike D.
