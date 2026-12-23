# frozen_string_literal: true

# Where a statement's file is when it isn't in Sure: a document in the family's Paperless.
class PaperlessLink < ApplicationRecord
  belongs_to :paperless_connection
  belongs_to :account_statement

  # missing: Paperless no longer shows the document to Sure. A failed connection doesn't change it.
  enum :status, { ready: "ready", missing: "missing" }, validate: true, default: "ready"

  validates :document_id, presence: true, uniqueness: { scope: :paperless_connection_id }
  validate :connection_belongs_to_family

  # Asks for the document first: a trashed document's file still downloads.
  def download
    document
    paperless_connection.with_client { _1.download(document_id, max_bytes: AccountStatement::MAX_FILE_SIZE) }
  end

  # The text Paperless read, by OCR for a scan.
  def text = document.content

  # What a list can say without asking Paperless.
  def file_status
    return "unavailable" if !paperless_connection.connected? || paperless_connection.last_error?

    missing? ? "missing" : "available"
  end

  private
    def document
      paperless_connection.with_client { _1.document(document_id) }.tap { ready! unless ready? }
    rescue Provider::Paperless::NotFound, Provider::Paperless::Forbidden
      missing! unless missing?
      raise
    end

    def connection_belongs_to_family
      return if paperless_connection.nil? || paperless_connection.family_id == account_statement&.family_id

      errors.add(:paperless_connection, :invalid)
    end
end
