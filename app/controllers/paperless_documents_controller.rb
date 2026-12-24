# "Add from Paperless": finds a document in the family's Paperless and adds it to the vault.
class PaperlessDocumentsController < ApplicationController
  before_action :ensure_statement_manager!
  before_action :set_account

  def index
    @query = params[:q].to_s
    @documents = PaperlessConnection::Search.new(connection, user: Current.user).documents(@query)
  rescue Provider::Paperless::Error => e
    @documents = []
    @error = e.user_message
  end

  def create
    return if @account && !require_account_permission!(@account)

    statement = AccountStatement.create_from_paperless!(
      family: Current.family, account: @account, document_id: params.require(:document_id).to_i, uploader: Current.user
    )
    redirect_to statement_destination(statement), notice: t(".success")
  rescue AccountStatement::DuplicateUploadError
    redirect_to vault_destination, alert: t("account_statements.create.duplicates", count: 1)
  rescue AccountStatement::InvalidUploadError
    redirect_to vault_destination, alert: t(".invalid_file")
  rescue ActiveRecord::RecordInvalid => e
    redirect_to vault_destination, alert: e.record.errors.full_messages.to_sentence
  rescue Provider::Paperless::Error => e
    redirect_to vault_destination, alert: e.user_message
  end

  private
    def ensure_statement_manager!
      redirect_to accounts_path, alert: t("accounts.not_authorized") unless AccountStatement.statement_manager?(Current.user)
    end

    def set_account
      @account = Current.user.accessible_accounts.find(params[:account_id]) if params[:account_id].present?
    end

    def connection = Current.family.paperless_connection || raise(Provider::Paperless::NotConnected)

    def statement_destination(statement) = @account ? vault_destination : account_statement_path(statement)

    def vault_destination = @account ? account_path(@account, tab: "statements") : account_statements_path
end
