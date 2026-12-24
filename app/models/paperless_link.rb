# frozen_string_literal: true

# Where a statement's file is when it isn't in Sure: a document in the family's Paperless.
class PaperlessLink < ApplicationRecord
  belongs_to :paperless_connection
  belongs_to :account_statement

  # missing: Paperless no longer shows the document to Sure. A failed connection doesn't change it.
  enum :status, { ready: "ready", missing: "missing" }, validate: true, default: "ready"

  validates :document_id, presence: true, uniqueness: { scope: :paperless_connection_id }
  # A statement moves with its account when someone changes household; its file stays where it is.
  validate :connection_belongs_to_family, on: :create
  # A document ID means something on one server only (PaperlessConnection#connect).
  validate :address_unchanged, if: :will_save_change_to_document_id?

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
