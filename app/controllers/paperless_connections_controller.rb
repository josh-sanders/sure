# The family's Paperless server: a section of the Statement Vault, for family admins.
class PaperlessConnectionsController < ApplicationController
  before_action :require_admin!
  before_action :set_connection

  def update
    if @connection.connect(**connection_params.to_h.symbolize_keys.slice(:url, :token))
      redirect_to account_statements_path, notice: t(".success")
    else
      render_section status: :unprocessable_entity
    end
  end

  def test
    @connection.recheck
    flash.now[:notice] = t(".success")
    render_section
  rescue Provider::Paperless::Error => e
    flash.now[:alert] = e.user_message
    render_section
  end

  def destroy
    @connection.disconnect! if @connection.persisted?
    redirect_to account_statements_path, notice: t(".success")
  end

  private
    def set_connection
      @connection = Current.family.paperless_connection || PaperlessConnection.new(family: Current.family)
    end

    # Only this section changes, so the page stays where it was scrolled to.
    def render_section(status: :ok)
      section = turbo_stream.replace("paperless_connection", partial: "paperless_connections/paperless_connection", locals: { connection: @connection })
      render turbo_stream: [ section, *flash_notification_stream_items ], status:
    end

    def connection_params
      params.require(:paperless_connection).permit(:url, :token).with_defaults(url: "", token: "")
    end
end
