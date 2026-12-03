# Spike D: live transports (2026-12-03)

`test/spike/chat_live_spike_test.rb`, opt-in with `SPIKE_LIVE=1`. Each endpoint is its own
provider slug on chat completions (`config.<slug>_protocol = :chat_completions`).

**Harness note:** WebMock buffers a whole response even with `allow_net_connect!`, so nothing streams
and a cancel can't land until the response ends. Live tests call `WebMock.disable!` (and turn VCR
off). 6a's live and e2e tests need the same.

| Case | llama.cpp (qwen3.6-35b-a3b-mtp) | Kilo `kilo-auto/free` |
|---|---|---|
| Streamed tool round, then a second turn after `Chat.find` | Pass: `user, assistant, tool, assistant`, then again. 2 usage rows per turn | Pass, same shape. Reasoning saved in `thinking_text` and replayed on turn 2 |
| Anthropic protocol (Haiku 4.5 through Kilo's `/v1/messages`) | — | Pass, same shape, on RubyLLM's Anthropic provider (`anthropic_api_base` = Kilo, Bearer and org headers through `with_headers`) |
| Two calls in one response | Pass: `assistant, tool, tool, assistant` | not run |
| Tool-call ids | The gem gives each call its own uuid in `tool_call_id` and keeps the server's in `provider_call_id`. Servers reusing ids can't collide. | same |
| Overflow | `ContextLengthExceededError` ("request (300328 tokens) exceeds the available context size (65536 tokens)"); `reply_error` = "This conversation is too long for the model. Start a new chat." | not run |
| Cancel mid-stream | Lands 0.4 s after the request; 52 words kept; the server's slot frees at once | not run |
| Heartbeat | `claimed_until` renewed every 15 s during a long reply | not run |
| Output budget spent on reasoning | not run | `content: nil`, `finish_reason: max_tokens`, reasoning kept, **no `reply_error`**: Sure's empty-answer guard is needed |

## Responses API (`gpt-5-mini` through Kilo's `/responses`)

`test/spike/chat_responses_spike_test.rb`. Two turns with a tool round each, `Chat.find` between them.

- Every request is `store: false` with `include: ["reasoning.encrypted_content"]`, and none sends
  `previous_response_id`.
- The encrypted reasoning is saved (`thinking_signature`) on both assistant tool-call messages and
  replayed after the reload: requests 1–4 carry 0, 1, 2 and 2 reasoning items.
- Tokens per request (input / cached / reasoning / output): 65/0/0/61, 163/0/192/236, 157/0/0/14,
  193/0/0/14. These prompts are below OpenAI's 1,024-token cache threshold, so nothing is cached.
- **Kilo refuses `store` and `previous_response_id`** ("The store and previous_response_id fields are
  not supported"), so chaining wouldn't work through a gateway even if Sure kept it. The
  side-by-side cost comparison needs a direct OpenAI key; the one in the llm-spike `.env.local` has
  expired.

## OpenClaw agent mode (sure-dev, on llama.cpp)

Chat completions to OpenClaw's gateway with `x-openclaw-agent-id: main` and `x-openclaw-session-key`
set to the chat id, through `with_headers`.

- Pass: "What's my total balance?" answered from Sure's MCP tools ("-$300.00 (MCP Checking)"); the
  chat holds `user, assistant`. OpenClaw runs the tools itself, so no tool rows reach Sure.
- **No `usage` block** in OpenClaw's responses: the usage row is written with nil tokens. Sure's
  `llm_usages` row needs the same handling (count the turn, no tokens).
- **First run on a new session is slow:** 290–523 s on llama.cpp (a single 64k slot) before the
  first byte; a second turn on the same session took 12.5 s. The turn deadline and the waiting text
  have to allow for it, or the first OpenClaw turn always times out. A 661 s run with two suites on
  one database left an empty chat; run alone it passed.

Not covered:
- **The gate interrupt, live:** an error raised from the chunk block closes the stream the same way a cancel does (slot freed); spike B covered the retry. Sure's real `Ai::Sequencer` interrupt is tested with 6a's driver.
