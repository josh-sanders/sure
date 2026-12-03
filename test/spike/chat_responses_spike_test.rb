require "test_helper"
require "ruby_llm/test_helper"
require "net/http"

# Spike D (docs/proposals/v0.8/pr-6-chat.md): OpenAI's Responses API through RubyLLM's persisted chat
# (store: false, encrypted reasoning replayed) against previous_response_id chaining, for the same
# two turns with a tool round each. Opt-in: SPIKE_LIVE=1 and SPIKE_OPENAI_API_KEY.
class ChatResponsesSpikeTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  # SPIKE_RESPONSES_VIA=kilo runs the stateless side through Kilo's gateway, which refuses
  # store and previous_response_id, so the chained side needs OpenAI itself.
  VIA_KILO = ENV["SPIKE_RESPONSES_VIA"] == "kilo"
  MODEL = VIA_KILO ? "openai/gpt-5-mini" : "gpt-5-mini"
  TURNS = [ "Use get_accounts and tell me my total balance in one sentence.",
            "Now use get_categories and say which one my rent goes under, in one sentence." ].freeze
  RESULTS = {
    "get_accounts" => { "accounts" => [ { "name" => "Everyday", "balance" => 1234.5 }, { "name" => "Savings", "balance" => 9000 } ] },
    "get_categories" => { "categories" => %w[Groceries Housing Coffee] }
  }.freeze

  class AccountsTool < RubyLLM::Tool
    def self.tool_name = "get_accounts"
    description "Lists the user's bank accounts with balances."
    def execute = JSON.generate(RESULTS["get_accounts"])
  end

  class CategoriesTool < RubyLLM::Tool
    def self.tool_name = "get_categories"
    description "Lists the user's spending categories."
    def execute = JSON.generate(RESULTS["get_categories"])
  end

  setup do
    skip "SPIKE_LIVE=1 to run" unless ENV["SPIKE_LIVE"]
    VCR.turn_off!(ignore_cassettes: true)
    WebMock.disable!
  end

  teardown do
    WebMock.enable!
    VCR.turn_on!
    next unless ENV["SPIKE_LIVE"]

    ids = Chat.where(title: "Spike D Responses").pluck(:id)
    RubyLLM::ActiveRecord::Usage.where(chat_id: ids).delete_all
    RubyLLM::ActiveRecord::ToolCall.where(message_id: Message.where(chat_id: ids).select(:id)).delete_all
    Message.where(chat_id: ids).delete_all
    Chat.where(id: ids).delete_all
  end

  test "stateless replay against previous_response_id, two turns with a tool round each" do
    stateless = run_stateless
    chained = VIA_KILO ? [] : run_chained
    puts "\n[responses] previous_response_id not run: Kilo refuses store and previous_response_id" if VIA_KILO

    puts "\n[responses] per request: input / cached / reasoning / output tokens"
    { "stateless (RubyLLM)" => stateless, "previous_response_id" => chained }.each do |label, rows|
      billed = rows.sum { _1[:input] - _1[:cached] }
      puts "  #{label}: #{rows.map { "#{_1[:input]}/#{_1[:cached]}/#{_1[:reasoning]}/#{_1[:output]}" }.join('  ')}  " \
           "=> input #{rows.sum { _1[:input] }}, uncached #{billed}, reasoning #{rows.sum { _1[:reasoning] }}, output #{rows.sum { _1[:output] }}"
      rows.each { puts "    #{_1[:note]}" if _1[:note] }
    end
  end

  private
    def run_stateless
      payloads = []
      context = RubyLLM.context do |config|
        if VIA_KILO
          config.openai_api_key = ENV["KILO_API_KEY"]
          config.openai_api_base = "https://api.kilo.ai/api/gateway"
        else
          config.openai_api_key = ENV["SPIKE_OPENAI_API_KEY"]
        end
      end
      chat = Chat.new(user: users(:family_admin), title: "Spike D Responses")
      drive(chat, context, payloads).save!
      chat.ask(TURNS[0]) { }
      first_answer = chat.messages.last.content

      again = drive(Chat.find(chat.id), context, payloads)
      again.ask(TURNS[1]) { }

      signatures = again.messages.where.not(thinking_signature: nil).count
      puts "\n[responses stateless] answers: #{first_answer.inspect} / #{again.messages.last.content.inspect}"
      puts "[responses stateless] messages with encrypted reasoning saved: #{signatures}; roles=#{again.messages.map(&:role).join(',')}"
      payloads.each_with_index do |p, i|
        items = Array(p[:input])
        puts "  request #{i + 1}: store=#{p[:store].inspect} include=#{p[:include].inspect} input items=#{items.size} " \
             "reasoning items=#{items.count { _1[:type].to_s == 'reasoning' }} previous_response_id=#{p.key?(:previous_response_id)}"
      end

      again.ruby_llm_usages.order(:created_at).map do |u|
        { input: u.input_tokens.to_i, cached: u.cache_read_tokens.to_i, reasoning: u.thinking_tokens.to_i, output: u.output_tokens.to_i }
      end
    end

    def drive(chat, context, payloads)
      chat.with_context(context).with_model(MODEL, provider: :openai, assume_model_exists: VIA_KILO)
      chat.to_llm.with_headers("X-KiloCode-OrganizationId" => ENV["KILO_ORG_ID"].to_s) if VIA_KILO
      chat.to_llm.with_tools(AccountsTool.new, CategoriesTool.new)
      chat.to_llm.before_request { |payload| payloads << payload.deep_dup }
      chat
    end

    def run_chained
      tools = %w[get_accounts get_categories].map do |name|
        { type: "function", name:, description: "Lists the user's #{name.delete_prefix('get_')}.", parameters: { type: "object", properties: {}, additionalProperties: false } }
      end
      rows = []
      previous = nil
      TURNS.each do |turn|
        input = [ { role: "user", content: turn } ]
        loop do
          body = { model: MODEL, input:, tools:, store: true, previous_response_id: previous }.compact
          response = post_response(body)
          usage = response["usage"]
          rows << { input: usage["input_tokens"], cached: usage.dig("input_tokens_details", "cached_tokens").to_i,
                    reasoning: usage.dig("output_tokens_details", "reasoning_tokens").to_i, output: usage["output_tokens"] }
          previous = response["id"]
          calls = response["output"].select { _1["type"] == "function_call" }
          break if calls.empty?

          input = calls.map { { type: "function_call_output", call_id: _1["call_id"], output: JSON.generate(RESULTS.fetch(_1["name"])) } }
        end
      end
      rows
    end

    def post_response(body)
      uri = URI("https://api.openai.com/v1/responses")
      request = Net::HTTP::Post.new(uri, "Authorization" => "Bearer #{ENV['SPIKE_OPENAI_API_KEY']}", "Content-Type" => "application/json")
      request.body = JSON.generate(body)
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 120) { _1.request(request) }
      JSON.parse(response.body).tap { raise "OpenAI #{response.code}: #{_1['error']}" unless response.is_a?(Net::HTTPSuccess) }
    end
end
