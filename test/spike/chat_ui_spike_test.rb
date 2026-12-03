require "application_system_test_case"
require "ruby_llm/test_helper"

# Spike E (docs/proposals/v0.8/pr-6-chat.md): PR 6's chat page on RubyLLM's persisted chat, in a
# browser. Replies are scripted; the turn runs on a thread, as a job would. Screenshots go to
# test/spike/screens/.
class ChatUiSpikeTest < ApplicationSystemTestCase
  include RubyLLM::TestHelper
  self.use_transactional_tests = false

  CONTEXT = RubyLLM.context { |config| config.openai_api_key = "stub-not-a-real-key" }
  SCREENS = Rails.root.join("test/spike/screens")
  BROADCASTS = Concurrent::Array.new
  ActionCable::Server::Base.prepend(Module.new do
    def broadcast(broadcasting, message, **)
      BROADCASTS << message.to_s
      super
    end
  end)

  class AccountsTool < RubyLLM::Tool
    def self.tool_name = "get_accounts"
    description "Lists accounts."
    def execute = JSON.generate({ "accounts" => [ { "name" => "Everyday", "balance" => 1234.5 } ] })
  end

  class DeleteTransactionTool < RubyLLM::Tool
    requires_approval
    def self.tool_name = "delete_transaction"
    description "Deletes a transaction."
    parameters { string :name, description: "The transaction" }
    def execute(name:) = JSON.generate({ "deleted" => name })
  end

  setup do
    # The test environment's cable adapter never reaches a browser.
    ActionCable.server.config.cable = { "adapter" => "async" }
    ActionCable.server.config.disable_request_forgery_protection = true
    ActionCable.server.restart
    @broadcast = RubyLLM.config.broadcast_messages
    RubyLLM.config.broadcast_messages = true
    Capybara.raise_server_errors = false # the old chat sidebar on the dashboard isn't ported
    @user = users(:family_admin)
    spike_sign_in(@user)
    @chat = runner(Chat.new(user: @user, title: "Spike E: chat on RubyLLM")).tap(&:save!)
  end

  teardown do
    RubyLLM.config.broadcast_messages = @broadcast
    Capybara.raise_server_errors = true
    ids = Chat.where(user: @user).where("title LIKE 'Spike E%'").pluck(:id)
    RubyLLM::ActiveRecord::QueuedMessage.where(chat_id: ids).delete_all
    RubyLLM::ActiveRecord::Usage.where(chat_id: ids).delete_all
    RubyLLM::ActiveRecord::ToolCall.where(message_id: Message.where(chat_id: ids).select(:id)).delete_all
    Message.where(chat_id: ids).delete_all
    Chat.where(id: ids).delete_all
  end

  test "history with a tool round and reasoning, a streamed reply, a queued message, then Stop" do
    seed_history
    visit spike_chat_path(@chat)
    assert_text "You have $1,234.50 in Everyday."
    find("summary", text: "Reasoning").click
    shot "1-history-reasoning"

    page.execute_script(<<~JS)
      window.__seen = []; document.addEventListener("turbo:before-stream-render", e => window.__seen.push(e.target.getAttribute("action")));
      window.__visits = 0; document.addEventListener("turbo:visit", () => window.__visits++);
    JS
    stub_replies (1..80).map { "word#{_1}" }.join(" "), interval: 0.1
    turn = Thread.new { run_turn { _1.ask("Write a long answer.") { |chunk| chunk.message.broadcast_chunk(chunk) } } }
    sleep 3
    actions = BROADCASTS.map { _1[/action="(\w+)"/, 1] }.tally
    puts "\n[spike E] browser saw #{page.evaluate_script('window.__seen').tally.inspect}, visits=#{page.evaluate_script('window.__visits')}, baseURI=#{page.evaluate_script('document.baseURI')} currentVisit=#{page.evaluate_script('!!Turbo.session.navigator.currentVisit')} url=#{page.current_url}"
    puts "\n[spike E] broadcast actions in 3 s: #{actions.inspect}; page has user message: #{page.has_text?('Write a long answer.', wait: 0)}"
    assert_selector "#waiting", text: "Writing a reply"
    assert_text "word10", wait: 10
    shot "2-streaming"

    runner(Chat.find(@chat.id)).queue("And my savings?", sender: @user)
    Turbo::StreamsChannel.broadcast_refresh_to(@chat) # what the composer's redirect would do
    assert_text "Joins the reply that's running", wait: 10
    puts "\n[spike E] after a mid-stream refresh, word10 still shown: #{page.has_text?('word10', wait: 0)}"
    shot "3-queued"

    find("#waiting").click_button("Stop")
    turn.join(10)
    assert_no_selector "#waiting", wait: 10
    shot "4-stopped"
  end

  test "a destructive tool asks first; Approve runs it" do
    stub_replies tool_call(:delete_transaction, name: "Coffee, 3 Dec"), "Deleted the coffee."
    run_turn { _1.ask("Delete the coffee transaction.") }
    visit spike_chat_path(@chat)
    assert_text "Change your data with delete_transaction?"
    shot "5-approval"

    click_button "Approve"
    assert_no_text "Change your data with", wait: 10
    run_turn(&:complete)
    assert_text "Deleted the coffee.", wait: 10
    shot "6-approved"
  end

  test "a failed reply shows its reply_error" do
    stub_replies RubyLLM::ServerError.new("upstream exploded")
    run_turn { _1.ask("Hello?") rescue nil }
    visit spike_chat_path(@chat)
    assert_selector "[role=alert], .text-destructive", wait: 5
    shot "7-reply-error"
  end

  private
    # The dashboard a login lands on still renders the old chat sidebar, which this branch removed.
    def spike_sign_in(user)
      visit new_session_path
      within(%(form[action='#{sessions_path}'])) do
        find("input[type='email']").set(user.email)
        find("input[type='password']").set(user_password_test)
        find("[type='submit']").click
      end
      assert_no_current_path new_session_path, wait: 10
    end

    def runner(chat)
      chat.with_context(CONTEXT).with_model("qwen3.6", provider: :openai, assume_model_exists: true)
      chat.to_llm.with_tools(AccountsTool.new, DeleteTransactionTool.new)
      chat
    end

    def run_turn
      yield runner(Chat.find(@chat.id))
    rescue RubyLLM::CancelledError
      nil
    end

    def seed_history
      at = 10.minutes.ago
      @chat.messages.create!(role: "user", content: "What's in my accounts?", created_at: at)
      calls = @chat.messages.create!(role: "assistant", content: nil, created_at: at + 1,
                                     thinking_text: "The user wants balances. I'll call get_accounts, then sum them.")
      result = @chat.messages.create!(role: "tool", content: '{"accounts":[{"name":"Everyday","balance":1234.5}]}', created_at: at + 2)
      RubyLLM::ActiveRecord::ToolCall.create!(message: calls, result:, tool_call_id: SecureRandom.uuid, name: "get_accounts")
      @chat.messages.create!(role: "assistant", content: "You have $1,234.50 in Everyday.", created_at: at + 3)
    end

    def shot(name)
      page.save_screenshot(SCREENS.join("#{name}.png").to_s)
    end
end
