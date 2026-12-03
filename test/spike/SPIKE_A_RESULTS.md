# Spike A: RubyLLM 2.2.3's persisted chat on Sure's tables (2026-12-03)

Branch `spike/chat-pr6` off #6087 (`a771deaad`). Throwaway: never merged.

- Migrations: `db/migrate/20261204000001`–`20261204000005` (M1–M5).
- Tests: `test/spike/chat_tables_spike_test.rb`, 19 cases, green on 11 seeds.
- Backfill: `test/spike/rebuild_mig_db.sh`, which seeds legacy chats into a DB at today's schema,
  migrates them and prints what's left.

## Results

| # | Question | Result | Plan change |
|---|---|---|---|
| 1 | `acts_as_chat owner: :family` with `belongs_to :user`; `acts_as_message` without STI; uuid polymorphic columns | Works. A tool round persists as user, assistant (calls), tool, assistant. Usage rows carry owner Family, chat and message. | none |
| 1 | `tool_call_id` unique per message, not globally | The index `[message_type, message_id, tool_call_id]` holds, and the gem's lookups are scoped to the chat (`chat_tool_calls.where(tool_call_id:)`). | none. Whether local servers reuse ids is a live check, moved to spike D |
| 2 | `order(:id).last` on random uuids | **Not a bug.** The gem calls it on the `has_many`, whose `order(:created_at, :id)` comes first; `.order(:id)` only appends. The test sets the uuids in reverse and the latest message by time still wins. | **Drop** uuid v7 ids, the `Ai::RubyLlmInternals` patch and the upstream PR |
| 3 | Backfill time and shape | 10,000 messages / 5,625 tool calls / 2,500 chats: M3 in 4.4 s, all five migrations in 7.3 s. Every call has its result row, the 2,500 Gemini signatures are kept, 250 `reply_error`s, and no assistant row is left with neither text nor calls. | Order results by `provider_call_id` too: both calls of a merged round share one `created_at` |
| 3 | A seeded chat (#3442) continues; migrated history replays | Both work. The migrated shape replays as `user, assistant(tool_calls), tool, assistant`, with `tool_call_id` and `thought_signature`. | none. The API contract and Dig in need 6a's jbuilder, so they're tested there |
| 4 | Ledger writes | With the table present, a one-off `RubyLLM.chat` (generations) writes a row. With `Usage.ledger = nil`, one-off chats write nothing and the persisted chat still writes its rows. | Confirms the plan: set `ledger = nil` in the initializer |
| 4 | `NativeContent` after a reload | Reasoning or signatures go back to the endpoint and model that made them and are stripped for another. A message with no usage row has no known producer and replays as it is. Migrated tool calls on chat completions therefore keep sending `extra_content.google`, as Sure does today. The Responses API never renders Gemini signatures. | none |
| 5 | Registry rows for local models | `with_model(..., assume_model_exists: true)` writes a row. The flag isn't stored, so a reloaded chat raises `ModelNotFoundError` until the model is set again. The driver sets it every turn. | Note in §8.4 |
| 5 | **Catalog copy (new)** | If `ruby_llm_models` is empty, the first chat copies RubyLLM's whole bundled catalog (about 2,000 rows). If the table already has rows, nothing is copied. | `Ai::ModelRegistry.sync!` runs in M3 and at boot, so the table is never empty |
| 5 | **Default model (new)** | A chat saved before it has a model gets `RubyLLM.config.default_model` and a registry row for it. | `Chat.start!` builds the chat with the routed model (`Chat.new(...).with_model(...)`), never `create!` first |
| 5 | Catalog refresh (#1670) | `save_to_database(RubyLLM.models)` marks Sure's local rows `unlisted_at`; they still answer. | none (cosmetic) |
| C (early) | Provider slug per endpoint | Works: `Class.new(RubyLLM::Providers::OpenAI) { protocol :responses, ...; protocol :chat_completions, ... }`, then `RubyLLM::Provider.register :<endpoint>`. Protocols aren't inherited, so each class declares them. With the same model id on two slugs, the second endpoint gets no signature from the first. | Confirms §4 of the review |
| C (early) | **Protocol choice (new)** | The OpenAI provider defaults to the Responses API even when `openai_api_base` points at llama.cpp or Ollama. The gem's per-provider option `config.<slug>_protocol = :chat_completions` switches it. | The endpoint's `responses_api` flag becomes `<slug>_protocol` in its context: the seam is a gem setting, not Sure code |

## Left for later spikes
- Whether local servers reuse tool-call ids, live (D).
- A turn after a migrated failed reply that ran tools ends with a tool message: the next user message follows it, which providers accept. Check live (D).
