# Spike E: chat page on RubyLLM's persisted chat (2026-12-03)

`test/spike/chat_ui_spike_test.rb`: a throwaway page (`/spike/chats/:id`, `Spike::ChatsController`,
`app/views/messages/_bubble.html.erb` behind thin role partials) in headless Chromium. Replies are
scripted with `stub_replies(interval: 0.1)` and the turn runs on a thread, as the job would. The
test switches Action Cable to `async` (the test adapter never reaches a browser). 3 cases pass;
screenshots in `test/spike/screens/`.

| State | Result |
|---|---|
| History with a tool round and reasoning (`1-history-reasoning`) | "Used get_accounts" line, `thinking_text` in a closed disclosure, the answer. Only `user`/`assistant` rows render; the tool message is hidden |
| Streaming (`2-streaming`) | Placeholder appended on create, then one `append` per chunk into `<dom_id>_stream`; waiting indicator and Stop from `chat.running?` |
| Queued message (`3-queued`) | Dashed bubble with Withdraw, "Joins the reply that's running". The streamed text survives the refresh |
| Stop (`4-stopped`) | `chat.cancel` from `DELETE response`: text so far kept, marked Stopped (`Message#cancelled?`) |
| Approval (`5-approval`, `6-approved`) | DS card over `pending_questions`; Approve then `complete` runs the tool and answers |
| Failed reply (`7-reply-error`) | `DS::Alert` with `reply_error` ("The reply failed. Send your message again.") |

## Findings

1. **Refreshes never arrive (gem bug).** `MessageBroadcasting` calls
   `broadcast_refresh_to chat, request_id: nil`, but turbo-rails 2.0.16's model method is
   `broadcast_refresh_to(*streamables)`: the keyword hash becomes part of the stream name
   (`<chat>:request_id`), which no page subscribes to. Appends and replaces work, so streaming looks
   fine, but nothing that only a refresh draws shows up (the waiting indicator and Stop, the queued
   bubble, `reply_error`).
   turbo-rails 2.0.21 added the keyword; Sure pins 2.0.16. With turbo-rails 2.0.23 and no override,
   all 3 cases pass, so 6a bumps turbo-rails instead of overriding. Filed as crmne/ruby_llm#1923
   (RubyLLM doesn't say which turbo-rails it needs).
2. **A refresh during a stream wipes the streamed text** unless the gem's Stimulus controller is on
   the page: `chat-message` (`data-streaming`, source/output targets,
   `turbo:morph-element->chat-message#restore`). It also renders Markdown client-side (marked +
   DOMPurify, pinned by the gem's importmap) and reorders chunks. 6a uses it through a one-line
   re-export in `app/javascript/controllers/chat_message_controller.js`, with
   `turbo_stream_from @chat, data: { chat_stream: true }`, rather than Sure's old `chat_controller`
   streaming code.
3. **Stop doesn't stop the queue.** After `cancel`, a message queued during the reply is delivered
   and answered in the same `complete`. 6b decides: Stop also withdraws queued messages
   (recommended: Stop means stop; the bubble's text goes back into the composer), or the bubble says
   it will still be sent.
4. **A refresh closes an open reasoning disclosure**: the morph resets `<details open>`. Mark the
   disclosure `data-turbo-permanent` with a stable id, or keep its state in the controller.
5. **Approval wording.** The tool line says "Used delete_transaction" before it's approved. The line
   needs "Wants to use" while the call has no result.
6. **One append per chunk** (about 10 a second here): a broadcast and a DOM mutation per token. The
   controller batches DOM work per animation frame; throttling the broadcasts themselves (one append
   per ~100 ms of text) is still worth doing in 6a for Redis and Action Cable load. The gem has no
   option for it, so it goes in `Ai::Conversation`'s chunk block.
7. **The dashboard still renders the old chat sidebar** (`Chat.response_timeout_ms` is gone), so the
   spike signs in without landing on it. 6a's port covers it.

Not covered: the gate status text ("waiting for the model; 1 task ahead") in the waiting indicator,
which needs 4c's status on the real driver; mobile and dark-mode layouts.
