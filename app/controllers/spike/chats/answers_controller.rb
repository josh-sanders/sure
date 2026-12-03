# Approve or deny a tool call that asks first. The job would continue the turn; the spike's test does.
class Spike::Chats::AnswersController < Spike::Chats::BaseController
  def create
    params[:decline] ? @chat.decline(params[:question_id]) : @chat.approve(params[:question_id])
    redirect_to spike_chat_path(@chat), status: :see_other
  end
end
