# Moves a statement's file to Paperless, then comes back until Paperless has filed it.
class PaperlessUploadJob < ApplicationJob
  queue_as :default
  # The statement was deleted meanwhile.
  discard_on ActiveRecord::RecordNotFound

  CHECK_EVERY = 15.seconds
  # While Paperless is down.
  RETRY_EVERY = 5.minutes

  def perform(link)
    PaperlessLink::Upload.new(link).advance
    return if link.destroyed? || !link.pending?

    self.class.set(wait: link.waiting? ? RETRY_EVERY : CHECK_EVERY).perform_later(link)
  end
end
