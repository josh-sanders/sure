module Family::PaperlessConnectable
  extend ActiveSupport::Concern

  included do
    # Collected before the dependent destroys remove the statements that name the documents, and
    # moved to Paperless's trash only after the family deletion commits.
    before_destroy { @paperless_documents = paperless_connection&.documents_deleted_with_family }
    has_one :paperless_connection, dependent: :destroy
    after_destroy_commit { trash_paperless_documents(@paperless_documents) }
  end

  def trash_paperless_documents(documents)
    PaperlessConnection::Trash.new(paperless_connection).delete_all(documents) if documents.present?
  end
end
