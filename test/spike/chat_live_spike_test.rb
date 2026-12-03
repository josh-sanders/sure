require "test_helper"
require "ruby_llm/test_helper"

# Spike D (docs/proposals/v0.8/pr-6-chat.md): RubyLLM's persisted chat against live servers.
# Opt-in: SPIKE_LIVE=1 with the llm-spike .env.local loaded. Prints what it sees for the report.
class ChatLiveSpikeTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  def self.endpoint_provider
    Class.new(RubyLLM::Providers::OpenAI) do
      protocol :responses, RubyLLM::Providers::OpenAI::Responses
      protocol :chat_completions, RubyLLM::Protocols::ChatCompletions
    end
  end
  %i[spike_llama spike_kilo spike_openclaw].each { RubyLLM::Provider.register _1, endpoint_provider }

  ENDPOINTS = {
    llama: { slug: :spike_llama, model: "qwen3.6-35b-a3b-mtp", base: ENV["SPIKE_LLAMA_CPP_URL"], key: ENV["SPIKE_LLAMA_CPP_API_KEY"] },
    kilo: { slug: :spike_kilo, model: "kilo-auto/free", base: "https://api.kilo.ai/api/gateway", key: ENV["KILO_API_KEY"],
            headers: { "X-KiloCode-OrganizationId" => ENV["KILO_ORG_ID"].to_s } },
    # Kilo's gateway speaks Anthropic's Messages API at <base>/v1/messages, but takes a Bearer token.
    haiku: { slug: :anthropic, model: "anthropic/claude-haiku-4.5", base: "https://api.kilo.ai/api/gateway", key: ENV["KILO_API_KEY"],
             headers: { "Authorization" => "Bearer #{ENV['KILO_API_KEY']}", "X-KiloCode-OrganizationId" => ENV["KILO_ORG_ID"].to_s } },
    openclaw: { slug: :spike_openclaw, model: "openclaw", base: "http://127.0.0.1:18789/v1", key: ENV["SPIKE_OPENCLAW_TOKEN"] }
  }.freeze

  class AccountsTool < RubyLLM::Tool
    def self.tool_name = "get_accounts"
    description "Lists the user's bank accounts with balances."
    def execute = JSON.generate({ "accounts" => [ { "name" => "Everyday", "balance" => 1234.5 }, { "name" => "Savings", "balance" => 9000 } ] })
  end

  class CategoriesTool < RubyLLM::Tool
    def self.tool_name = "get_categories"
    description "Lists the user's spending categories."
    def execute = JSON.generate({ "categories" => %w[Groceries Rent Coffee] })
  end

  setup do
    skip "SPIKE_LIVE=1 to run" unless ENV["SPIKE_LIVE"]
    # WebMock buffers a whole response even with net connect allowed, which hides streaming.
    VCR.turn_off!(ignore_cassettes: true)
    WebMock.disable!
    @user = users(:family_admin)
  end

  teardown do
    WebMock.enable!
    VCR.turn_on!
    WebMock.disable_net_connect!(allow_localhost: true)
    next unless ENV["SPIKE_LIVE"]

    ids = @chat_ids || []
    RubyLLM::ActiveRecord::QueuedMessage.where(chat_id: ids).delete_all
    RubyLLM::ActiveRecord::Usage.where(chat_id: ids).delete_all
    RubyLLM::ActiveRecord::ToolCall.where(message_id: Message.where(chat_id: ids).select(:id)).delete_all
    Message.where(chat_id: ids).delete_all
    Chat.where(id: ids).delete_all
  end

  %i[llama kilo haiku].each do |name|
    test "#{name}: a streamed turn with a tool round, then a second turn after a reload" do
      chat = new_chat(name)
      chunks = 0
      chat.ask("Use the get_accounts tool and tell me my total balance. Answer in one short sentence.") { chunks += 1 }

      report(name, "turn 1", chat, chunks:)
      assert_includes chat.messages.map(&:role), "tool"
      assert_predicate chat.messages.last.content, :present?

      again = drive(Chat.find(chat.id), name)
      again.ask("Now use get_categories and list them in one line.") { }
      report(name, "turn 2 after reload", again)
      assert_predicate again.messages.last.content, :present?
    end
  end

  test "llama: two tool calls in one response, and the ids the server gives them" do
    chat = new_chat(:llama)
    chat.ask("Call get_accounts and get_categories at the same time, then summarise both in one line.") { }
    report(:llama, "parallel calls", chat)
  end

  test "llama: an overflow is ContextLengthExceededError" do
    chat = new_chat(:llama)
    error = assert_raises(RubyLLM::Error) { chat.ask("lorem ipsum " * 150_000) }
    puts "\n[llama overflow] #{error.class}: #{error.message.to_s[0, 200]} reply_error=#{chat.reload.reply_error.inspect}"
    assert_kind_of RubyLLM::ContextLengthExceededError, error
  end

  test "llama: the heartbeat renews the claim during a long reply, and a cancel stops it" do
    chat = new_chat(:llama)
    seen = []
    watcher = Thread.new do
      loop do
        sleep 1
        seen << Chat.uncached { Chat.where(id: chat.id).pick(:claimed_until) }
        if seen.size == 22
          Chat.find(chat.id).cancel
          break
        end
      end
    end
    started = Time.current
    error = assert_raises(RubyLLM::CancelledError) do
      chat.ask("Write a 3000-word essay on the history of double-entry bookkeeping. No tools.") { }
    end
    watcher.join
    puts "\n[llama heartbeat] distinct claimed_until values: #{seen.compact.uniq.size} (#{seen.compact.uniq.map { _1.strftime('%T') }.join(', ')})"
    puts "[llama cancel] raised #{error.class} after #{(Time.current - started).round(1)} s; kept #{chat.messages.reload.last.content.to_s.split.size} words"
    assert_operator seen.compact.uniq.size, :>=, 2
  end

  test "llama: where a cancel lands in a live stream" do
    chat = new_chat(:llama)
    stamps = []
    t0 = Time.current
    Thread.new { sleep 10; Chat.find(chat.id).cancel; stamps << [ :cancel_requested, (Time.current - t0).round(1) ] }
    begin
      chat.ask("Write a 3000-word essay on the history of double-entry bookkeeping. No tools.") do |chunk|
        stamps << [ :chunk, (Time.current - t0).round(1) ] if stamps.count { _1[0] == :chunk } < 400
      end
    rescue => e
      stamps << [ e.class.name, (Time.current - t0).round(1) ]
    end
    chunk_times = stamps.select { _1[0] == :chunk }.map(&:last)
    puts "\n[llama cancel trace] chunks=#{chunk_times.size} first=#{chunk_times.first} last=#{chunk_times.last} events=#{stamps.reject { _1[0] == :chunk }.inspect}"
    puts "[llama cancel trace] gaps>2s: #{chunk_times.each_cons(2).select { |a, b| b - a > 2 }.inspect}"
    puts "[llama cancel trace] saved words=#{chat.messages.reload.last.content.to_s.split.size} role=#{chat.messages.last.role}"
  end

  test "kilo: a reasoning model out of output budget leaves no text" do
    chat = new_chat(:kilo)
    chat.to_llm.with_max_output_tokens(16)
    chat.ask("Explain double-entry bookkeeping.") { }
    last = chat.messages.reload.last
    puts "\n[kilo budget] content=#{last.content.inspect} finish_reason=#{last.finish_reason.inspect} thinking=#{last.thinking_text.to_s[0, 60].inspect}"
    assert_nil last.content
    assert_nil chat.reload.reply_error, "the gem saves an empty answer as a success, so Sure's guard writes reply_error"
  end

  test "openclaw: agent mode headers and a session per chat" do
    chat = new_chat(:openclaw)
    chat.to_llm.with_headers("x-openclaw-agent-id" => "main", "x-openclaw-session-key" => "sure-chat-#{chat.id}")
    started = Time.current
    reply = chat.ask("What is my total account balance? One sentence.") { }
    puts "\n[openclaw] #{(Time.current - started).round} s; reply=#{reply&.content.to_s[0, 120].inspect} rows=#{Message.where(chat_id: chat.id).count}"
    report(:openclaw, "turn 1", chat)
    usage = chat.ruby_llm_usages.last
    puts "[openclaw usage] input=#{usage&.input_tokens.inspect} output=#{usage&.output_tokens.inspect}"
    assert_predicate chat.messages.last.content, :present?
  end

  private
    def new_chat(name)
      drive(Chat.new(user: @user, title: "Spike D #{name}"), name).tap(&:save!).tap { (@chat_ids ||= []) << _1.id }
    end

    def drive(chat, name)
      e = ENDPOINTS.fetch(name)
      context = RubyLLM.context do |config|
        if e[:slug] == :anthropic
          config.anthropic_api_key = e[:key]
          config.anthropic_api_base = e[:base] if e[:base]
        else
          config.openai_api_key = e[:key]
          config.openai_api_base = e[:base]
          config.public_send(:"#{e[:slug]}_protocol=", :chat_completions)
        end
        config.request_timeout = ENV.fetch("SPIKE_TIMEOUT", 300).to_i
      end
      chat.with_context(context).with_model(e[:model], provider: e[:slug], assume_model_exists: true)
      chat.to_llm.with_tools(AccountsTool.new, CategoriesTool.new)
      chat.to_llm.with_headers(e[:headers]) if e[:headers]
      chat
    end

    def report(name, label, chat, chunks: nil)
      calls = RubyLLM::ActiveRecord::ToolCall.where(message_id: chat.messages.select(:id)).order(:created_at)
      puts "\n[#{name} #{label}] roles=#{chat.messages.reload.map(&:role).join(',')} chunks=#{chunks.inspect}"
      puts "  tool calls: #{calls.map { "#{_1.name}(#{_1.tool_call_id}, provider #{_1.provider_call_id.inspect})" }.join('; ')}"
      puts "  answer: #{chat.messages.last.content.to_s[0, 120].inspect} finish=#{chat.messages.last.finish_reason.inspect} thinking=#{chat.messages.last.thinking_text.present?}"
      puts "  usage rows: #{chat.ruby_llm_usages.count} (#{chat.ruby_llm_usages.map { "#{_1.provider}/#{_1.status}" }.uniq.join(', ')})"
    end
end
