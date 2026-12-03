# Spike A: what the data migration left. `bin/rails runner test/spike/verify_moved_chats.rb`
c = ActiveRecord::Base.connection
q = ->(sql) { c.select_value(sql) }
puts "messages by role: #{c.select_rows('SELECT role, count(*) FROM messages GROUP BY role ORDER BY role').to_h}"
puts "tool calls: #{q.('SELECT count(*) FROM ruby_llm_tool_calls')}, without result: #{q.('SELECT count(*) FROM ruby_llm_tool_calls WHERE result_id IS NULL')}"
puts "signatures kept: #{q.("SELECT count(*) FROM ruby_llm_tool_calls WHERE thought_signature IS NOT NULL")}"
puts "chats with reply_error: #{q.('SELECT count(*) FROM chats WHERE reply_error IS NOT NULL')}"
puts "assistant rows with null content and no calls (must be 0): #{q.(<<~SQL)}"
  SELECT count(*) FROM messages m WHERE role = 'assistant' AND content IS NULL
  AND NOT EXISTS (SELECT 1 FROM ruby_llm_tool_calls t WHERE t.message_id = m.id)
SQL
chat = c.select_value("SELECT chat_id FROM messages WHERE role = 'tool' ORDER BY created_at LIMIT 1")
puts "\nfirst migrated chat, in order:"
c.select_rows("SELECT role, left(coalesce(content, '∅'), 60), created_at FROM messages WHERE chat_id = '#{chat}' ORDER BY created_at, id").each { puts "  #{_1.inspect}" }
