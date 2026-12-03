require "test_helper"
require "ruby_llm/test_helper"

# Spike B (docs/proposals/v0.8/pr-6-chat.md): RubyLLM 2.2.3's run claims, cancel, round cap and
# tool threads, on Sure's tables. Threads stand in for jobs, so rows are committed, not rolled back.
class ChatDriverSpikeTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper
  self.use_transactional_tests = false

  CONTEXT = RubyLLM.context { |config| config.openai_api_key = "stub-not-a-real-key" }
  WRITES = Concurrent::Array.new

  class WriteTool < RubyLLM::Tool
    def self.tool_name = "write"
    description "Writes a record."
    parameters { string :body, description: "What to write" }
    def execute(body:)
      sleep ChatDriverSpikeTest.tool_seconds
      WRITES << { body:, capsule: Fiber[:ai_capsule], thread: Thread.current.object_id }
      { ok: true, body: }
    end
  end

  class ApprovalWriteTool < WriteTool
    requires_approval
    def self.tool_name = "approval_write"
  end

  class RaisingTool < RubyLLM::Tool
    def self.tool_name = "explode"
    description "Fails."
    def execute = raise(ArgumentError, "no such account")
  end

  class Preempted < StandardError; end

  singleton_class.attr_accessor :tool_seconds
  self.tool_seconds = 0

  setup do
    WRITES.clear
    self.class.tool_seconds = 0
    @user = users(:family_admin)
    @chat = runner(Chat.new(user: @user, title: "Spike B").with_context(CONTEXT)
                    .with_model("qwen3.6", provider: :openai, assume_model_exists: true).tap(&:save!))
  end

  teardown do
    ids = Chat.where(title: "Spike B").pluck(:id)
    RubyLLM::ActiveRecord::QueuedMessage.where(chat_id: ids).delete_all
    RubyLLM::ActiveRecord::Usage.where(chat_id: ids).delete_all
    RubyLLM::ActiveRecord::ToolCall.where(message_id: Message.where(chat_id: ids).select(:id)).delete_all
    Message.where(chat_id: ids).delete_all
    Chat.where(id: ids).delete_all
    RubyLLM::ActiveRecord::Model.where(model_id: "qwen3.6").where.not(id: Chat.select(:ruby_llm_model_id)).delete_all
  end

  # --- The storage spike's eight cases, re-run on 2.2.3 and Sure's tables ---

  test "a chat another process holds: complete returns without running" do
    stub_replies tool_call(:write, body: "hello"), "done"
    @chat.messages.create!(role: "user", content: "write hello")
    @chat.update_columns(claim_token: "other-process", claimed_until: 10.minutes.from_now)

    @chat.complete

    assert_empty WRITES
    assert_equal 1, @chat.messages.reload.count
    assert @chat.running?
  end

  test "a crashed run's expired claim is taken over, and released at the end" do
    stub_replies "recovered"
    @chat.messages.create!(role: "user", content: "still there?")
    @chat.update_columns(claim_token: "deadbeef", claimed_until: 1.minute.ago)

    @chat.complete

    assert_equal "recovered", @chat.messages.reload.last.content
    assert_nil @chat.reload.claim_token
    assert_nil @chat.claimed_until
  end

  test "complete on an answered chat calls nothing and runs no tool again" do
    stub_replies tool_call(:write, body: "once"), "done"
    @chat.ask("write once")
    count = @chat.messages.reload.count

    @chat.complete

    assert_equal count, @chat.messages.reload.count
    assert_equal 1, WRITES.size
  end

  test "an approval clicked twice is one decision and one tool run" do
    stub_replies tool_call(:approval_write, body: "approved body"), "approved and done"
    @chat.ask("write, after approval")
    call = RubyLLM::ActiveRecord::ToolCall.where(name: "approval_write").sole
    assert_equal "pending", call.approval

    2.times.map { Thread.new { Chat.find(@chat.id).approve(call) } }.each(&:value)
    @chat.complete

    assert_equal "approved", call.reload.approval
    assert_equal 1, WRITES.size
    assert_equal "approved and done", @chat.messages.reload.last.content
  end

  test "a message queued without steering waits for the next complete" do
    stub_replies "first answer", "second answer"
    @chat.ask("first")
    @chat.queue "second, queued", steer: false

    @chat.complete

    assert_equal 0, RubyLLM::ActiveRecord::QueuedMessage.where(chat_id: @chat.id).count
    assert_equal [ "first", "first answer", "second, queued", "second answer" ], @chat.messages.reload.map(&:content)
  end

  test "each attempt writes a usage row for the chat" do
    stub_replies tool_call(:write, body: "ledger"), "done"
    @chat.ask("write for the ledger")
    assert_equal 2, @chat.ruby_llm_usages.count
  end

  test "a cancel from another process before the run: complete raises and nothing runs" do
    stub_replies tool_call(:write, body: "never")
    @chat.messages.create!(role: "user", content: "cancel me")
    Chat.find(@chat.id).cancel

    assert_raises(RubyLLM::CancelledError) { runner(Chat.find(@chat.id)).complete }
    assert_empty WRITES
  end

  test "two jobs racing: exactly one turn runs" do
    stub_replies tool_call(:write, body: "race"), "done"
    @chat.messages.create!(role: "user", content: "race me")

    2.times.map { Thread.new { runner(Chat.find(@chat.id)).complete } }.each(&:value)

    assert_equal 1, WRITES.size
  end

  # --- #1664: a tool that raises ---

  test "a tool that raises leaves its round open, and the next complete runs it again" do
    stub_replies tool_call(:explode), "never asked"
    raised = 0
    RaisingTool.any_instance.stubs(:execute).with { raised += 1 }.raises(ArgumentError, "no such account")

    assert_raises(ArgumentError) { @chat.ask("explode") }
    assert_nil RubyLLM::ActiveRecord::ToolCall.sole.result_id
    assert_nil @chat.reload.claim_token
    assert_not_nil @chat.reply_error

    assert_raises(ArgumentError) { runner(Chat.find(@chat.id)).complete }
    assert_equal 2, raised, "so Sure's tool wrapper turns every error into a result"
  end

  # --- Plan case 1: step and complete on one chat ---

  test "step while complete runs elsewhere: step does nothing" do
    stub_replies "a long streamed answer with many words in it", interval: 0.05
    @chat.messages.create!(role: "user", content: "talk")
    running = Thread.new { runner(Chat.find(@chat.id)).complete { } }
    sleep 0.1 until Chat.find(@chat.id).running?

    stepped = runner(Chat.find(@chat.id)).step

    running.value
    assert_nil stepped
    assert_equal %w[user assistant], @chat.messages.reload.map(&:role)
  end

  # --- Plan case 2: the round cap, then a final answer without tools ---

  test "the round cap raises after its rounds; one more complete with choice none answers" do
    stub_replies tool_call(:write, body: "r1"), tool_call(:write, body: "r2"), "final"
    @chat.to_llm.with_tool_options(rounds: 1)

    assert_raises(RubyLLM::ToolRoundLimitError) { @chat.ask("loop") }
    assert_nil @chat.reload.claim_token, "the claim is released between the two completes"
    assert_not_nil @chat.reply_error

    @chat.to_llm.with_tool_options(rounds: nil, choice: :none)
    @chat.complete

    assert_equal 2, WRITES.size # the stub ignores choice: :none; the provider wouldn't call
    assert_nil @chat.reload.reply_error
  end

  # --- Plan case 3: the deadline as a cancel mid-stream ---

  test "a cancel mid-stream keeps the text so far and raises" do
    # Another process's cancel is polled at most once a second, at each chunk.
    stub_replies (1..60).map(&:to_s).join(" "), interval: 0.05
    @chat.messages.create!(role: "user", content: "count")
    Thread.new { sleep 0.3; Chat.find(@chat.id).cancel }
    started = Time.current

    assert_raises(RubyLLM::CancelledError) { @chat.complete { } }

    assert_operator Time.current - started, :<, 1.5
    reply = @chat.messages.reload.last
    assert_equal "assistant", reply.role
    assert_predicate reply.content, :present?
    assert_operator reply.content.split.size, :<, 60
    assert_nil @chat.reload.claim_token
    assert_not @chat.cancelled?, "the request is consumed"
  end

  test "a cancel while a tool runs lets the tool finish and keep its result" do
    self.class.tool_seconds = 1.5
    stub_replies tool_call(:write, body: "slow"), "never asked"
    @chat.messages.create!(role: "user", content: "write slowly")
    Thread.new { sleep 0.2; Chat.find(@chat.id).cancel }

    assert_raises(RubyLLM::CancelledError) { @chat.complete }

    assert_equal 1, WRITES.size
    call = RubyLLM::ActiveRecord::ToolCall.sole
    assert_not_nil call.result_id
    assert_not_includes @chat.messages.reload.map(&:content), "never asked"
  end

  # --- Plan case 4: Sure's gate preempting a stream ---

  test "an error raised mid-stream after a tool round: no tool runs twice when the turn is retried" do
    stub_replies tool_call(:write, body: "once"), "the answer streams here", interval: 0.01
    chunks = 0

    assert_raises(Preempted) do
      @chat.ask("write then answer") { |chunk| raise Preempted if chunk.content.present? && (chunks += 1) == 2 }
    end
    after_preempt = @chat.messages.reload.map { [ _1.role, _1.content ] }

    stub_replies "the answer streams here"
    @chat.complete

    assert_equal 1, WRITES.size
    assert_equal "the answer streams here", @chat.messages.reload.last.content
    assert_equal 1, @chat.messages.where(role: "assistant").where.not(content: [ nil, "" ]).count, after_preempt.inspect
  end

  # --- Recovery: what Chat.interrupted finds ---

  test "Chat.interrupted finds a chat whose run died, not an unanswered one nobody claimed" do
    died = runner(Chat.new(user: @user, title: "Spike B").with_context(CONTEXT)
                  .with_model("qwen3.6", provider: :openai, assume_model_exists: true).tap(&:save!))
    died.messages.create!(role: "user", content: "x")
    died.update_columns(claim_token: "dead", claimed_until: 1.minute.ago)
    @chat.messages.create!(role: "user", content: "never enqueued")

    ids = Chat.interrupted.pluck(:id)

    assert_includes ids, died.id
    assert_not_includes ids, @chat.id
  end

  # --- Shutdown: Sidekiq's :shutdown event caps every claim at its exit deadline ---

  test "process_exits_by caps a running claim, so Chat.interrupted finds it right after the exit" do
    stub_replies "a long streamed answer with many words in it", interval: 0.1
    @chat.messages.create!(role: "user", content: "talk")
    running = Thread.new { runner(Chat.find(@chat.id)).complete { } }
    sleep 0.05 until Chat.find(@chat.id).running?

    RubyLLM::ActiveRecord::RunClaims.process_exits_by(3.seconds.from_now)
    sleep 0.3

    # Tests run under the executor's query cache; the claim is another thread's write.
    assert_operator Chat.uncached { Chat.find(@chat.id).claimed_until }, :<=, 4.seconds.from_now
    running.value
  ensure
    RubyLLM::ActiveRecord::RunClaims.instance_variable_set(:@exit_deadline, nil)
  end

  # --- Capsule: tool threads see the job's fiber storage ---

  test "tool threads inherit Fiber storage, so the capsule and lane follow" do
    stub_replies tool_call(:write, body: "threaded"), "done"
    @chat.to_llm.with_tool_options(concurrency: :threads)

    Fiber[:ai_capsule] = :ai_chat
    @chat.ask("write")

    assert_equal :ai_chat, WRITES.sole[:capsule]
    assert_not_equal Thread.current.object_id, WRITES.sole[:thread]
  ensure
    Fiber[:ai_capsule] = nil
  end

  private
    def runner(chat)
      chat.with_context(CONTEXT).with_model("qwen3.6", provider: :openai, assume_model_exists: true)
      chat.to_llm.with_tools(WriteTool.new, ApprovalWriteTool.new, RaisingTool.new)
      chat
    end
end
