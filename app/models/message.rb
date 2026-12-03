# Spike A only: one message model with RubyLLM's role, no STI.
class Message < ApplicationRecord
  acts_as_message

  scope :visible, -> { where(role: %w[user assistant]).where.not(content: [ nil, "" ]) }
end
