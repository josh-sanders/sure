# Moves a statement's file to Paperless, then comes back until Paperless has filed it.
class PaperlessUploadJob < ApplicationJob
  queue_as :default
  # The statement was deleted meanwhile.
  discard_on ActiveRecord::RecordNotFound

  CHECK_EVERY = 15.seconds

  def perform(link)
    PaperlessLink::Upload.new(link).advance
    self.class.set(wait: CHECK_EVERY).perform_later(link) if link.pending? && !link.destroyed?
  end
end
