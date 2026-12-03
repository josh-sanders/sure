# Withdraw a message queued while the reply runs.
class Spike::Chats::QueuedMessagesController < Spike::Chats::BaseController
  def destroy
    RubyLLM::ActiveRecord::QueuedMessage.where(chat: @chat).find(params[:id]).destroy
    redirect_to spike_chat_path(@chat), status: :see_other
  end
end
