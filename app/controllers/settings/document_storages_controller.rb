class Settings::DocumentStoragesController < ApplicationController
  layout "settings"

  before_action :require_admin!
  before_action :set_connection

  def show
    set_breadcrumbs
  end

  def update
    if @connection.connect(**connection_params.to_h.symbolize_keys.slice(:url, :token))
      redirect_to settings_document_storage_path, notice: t(".success")
    else
      set_breadcrumbs
      render :show, status: :unprocessable_entity
    end
  end

  def test
    @connection.recheck
    redirect_to settings_document_storage_path, notice: t(".success")
  rescue Provider::Paperless::Error => e
    redirect_to settings_document_storage_path, alert: e.user_message
  end

  def destroy
    @connection.disconnect! if @connection.persisted?
    redirect_to settings_document_storage_path, notice: t(".success")
  end

  private
    def set_connection
      @connection = Current.family.paperless_connection || PaperlessConnection.new(family: Current.family)
    end

    def set_breadcrumbs
      @breadcrumbs = [ [ t("breadcrumbs.home"), root_path ], [ t("breadcrumbs.document_storage"), nil ] ]
    end

    def connection_params
      params.require(:paperless_connection).permit(:url, :token).with_defaults(url: "", token: "")
    end
end
