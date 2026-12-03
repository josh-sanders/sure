class Spike::Chats::BaseController < ApplicationController
  before_action { @chat = Current.user.chats.find(params[:chat_id]) }
end
