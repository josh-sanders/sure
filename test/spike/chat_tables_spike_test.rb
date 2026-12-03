require "test_helper"
require "ruby_llm/test_helper"

# Spike A (docs/proposals/v0.8/pr-6-chat.md): RubyLLM's persisted chat on Sure's own tables after
# PR 6's migrations: uuid keys, no STI, the family as usage owner. Replies are scripted; nothing
# leaves the process.
class ChatTablesSpikeTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper

  class LookupTool < RubyLLM::Tool
    def self.tool_name = "get_accounts"
    description "Lists accounts."
    def execute = { "accounts" => [ { "name" => "Everyday", "balance" => 10 } ] }
  end

  # Sure builds one RubyLLM context per endpoint; the key only satisfies configuration.
  CONTEXT = RubyLLM.context { |config| config.openai_api_key = "stub-not-a-real-key" }

  setup do
    @user = users(:family_admin)
    @chat = Chat.create!(user: @user, title: "Spike").with_context(CONTEXT)
    @chat.with_model("qwen3.6", provider: :openai, assume_model_exists: true)
    @chat.to_llm.with_tools(LookupTool.new)
  end

  test "a turn with a tool round persists on Sure's tables with uuid keys" do
    stub_replies tool_call(:get_accounts), "You have one account."

    @chat.ask("What accounts do I have?")

    assert_equal %w[user assistant tool assistant], @chat.messages.reload.map(&:role)
    call = RubyLLM::ActiveRecord::ToolCall.sole
    assert_equal "Message", call.message_type
    assert_equal @chat.messages.second.id, call.message_id
    assert_equal @chat.messages.third.id, call.result_id
    assert_match(/\A\h{8}-/, call.message_id)
    assert_equal "You have one account.", @chat.messages.last.content
  end

  test "usage rows are owned by the family and linked to the chat and message" do
    stub_replies "Hello."

    @chat.ask("Hi")

    usage = @chat.ruby_llm_usages.sole
    assert_equal [ "Family", @user.family_id ], [ usage.owner_type, usage.owner_id ]
    assert_equal [ "Chat", @chat.id ], [ usage.chat_type, usage.chat_id ]
    assert_equal @chat.messages.last.id, usage.message_id
  end

  test "the latest message is found by time, whatever the random uuids sort as" do
    stub_replies "Hello."
    old = @chat.messages.create!(role: "user", content: "first", created_at: 2.minutes.ago)
    new = @chat.messages.create!(role: "assistant", content: "second", created_at: 1.minute.ago)
    Message.where(id: old.id).update_all(id: "ffffffff-ffff-4fff-bfff-ffffffffffff")
    Message.where(id: new.id).update_all(id: "00000000-0000-4000-8000-000000000000")

    # RubyLLM's placeholder and unfinished-reply lookups call order(:id).last on the association,
    # whose own order(:created_at, :id) comes first: time decides, so random uuids are safe.
    assert_equal "second", @chat.send(:messages_association).order(:id).last.content
  end

  test "tool call ids may repeat across chats but not within a message" do
    other = Chat.create!(user: @user, title: "Other")
    a = @chat.messages.create!(role: "assistant")
    b = other.messages.create!(role: "assistant")
    RubyLLM::ActiveRecord::ToolCall.create!(message: a, tool_call_id: "call_0", name: "get_accounts")
    RubyLLM::ActiveRecord::ToolCall.create!(message: b, tool_call_id: "call_0", name: "get_accounts")

    assert_raises(ActiveRecord::RecordNotUnique) do
      RubyLLM::ActiveRecord::ToolCall.create!(message: a, tool_call_id: "call_0", name: "get_accounts")
    end
  end

  test "a one-off chat, as generations make, also writes the ledger once the table exists" do
    stub_replies "{}"

    CONTEXT.chat(model: "qwen3.6", provider: :openai, assume_model_exists: true).ask("Categorize")

    assert_equal 1, RubyLLM::ActiveRecord::Usage.where(chat_id: nil).count
  end

  test "with the global ledger off, one-off chats write nothing and the persisted chat still does" do
    stub_replies "Hello."
    ledger = RubyLLM::Accounting::Usage.ledger
    RubyLLM::Accounting::Usage.ledger = nil

    CONTEXT.chat(model: "qwen3.6", provider: :openai, assume_model_exists: true).ask("Categorize")
    @chat.ask("Hi")

    assert_equal 0, RubyLLM::ActiveRecord::Usage.where(chat_id: nil).count
    assert_equal 1, @chat.ruby_llm_usages.count
  ensure
    RubyLLM::Accounting::Usage.ledger = ledger
  end

  test "a migrated chat with no model takes the route's model on its next turn" do
    stub_replies "Hello."
    chat = chats(:one).with_context(CONTEXT)
    assert_nil chat.ruby_llm_model_id

    chat.with_model("qwen3.6", provider: :openai, assume_model_exists: true)
    chat.ask("Again")

    assert_equal "qwen3.6", chat.reload.model.model_id
    assert_equal "Hello.", chat.messages.last.content
  end

  test "switching model between turns moves the chat's model row" do
    stub_replies "One.", "Two."
    @chat.ask("First")

    @chat.with_model("gpt-oss-20b", provider: :openai, assume_model_exists: true)
    @chat.ask("Second")

    assert_equal "gpt-oss-20b", @chat.reload.model.model_id
    assert_equal "openai", @chat.model.provider
    assert_equal 2, RubyLLM::ActiveRecord::Model.where(provider: "openai", model_id: %w[qwen3.6 gpt-oss-20b]).count
  end

  test "the visible scope leaves out tool rows and blank assistant rows" do
    stub_replies tool_call(:get_accounts), "You have one account."

    @chat.ask("What accounts do I have?")

    assert_equal [ "What accounts do I have?", "You have one account." ], @chat.messages.visible.map(&:content)
  end

  test "a chat seeded with an assistant message and no model call continues" do
    stub_replies "Sure, let's start with the uncategorized ones."
    @chat.messages.create!(role: "assistant", content: "Your weekly cleanup: 12 transactions need a category.")

    @chat.ask("Where do I start?")

    assert_equal %w[assistant user assistant], @chat.messages.reload.map(&:role)
  end

  test "history in the migrated shape replays as a tool round" do
    at = 1.hour.ago
    @chat.messages.create!(role: "user", content: "Coffee?", created_at: at)
    calls = @chat.messages.create!(role: "assistant", content: nil, created_at: at + 1)
    result = @chat.messages.create!(role: "tool", content: '{"total":42}', created_at: at + 1.000001)
    @chat.messages.create!(role: "assistant", content: "$42.", created_at: at + 1.000002)
    RubyLLM::ActiveRecord::ToolCall.create!(message: calls, result:, tool_call_id: "call_0", name: "get_transactions",
                                            arguments: { "search" => "coffee" }, thought_signature: "sig")

    reloaded = Chat.find(@chat.id).with_context(CONTEXT)
    # assume_model_exists isn't stored: a reloaded chat whose model isn't in the process's registry
    # raises (seen when this runs first) until the model is set again or the registry is reloaded.
    reloaded.with_model("qwen3.6", provider: :openai, assume_model_exists: true)
    replayed = reloaded.to_llm.messages

    assert_equal %i[user assistant tool assistant], replayed.map(&:role)
    assert_equal [ "call_0" ], replayed.second.tool_calls.keys
    assert_equal "sig", replayed.second.tool_calls["call_0"].thought_signature
    assert_equal "call_0", replayed.third.tool_call_id
  end

  test "the first chat copies RubyLLM's bundled catalog into an empty model table, once" do
    stub_replies "Hello."
    Chat.update_all(ruby_llm_model_id: nil)
    RubyLLM::ActiveRecord::Model.delete_all
    RubyLLM::ActiveRecord::Model.stubs(:registry_stored?).returns(false)

    Chat.create!(user: @user, title: "Fresh").with_context(CONTEXT)
        .with_model("qwen3.6", provider: :openai, assume_model_exists: true).ask("Hi")

    assert_operator RubyLLM::ActiveRecord::Model.count, :>, 1_000
  end

  test "a model table that already holds Sure's models gets no catalog copy" do
    stub_replies "Hello."
    Chat.update_all(ruby_llm_model_id: nil)
    RubyLLM::ActiveRecord::Model.delete_all
    RubyLLM::ActiveRecord::Model.stubs(:registry_stored?).returns(false)
    RubyLLM::ActiveRecord::Model.create!(provider: "openai", model_id: "qwen3.6", name: "qwen3.6")

    Chat.new(user: @user, title: "Fresh").with_context(CONTEXT)
        .with_model("qwen3.6", provider: :openai, assume_model_exists: true).ask("Hi")

    assert_equal [ %w[openai qwen3.6] ], RubyLLM::ActiveRecord::Model.pluck(:provider, :model_id).uniq, RubyLLM::ActiveRecord::Model.pluck(:provider, :model_id, :name).inspect
  end

  test "a chat saved before it has a model takes RubyLLM's default model" do
    chat = Chat.create!(user: @user, title: "No model yet")

    assert_equal RubyLLM.config.default_model, chat.model.model_id
  end

  test "saving the bundled catalog over Sure's local models leaves them answering" do
    stub_replies "One.", "Two."
    @chat.ask("First")

    RubyLLM::ActiveRecord::Model.save_to_database(RubyLLM.models)

    chat = Chat.find(@chat.id).with_context(CONTEXT).with_model("qwen3.6", provider: :openai, assume_model_exists: true)
    chat.ask("Second")
    assert_equal "Two.", chat.messages.last.content
  end

  test "after a reload, a turn's reasoning replays to its own model and is stripped for another" do
    stub_replies "One."
    @chat.ask("First")
    @chat.messages.last.update!(thinking_text: "private chain", thinking_signature: "SIGNATURE-FROM-QWEN")

    assert_includes next_payload(Chat.find(@chat.id), "qwen3.6"), "SIGNATURE-FROM-QWEN"
    assert_not_includes next_payload(Chat.find(@chat.id), "gpt-oss-20b"), "SIGNATURE-FROM-QWEN"
  end

  test "the Responses API never sends a Gemini signature" do
    stub_replies "Two."
    calls = @chat.messages.create!(role: "assistant", content: nil, created_at: 1.minute.ago)
    result = @chat.messages.create!(role: "tool", content: "{}", created_at: 59.seconds.ago)
    RubyLLM::ActiveRecord::ToolCall.create!(message: calls, result:, tool_call_id: "call_0", name: "get_accounts",
                                            thought_signature: "GEMINI-SIG")

    assert_not_includes next_payload(Chat.find(@chat.id), "gpt-oss-20b"), "GEMINI-SIG"
  end

  test "once the registry is reloaded from Sure's rows, a reloaded chat finds its local model" do
    stub_replies "Hello."
    @chat.ask("Hi") # wrote the qwen3.6 row
    RubyLLM.models.load_from_store

    assert_nothing_raised { Chat.find(@chat.id).with_context(CONTEXT).to_llm }
  ensure
    RubyLLM.models.load_from_json # back to the bundled catalog for the other tests
  end

  # Sure registers one RubyLLM provider per endpoint: the slug then names the endpoint, so the
  # gem's own producer check keeps one endpoint's signatures from another serving the same model.
  # Protocols aren't inherited, so each endpoint's class declares them.
  def self.endpoint_provider
    Class.new(RubyLLM::Providers::OpenAI) do
      protocol :responses, RubyLLM::Providers::OpenAI::Responses
      protocol :chat_completions, RubyLLM::Protocols::ChatCompletions
    end
  end
  LocalEndpoint = endpoint_provider
  CloudEndpoint = endpoint_provider
  RubyLLM::Provider.register :spike_local, LocalEndpoint
  RubyLLM::Provider.register :spike_cloud, CloudEndpoint

  test "an endpoint flag picks chat completions, where a migrated signature, with no producer, replays" do
    stub_replies "Two."
    calls = @chat.messages.create!(role: "assistant", content: nil, created_at: 1.minute.ago)
    result = @chat.messages.create!(role: "tool", content: "{}", created_at: 59.seconds.ago)
    RubyLLM::ActiveRecord::ToolCall.create!(message: calls, result:, tool_call_id: "call_0", name: "get_accounts",
                                            thought_signature: "GEMINI-SIG")

    body = endpoint_payload(Chat.find(@chat.id), :spike_local)

    assert_includes body, '"messages"'
    assert_includes body, "GEMINI-SIG"
  end

  test "the same model on two endpoints: a signature goes back only to the endpoint that made it" do
    stub_replies tool_call(:get_accounts), "One."
    @chat.with_context(endpoint_context).with_model("qwen3.6", provider: :spike_local, assume_model_exists: true)
    @chat.ask("First")
    RubyLLM::ActiveRecord::ToolCall.sole.update!(thought_signature: "LOCAL-SIG")

    assert_includes endpoint_payload(Chat.find(@chat.id), :spike_local), "LOCAL-SIG"
    assert_not_includes endpoint_payload(Chat.find(@chat.id), :spike_cloud), "LOCAL-SIG"
  end

  private
    def endpoint_context
      RubyLLM.context do |config|
        config.openai_api_key = "stub-not-a-real-key"
        config.openai_api_base = "http://endpoint.test/v1"
        config.spike_local_protocol = :chat_completions
        config.spike_cloud_protocol = :chat_completions
      end
    end

    def endpoint_payload(chat, slug)
      RubyLLM::TestHelper::Script.clear
      body = nil
      stub_request(:post, %r{endpoint.test}).to_return { |request| body = request.body; { status: 400, body: "{}" } }
      chat.with_context(endpoint_context).with_model("qwen3.6", provider: slug, assume_model_exists: true)
      chat.to_llm.with_tools(LookupTool.new)
      assert_raises(RubyLLM::Error) { chat.ask("Next") }
      body.to_s
    end

    # The scripted stub never renders a request, so this one goes to WebMock and fails.
    def next_payload(chat, model)
      RubyLLM::TestHelper::Script.clear
      body = nil
      stub_request(:post, %r{api.openai.com}).to_return { |request| body = request.body; { status: 400, body: "{}" } }
      chat.with_context(CONTEXT).with_model(model, provider: :openai, assume_model_exists: true)
      assert_raises(RubyLLM::Error) { chat.ask("Next") }
      body.to_s
    end
end
