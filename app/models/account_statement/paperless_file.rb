# frozen_string_literal: true

# A Paperless document's original file, in the shape of an uploaded one, so it goes through the
# same checks (AccountStatement.prepare_upload!).
class AccountStatement::PaperlessFile < StringIO
  attr_reader :original_filename, :content_type

  def self.fetch(connection, document_id)
    connection.with_client do |client|
      metadata = client.metadata(document_id)
      raise Provider::Paperless::FileTooLarge if metadata.size > AccountStatement::MAX_FILE_SIZE

      new(client.download(document_id, max_bytes: AccountStatement::MAX_FILE_SIZE), metadata)
    end
  end

  def initialize(content, metadata)
    super(content)
    @original_filename = metadata.filename.to_s
    @content_type = metadata.content_type
  end
end
