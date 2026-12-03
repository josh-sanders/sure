# Spike A only: the chat on RubyLLM's persisted chat, minimal. The real model is 6a's.
class Chat < ApplicationRecord
  belongs_to :user
  has_one :family, through: :user
  has_one :viewer, class_name: "User", foreign_key: :last_viewed_chat_id, dependent: :nullify

  acts_as_chat owner: :family

  validates :title, presence: true
end
