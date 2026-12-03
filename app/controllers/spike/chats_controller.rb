# Spike E only: PR 6's chat page, prototyped.
class Spike::ChatsController < ApplicationController
  layout "blank"

  def show
    @chat = Current.user.chats.find(params[:id])
  end
end
