# Stop: DELETE the running response.
class Spike::Chats::ResponsesController < Spike::Chats::BaseController
  def destroy
    @chat.cancel
    redirect_to spike_chat_path(@chat), status: :see_other
  end
end
