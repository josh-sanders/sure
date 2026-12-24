# The family's Paperless server: a section of the Statement Vault, for family admins.
class PaperlessConnectionsController < ApplicationController
  before_action :require_admin!
  before_action :set_connection
  before_action :require_connection, only: %i[options choose_tag create_tag test]

  def update
    if @connection.connect(**connection_params.to_h.symbolize_keys.slice(:url, :token))
      redirect_to account_statements_path, notice: t(".success")
    else
      render_section status: :unprocessable_entity
    end
  end

  def options
    if @connection.change_options(options_params)
      flash.now[:notice] = t(".success")
    else
      flash.now[:alert] = @connection.errors.full_messages.to_sentence
      @connection.reload
    end
    render_section
  end

  # Looks the tag up at once, so uploads never meet one that isn't there.
  def choose_tag
    render_tag(@connection.choose_tag(tag_name), t(".success"))
  end

  def create_tag
    render_tag(@connection.choose_tag(tag_name, create: true), t(".success"))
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

    def require_connection
      return if @connection.connected?

      redirect_to account_statements_path, alert: Provider::Paperless::NotConnected.new.user_message
    end

    # Only this section changes, so the page stays where it was scrolled to.
    def render_section(status: :ok)
      section = turbo_stream.replace("paperless_connection", partial: "paperless_connections/paperless_connection", locals: { connection: @connection })
      render turbo_stream: [ section, *flash_notification_stream_items ], status:
    end

    def render_tag(saved, result)
      locals = { connection: @connection }
      locals.merge!(saved ? { result: (result if @connection.upload_tag_id) } : { typed: tag_name })
      render turbo_stream: turbo_stream.replace("paperless_upload_tag", partial: "paperless_connections/upload_tag", locals:)
    end

    def tag_name = params.require(:paperless_connection).permit(:upload_tag_name)[:upload_tag_name].to_s.strip

    def options_params
      params.require(:paperless_connection).permit(:save_new_statements, :reuse_identical_files, :delete_documents, :delete_with_family)
    end

    def connection_params
      params.require(:paperless_connection).permit(:url, :token).with_defaults(url: "", token: "")
    end
end
