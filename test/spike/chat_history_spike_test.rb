require "test_helper"
require "ruby_llm/test_helper"

# Spike C (docs/proposals/v0.8/pr-6-chat.md): what goes out on the wire. Requests reach WebMock as
# chat-completions bodies; replies are canned chat-completions JSON.
class ChatHistorySpikeTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper

  def self.endpoint_provider
    Class.new(RubyLLM::Providers::OpenAI) do
      protocol :responses, RubyLLM::Providers::OpenAI::Responses
      protocol :chat_completions, RubyLLM::Protocols::ChatCompletions
    end
  end
  RubyLLM::Provider.register :spike_c_local, endpoint_provider

  CONTEXT = RubyLLM.context do |config|
    config.openai_api_key = "stub-not-a-real-key"
    config.openai_api_base = "http://local.test/v1"
    config.spike_c_local_protocol = :chat_completions
  end

  class AccountsTool < RubyLLM::Tool
    def self.tool_name = "get_accounts"
    description "Lists accounts."
    def execute = { "zeta" => 1, "alpha" => "Tom & Jerry <joint>", "mid" => [ 3, 1, 2 ] }
  end

  setup do
    @bodies = []
    @replies = []
    stub_request(:post, "http://local.test/v1/chat/completions").to_return do |request|
      @bodies << request.body
      { status: 200, headers: { "Content-Type" => "application/json" }, body: @replies.shift.to_json }
    end
    @chat = Chat.new(user: users(:family_admin), title: "Spike C")
    drive(@chat).save!
  end

  test "a reload between turns replays turn one's bytes as the prefix of turn two (#5078)" do
    @replies.push(tool_reply("get_accounts"), text_reply("You have three."), text_reply("Still three."))
    @chat.ask("Accounts?")

    drive(Chat.find(@chat.id)).ask("And now?")

    last_of_turn_one = JSON.parse(@bodies[1])["messages"]
    turn_two = JSON.parse(@bodies[2])["messages"]
    assert_equal last_of_turn_one.map(&:to_json), turn_two.first(last_of_turn_one.size).map(&:to_json)
    turn_one_raw = @bodies[1][0...@bodies[1].index('],"stream"')]
    assert @bodies[2].start_with?(turn_one_raw), "turn one's raw bytes begin turn two's request"
  end

  test "a tool's Hash result goes out with & < > escaped by Rails (#1832)" do
    @replies.push(tool_reply("get_accounts"), text_reply("You have three."))
    @chat.ask("Accounts?")

    assert_equal '{"zeta":1,"alpha":"Tom \\u0026 Jerry \\u003cjoint\\u003e","mid":[3,1,2]}', tool_content(@bodies[1])
  end

  test "a tool that returns JSON.generate's String goes out as written" do
    AccountsTool.any_instance.stubs(:execute).returns(JSON.generate({ "zeta" => 1, "alpha" => "Tom & Jerry <joint>" }))
    @replies.push(tool_reply("get_accounts"), text_reply("You have three."))
    @chat.ask("Accounts?")

    assert_equal '{"zeta":1,"alpha":"Tom & Jerry <joint>"}', tool_content(@bodies[1])
  end

  test "an overflow error becomes the too-long reply_error" do
    stub_request(:post, "http://local.test/v1/chat/completions")
      .to_return(status: 400, body: { error: { message: "the request exceeds the available context size, try increasing it" } }.to_json)

    assert_raises(RubyLLM::ContextLengthExceededError) { @chat.ask("x" * 100) }
    assert_match(/long/i, @chat.reload.reply_error)
  end

  test "dropping the oldest messages from the in-memory chat shortens the request and keeps the rows" do
    @replies.push(text_reply("one"), text_reply("two"), text_reply("three"))
    @chat.ask("first")
    @chat.ask("second")
    rows = @chat.messages.reload.count

    reloaded = drive(Chat.find(@chat.id))
    reloaded.to_llm.messages.shift(2)
    reloaded.ask("third")

    sent = JSON.parse(@bodies.last)["messages"].map { _1["content"] }
    assert_equal %w[second two third], sent
    assert_equal rows + 2, @chat.messages.reload.count
  end

  test "before_request can drop the oldest messages from the payload instead" do
    @replies.push(text_reply("one"), text_reply("two"))
    @chat.ask("first")
    @chat.to_llm.before_request { |payload| payload[:messages] = payload[:messages].last(1) if payload[:messages].size > 2 }

    @chat.ask("second")

    assert_equal [ "second" ], JSON.parse(@bodies.last)["messages"].map { _1["content"] }
  end

  private
    def tool_content(body)
      JSON.parse(body)["messages"].find { _1["role"] == "tool" }["content"]
    end

    def drive(chat)
      chat.with_context(CONTEXT).with_model("qwen3.6", provider: :spike_c_local, assume_model_exists: true)
      chat.to_llm.with_tools(AccountsTool.new)
      chat
    end

    def text_reply(text)
      { id: "x", object: "chat.completion", model: "qwen3.6",
        choices: [ { index: 0, message: { role: "assistant", content: text }, finish_reason: "stop" } ],
        usage: { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 } }
    end

    def tool_reply(name)
      { id: "x", object: "chat.completion", model: "qwen3.6",
        choices: [ { index: 0, finish_reason: "tool_calls",
                     message: { role: "assistant", content: nil,
                                tool_calls: [ { id: "call_0", type: "function", function: { name:, arguments: "{}" } } ] } } ],
        usage: { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 } }
    end
end
