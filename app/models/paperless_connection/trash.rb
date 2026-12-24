# frozen_string_literal: true

# The only code that deletes from Paperless, where a deleted document goes to the trash. The family
# must have turned deleting on, and the document must still be the statement's own file.
class PaperlessConnection::Trash
  NotAllowed = Class.new(StandardError)

  def initialize(connection)
    @connection = connection
    @client = connection.client
  end

  # A document already gone needs nothing more.
  def delete(document_id, checksum:)
    raise NotAllowed, "Deleting from Paperless is off" unless @connection.delete_documents?
    raise Provider::Paperless::DifferentFile unless @client.metadata(document_id).checksum == checksum

    @client.delete(document_id)
  rescue Provider::Paperless::NotFound
    nil
  end

  # documents: PaperlessConnection#documents_deleted_with_family. The family's records are already
  # gone, so a refusal is logged, never raised.
  def delete_all(documents)
    failed = documents.count do |document_id, checksum|
      delete(document_id, checksum:)
      false
    rescue Provider::Paperless::Error, NotAllowed
      true
    end
    return if failed.zero?

    DebugLogEntry.capture(category: "documents", level: "warn", source: self.class.name, provider_key: "paperless",
                          message: "Some Paperless documents of a deleted or reset family could not be moved to the trash",
                          metadata: { family_id: @connection.family_id, failed:, total: documents.size })
  end
end
