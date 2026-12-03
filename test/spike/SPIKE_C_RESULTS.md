# Spike C: history and bytes, offline part (2026-12-03)

`test/spike/chat_history_spike_test.rb`: 6 cases. Requests go to WebMock as chat-completions
bodies, through an endpoint's own provider slug.

| Case | Result | Plan change |
|---|---|---|
| #5078: byte prefix across a reload | Turn two's request starts with turn one's exact bytes, including a tool round, after `Chat.find`. | none |
| #1832: Rails escaping | A Hash tool result goes out as `Tom & Jerry <joint>`. A String from `JSON.generate` goes out as written. | `SureTool` returns `JSON.generate(result)` |
| Overflow | llama.cpp's "exceeds the available context size" becomes `ContextLengthExceededError`, and `reply_error` gets the gem's "too long" text. | none |
| Trimming | `with_context_budget` trims **tool results only**. Old user and assistant text is never dropped, so on a 4k model a long chat stops with "too long", where today `HistoryTrimmer` drops the oldest turns and the chat goes on. Dropping the oldest messages from `chat.to_llm.messages` before `complete` shortens the request and keeps the rows. `before_request` can do the same, but per protocol shape. | **Keep turn-dropping** (challenge to the plan): `Ai::Conversation` drops whole oldest turns from the in-memory chat when the estimate passes the window, in steps so the cached prefix holds. `HistoryTrimmer`'s grouping logic moves there. 6a tests that a steering continuation doesn't reload the dropped messages |
| Model switch | Covered by spike A: the producer check strips another endpoint's or model's signatures and reasoning. | none |

Not offline: `with_compaction` is provider-side (Anthropic, OpenAI, OpenRouter) and does nothing on
local servers; a 4k Ollama model and llama.cpp run in spike D.
