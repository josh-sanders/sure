# frozen_string_literal: true

# Where a statement's file is when it isn't in Sure: a document in the family's Paperless.
class PaperlessLink < ApplicationRecord
  belongs_to :paperless_connection
  belongs_to :account_statement

  StillUploading = Class.new(StandardError)
  # Well past the time an upload may take, so its job must have been lost.
  STALLED_AFTER = 1.hour

  # pending: on its way from Sure, which has the file until then. failed: it stayed in Sure.
  # missing: Paperless no longer shows the document to Sure. A failed connection doesn't change it.
  enum :status, { pending: "pending", failed: "failed", ready: "ready", missing: "missing" }, validate: true, default: "ready"

  validates :document_id, presence: true, unless: -> { pending? || failed? }
  validates :document_id, uniqueness: { scope: :paperless_connection_id }, allow_nil: true
  # A statement moves with its account when someone changes household; its file stays where it is.
  validate :connection_belongs_to_family, on: :create
  # A document ID means something on one server only (PaperlessConnection#connect).
  validate :address_unchanged, if: :will_save_change_to_document_id?

  after_create_commit -> { PaperlessUploadJob.perform_later(self) }, if: :pending?

  scope :unfinished, -> { where(status: %w[pending failed]) }

  # Only the first job to send may do so, because Paperless would file the document twice. The
  # household is checked again here, because the statement may have moved since the job loaded it.
  def claim_sending
    own_statements = AccountStatement.where(family_id: paperless_connection.family_id)
    claimed = self.class.pending.where(id:, submitted_at: nil, account_statement_id: own_statements.select(:id)).update_all(submitted_at: Time.current, updated_at: Time.current, error: nil) == 1
    reload if claimed
    claimed
  end

  # Paperless is down. The upload goes on by itself once it's back; until then Sure's copy is searchable.
  def wait_for_paperless!
    already_waiting = waiting?
    return unless unless_moved_on { update!(error: "unavailable", updated_at: Time.current) }

    account_statement.index_in_vector_store_later unless already_waiting
  end

  # Paperless is back, and gets its full time again.
  def resume! = unless_moved_on { update!(error: nil, submitted_at: Time.current) }

  # reason: a key of paperless.errors.
  def fail!(reason)
    return unless unless_moved_on { update!(status: "failed", error: reason, task_id: nil, submitted_at: nil) }

    account_statement.index_in_vector_store_later
    DebugLogEntry.capture(category: "documents", level: "warn", message: "Saving a statement to Paperless failed: #{reason}",
                          source: self.class.name, provider_key: "paperless", family: account_statement.family,
                          metadata: { account_statement_id:, error: reason })
  end

  # The file stays in Sure after all.
  def drop!
    account_statement.reload.index_in_vector_store_later if unless_moved_on { destroy! }
  end

  def waiting? = pending? && error?

  # A file that was sent may be in Paperless already, even if Sure lost track of it, so its statement
  # must stay: without it, nothing tells who may see the document. Trying again settles it.
  def uploading? = pending? && (submitted_at? || (!waiting? && !stalled?))

  def can_retry? = failed? || stalled?

  def retry!
    with_lock do
      next unless can_retry?

      update!(status: "pending", error: nil, updated_at: Time.current)
      PaperlessUploadJob.perform_later(self)
    end
  end

  def error_message = error && I18n.t("paperless.errors.#{error}")

  # Asks for the document first: a trashed document's file still downloads.
  def download
    read do |client|
      client.document(document_id)
      client.download(document_id, max_bytes: AccountStatement::MAX_FILE_SIZE)
    end
  end

  # The text Paperless read, by OCR for a scan.
  def text = read { _1.document(document_id).content }

  # What a list can say without asking Paperless.
  def file_status
    return "unavailable" if !paperless_connection.connected? || paperless_connection.last_error?

    missing? ? "missing" : "available"
  end

  private
    # False when another job finished the upload meanwhile, or started sending it.
    def unless_moved_on
      known_submission = submitted_at_in_database
      reload.with_lock { pending? && submitted_at == known_submission && yield }
    end

    def stalled? = pending? && updated_at < STALLED_AFTER.ago

    def read(&)
      paperless_connection.with_client(&).tap { ready! unless ready? }
    rescue Provider::Paperless::NotFound, Provider::Paperless::Forbidden
      missing! unless missing?
      raise
    end

    def address_unchanged
      current_url = PaperlessConnection.lock("FOR SHARE").where(id: paperless_connection_id).pick(:url)
      errors.add(:paperless_connection, :invalid) unless current_url == paperless_connection&.url
    end

    def connection_belongs_to_family
      return if paperless_connection.nil? || paperless_connection.family_id == account_statement&.family_id

      errors.add(:paperless_connection, :invalid)
    end
end
