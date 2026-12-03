# Moves chat history into the shape RubyLLM's persisted chat replays: a role on every message,
# no pending or failed bubbles, and each tool round as an assistant message with its calls, one
# tool message per result, then the answer. The old rows can't be rebuilt, so there's no down.
class MoveChatHistoryToRubyLlm < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  BATCH = 1_000

  def up
    execute <<~SQL
      UPDATE messages SET role = CASE type WHEN 'UserMessage' THEN 'user' ELSE 'assistant' END
    SQL

    # A failed reply's message is the chat's error, unless a newer message followed it.
    execute <<~SQL
      UPDATE chats SET reply_error = CASE jsonb_typeof(error)
                                       WHEN 'object' THEN error->>'message'
                                       WHEN 'string' THEN error #>> '{}'
                                     END
      WHERE error IS NOT NULL
    SQL

    # Never written by the app; a fixture's "reasoning" row would replay as an answer.
    execute "DELETE FROM messages WHERE reasoning"

    # Blank bubbles and failed replies go, unless their tools ran: those keep their calls.
    execute <<~SQL
      DELETE FROM messages m
      WHERE m.type = 'AssistantMessage' AND m.status IN ('pending', 'failed')
        AND NOT EXISTS (SELECT 1 FROM tool_calls tc WHERE tc.message_id = m.id)
    SQL

    message_ids = select_values(<<~SQL)
      SELECT DISTINCT message_id FROM tool_calls
    SQL
    message_ids.each_slice(BATCH) { |ids| transaction { split_tool_rounds(ids) } }
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "chat history was reshaped for RubyLLM; restore a backup to go back"
  end

  private
    def split_tool_rounds(message_ids)
      ids = message_ids.map { quote(_1) }.join(", ")
      calls = select_all(<<~SQL, "tool calls").to_a.group_by { _1["message_id"] }
        SELECT tc.*, m.chat_id, m.content AS message_content, m.ai_model, m.created_at AS message_created_at
        FROM tool_calls tc JOIN messages m ON m.id = tc.message_id
        WHERE tc.message_id IN (#{ids})
        ORDER BY tc.created_at, tc.provider_call_id NULLS LAST, tc.id
      SQL

      now = Time.current
      new_messages = []
      new_calls = []
      calls.each do |message_id, rows|
        first = rows.first
        at = first["message_created_at"]
        rows.each_with_index do |row, i|
          result_id = SecureRandom.uuid
          new_messages << { id: result_id, chat_id: first["chat_id"], type: "Message", role: "tool", status: "complete",
                            content: row["function_result"], ai_model: nil, created_at: at + Rational(i + 1, 1_000_000), updated_at: now }
          new_calls << { message_type: "Message", message_id:, result_type: "Message", result_id:,
                         tool_call_id: row["provider_call_id"].presence || row["provider_id"],
                         provider_call_id: row["provider_id"], name: row["function_name"],
                         arguments: row["function_arguments"] || "{}",
                         thought_signature: thought_signature(row["extra_content"]),
                         created_at: row["created_at"], updated_at: now }
        end
        if first["message_content"].present?
          new_messages << { id: SecureRandom.uuid, chat_id: first["chat_id"], type: "Message", role: "assistant",
                            status: "complete", content: first["message_content"], ai_model: first["ai_model"],
                            created_at: at + Rational(rows.size + 1, 1_000_000), updated_at: now }
        end
      end

      update(<<~SQL, "calls keep no text")
        UPDATE messages SET content = NULL WHERE id IN (#{ids})
      SQL
      insert_rows("messages", new_messages)
      insert_rows("ruby_llm_tool_calls", new_calls)
    end

    def thought_signature(extra_content)
      return if extra_content.blank?

      JSON.parse(extra_content).dig("google", "thought_signature")
    end

    def insert_rows(table, rows)
      return if rows.empty?

      klass = Class.new(ActiveRecord::Base) { self.table_name = table; self.inheritance_column = nil }
      klass.insert_all!(rows)
    end
end
