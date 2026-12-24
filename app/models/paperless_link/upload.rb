# frozen_string_literal: true

# Moves a statement's file from Sure to Paperless, one step at a time (PaperlessUploadJob). Sure's
# copy goes only once Paperless has exactly the same file, so every failure leaves it in place.
class PaperlessLink::Upload
  GIVE_UP_AFTER = 30.minutes
  # Long enough for anything already reading Sure's copy to finish.
  KEEP_FILE_FOR = 1.hour

  def initialize(link)
    @link = link
    @statement = link.account_statement
    @connection = link.paperless_connection
  end

  def advance
    return unless @link.pending?

    if @link.task_id
      check_task
    elsif @link.submitted_at
      # Another job is sending it, or stopped while it was. Sending again could store the file twice.
      @link.fail!("outcome_unknown") if overdue?
    else
      submit
    end
  end

  private
    def submit
      return @link.drop! unless @connection.save_new_statements? && same_family?

      # Asks even when the answer isn't used: an outage then shows before anything is sent.
      existing = @connection.with_client { _1.document_id_for(@statement.content_sha256) }
      return file_as(existing) if existing && @connection.reuse_identical_files?

      # Checked first, because Paperless refuses a deleted tag with the same answer as a kind of file it doesn't take.
      @connection.with_client { _1.tag(@connection.upload_tag_id) } if @connection.upload_tag_id
      send_file
    rescue Provider::Paperless::Unavailable
      @link.wait_for_paperless!
    rescue Provider::Paperless::Error => e
      @link.fail!(e.class.key)
    end

    def send_file
      content = @statement.original_file.download
      return unless @link.claim_sending

      task_id = @connection.with_client do |client|
        client.upload(content, filename: @statement.filename, content_type: @statement.content_type, tag_id: @connection.upload_tag_id)
      end
      @link.update!(task_id:)
    rescue Provider::Paperless::BadRequest
      # Paperless doesn't take this kind of file: some installs read no spreadsheets.
      @link.drop!
    rescue Provider::Paperless::Unavailable
      @link.fail!("outcome_unknown")
    end

    def check_task
      task = @connection.with_client { _1.task(@link.task_id) }
      return finish(task) if task&.finished?

      if @link.waiting?
        # Back from an outage: Paperless gets its full time again.
        @link.update!(error: nil, submitted_at: Time.current)
      elsif overdue?
        @link.fail!("timed_out")
      end
    rescue Provider::Paperless::Unavailable
      @link.wait_for_paperless! if overdue?
    rescue Provider::Paperless::Error => e
      # Someone may be fixing the connection; Paperless's own refusal won't change.
      @link.fail!(e.class.key) if overdue? || !Provider::Paperless::CONNECTION_ERRORS.include?(e.class)
    end

    def finish(task)
      return @link.fail!("rejected") unless task.document_ids.one?

      file_as(task.document_ids.first)
    end

    # Splitting, stamping or a workflow can change the file on the way in.
    def file_as(document_id)
      return @link.fail!("different_file") unless @connection.holds?(document_id, @statement)

      @link.with_lock do
        return unless @link.pending?

        blob = @statement.original_file.blob
        # The connection the file was checked with: locking the link reloaded its own.
        @link.update!(paperless_connection: @connection, status: "ready", document_id:, task_id: nil, submitted_at: nil, error: nil)
        @statement.original_file.detach
        ActiveStorage::PurgeJob.set(wait: KEEP_FILE_FOR).perform_later(blob)
      end
      @statement.remove_vector_store_document
    rescue ActiveRecord::RecordInvalid
      # Another statement has this document, such as one that moved to another household, or the
      # connection's address changed since.
      @link.fail!("different_file")
    end

    # A statement moves with its account when someone changes household.
    def same_family? = @statement.family_id == @connection.family_id

    def overdue? = @link.submitted_at < GIVE_UP_AFTER.ago
end
