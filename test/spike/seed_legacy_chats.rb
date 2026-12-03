# Spike A: writes today's chat shapes (before PR 6's migrations) so the data migration has
# something to move. Run with `bin/rails runner test/spike/seed_legacy_chats.rb [chats]`.
chats = Integer(ARGV.first || 1_000)
user_id = ActiveRecord::Base.connection.select_value("SELECT id FROM users ORDER BY created_at LIMIT 1")
raise "load fixtures first" unless user_id

conn = ActiveRecord::Base.connection
t0 = Time.current - 30.days
chats.times do |i|
  at = t0 + i.minutes
  chat_id = conn.select_value(<<~SQL)
    INSERT INTO chats (title, user_id, error, latest_assistant_response_id, created_at, updated_at)
    VALUES ('Chat #{i}', '#{user_id}', #{i % 10 == 0 ? "'{\"message\":\"Rate limited\",\"type\":\"Faraday::Error\"}'::jsonb" : 'NULL'},
            #{i.even? ? "'resp_#{i}'" : 'NULL'}, '#{at.iso8601(6)}', '#{at.iso8601(6)}')
    RETURNING id
  SQL
  msg = ->(type, content, status, offset) do
    conn.select_value(<<~SQL)
      INSERT INTO messages (chat_id, type, content, status, ai_model, created_at, updated_at)
      VALUES ('#{chat_id}', '#{type}', #{conn.quote(content)}, '#{status}', 'gpt-4.1',
              '#{(at + offset).iso8601(6)}', '#{(at + offset).iso8601(6)}')
      RETURNING id
    SQL
  end
  msg.("UserMessage", "What did I spend on coffee?", "complete", 1)
  answer = msg.("AssistantMessage", "You spent $42 on coffee.", "complete", 2)
  # A merged tool round (#4121): two calls on the answer, one with a Gemini signature.
  conn.execute(<<~SQL)
    INSERT INTO tool_calls (message_id, type, provider_id, provider_call_id, function_name, function_arguments, function_result, extra_content, created_at, updated_at)
    VALUES ('#{answer}', 'ToolCall::Function', 'fc_#{i}_a', 'call_0', 'get_transactions', '{"search":"coffee","page":1}', '{"total":42,"transactions":[{"name":"Cafe","amount":42}]}', NULL, now(), now()),
           ('#{answer}', 'ToolCall::Function', 'fc_#{i}_b', 'call_1', 'get_accounts', '{}', '{"accounts":[]}', '{"google":{"thought_signature":"sig-#{i}"}}', now(), now())
  SQL
  msg.("UserMessage", "And groceries?", "complete", 3)
  case i % 4
  when 0 then msg.("AssistantMessage", "", "pending", 4)                       # a blank bubble
  when 1 then msg.("AssistantMessage", "Partial ans", "failed", 4)             # failed, no tools
  when 2                                                                        # failed after tools ran
    failed = msg.("AssistantMessage", "", "failed", 4)
    conn.execute(<<~SQL)
      INSERT INTO tool_calls (message_id, type, provider_id, provider_call_id, function_name, function_arguments, function_result, created_at, updated_at)
      VALUES ('#{failed}', 'ToolCall::Function', 'fc_#{i}_c', NULL, 'create_transaction', '{"amount":5}', '{"id":"t1"}', now(), now())
    SQL
  else msg.("AssistantMessage", "Groceries were $120.", "complete", 4)
  end
end
puts "seeded #{chats} chats: #{conn.select_value('SELECT count(*) FROM messages')} messages, #{conn.select_value('SELECT count(*) FROM tool_calls')} tool calls"
