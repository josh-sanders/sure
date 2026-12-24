require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessLink::UploadTest < ActiveSupport::TestCase
  include PaperlessTestHelper
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @connection = connect_paperless(@family)
    @connection.update!(save_new_statements: true)
    @content = "date,amount\n2024-01-01,1\n"
    stub_matching_files
  end

  test "a statement stays in Sure while saving to Paperless is off" do
    @connection.update!(save_new_statements: false)

    assert_no_enqueued_jobs(only: PaperlessUploadJob) { assert_nil upload_statement.paperless_link }
  end

  test "an upload that hasn't started is dropped when saving is turned off" do
    statement = upload_statement
    @connection.update!(save_new_statements: false)
    advance(statement)

    assert_nil statement.reload.paperless_link
    assert statement.original_file.attached?
    assert_not_requested :post, /paperless/
  end

  test "the file moves once Paperless has filed exactly the same one" do
    statement = nil
    assert_enqueued_with(job: PaperlessUploadJob) { statement = upload_statement }
    assert_equal [ "pending", false ], [ statement.paperless_link.status, statement.stored_in_paperless? ]
    post = stub_upload

    stub_task("started")
    assert_enqueued_with(job: PaperlessUploadJob) { PaperlessUploadJob.perform_now(statement.paperless_link) }
    advance(statement)
    assert statement.reload.original_file.attached?

    stub_task("success", document_ids: [ 21 ])
    stub_paperless_document(21, file: @content, filename: statement.filename, content_type: "text/csv")
    blob = statement.original_file.blob
    assert_enqueued_with(job: ActiveStorage::PurgeJob, args: [ blob ]) { advance(statement) }

    statement = AccountStatement.find(statement.id)
    assert statement.stored_in_paperless?
    assert statement.valid?
    assert_equal [ 21, "ready", nil ], statement.paperless_link.values_at(:document_id, :status, :task_id)
    assert_equal @content, statement.document_source.download
    assert_requested post, times: 1
  end

  test "an identical file already in Paperless is linked instead" do
    statement = upload_statement
    stub_matching_files(31)
    stub_paperless_document(31, file: @content, filename: "same.csv", content_type: "text/csv")
    advance(statement)

    assert_equal 31, statement.reload.paperless_link.document_id
    assert_not_requested :post, /paperless/
  end

  test "an identical file is sent anyway when reuse is off" do
    @connection.update!(reuse_identical_files: false)
    stub_matching_files(31)
    post = stub_upload
    advance(upload_statement)

    assert_requested post
  end

  test "an upload gets the family's tag" do
    @connection.update!(upload_tag_id: 5, upload_tag_name: "sure")
    stub_request(:get, "#{PAPERLESS_URL}/api/tags/5/").to_return(paperless_json(id: 5, name: "sure"))
    post = stub_upload.with { _1.body.b.include?(%(name="tags"\r\n\r\n5\r\n).b) }
    advance(upload_statement)

    assert_requested post
  end

  test "without a tag, an upload has none and Paperless isn't asked about any" do
    post = stub_upload.with { !_1.body.b.include?("tags") }
    advance(upload_statement)

    assert_requested post
    assert_not_requested :any, %r{/api/tags/}
  end

  test "a tag deleted from Paperless fails the upload before anything is sent" do
    @connection.update!(upload_tag_id: 5, upload_tag_name: "sure")
    stub_request(:get, "#{PAPERLESS_URL}/api/tags/5/").to_return(status: 404)
    statement = upload_statement
    advance(statement)

    assert_failed statement, "tag_not_found"
    assert_not_requested :post, /paperless/
  end

  test "an identical file is linked without asking about the tag" do
    @connection.update!(upload_tag_id: 5, upload_tag_name: "sure")
    stub_matching_files(31)
    stub_paperless_document(31, file: @content, filename: "same.csv", content_type: "text/csv")
    statement = upload_statement
    advance(statement)

    assert_equal 31, statement.reload.paperless_link.document_id
    assert_not_requested :any, %r{/api/tags/}
  end

  test "a document another statement already has can't be linked again" do
    stub_paperless_document(31, file: @content, filename: "same.csv", content_type: "text/csv")
    moved = AccountStatement.create_from_paperless!(family: @family, account: nil, document_id: 31, uploader: nil)
    moved.update_columns(family_id: families(:empty).id)
    stub_matching_files(31)
    statement = upload_statement
    advance(statement)

    assert_failed statement, "different_file"
  end

  test "a duplicate Paperless refuses is linked when it's the same file" do
    statement = submitted_statement
    stub_task("success", document_ids: [ 41 ])
    stub_paperless_document(41, file: @content, filename: "earlier.csv", content_type: "text/csv")
    advance(statement)

    assert_equal 41, statement.reload.paperless_link.document_id
  end

  test "every other outcome keeps Sure's file and says why" do
    stub_paperless_document(51, file: "changed on the way in", filename: "a.csv", content_type: "text/csv")
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/52/metadata/").to_return(status: 403)
    { [ "success", [ 51 ] ] => "different_file", [ "success", [ 52 ] ] => "forbidden", [ "success", [] ] => "rejected",
      [ "success", [ 51, 53 ] ] => "rejected", [ "failure", [] ] => "rejected", [ "revoked", [] ] => "rejected" }.each.with_index do |((status, ids), error), index|
      statement = submitted_statement(content: "date,amount\n2024-01-01,#{index}\n")
      stub_task(status, document_ids: ids)
      advance(statement)

      assert_failed statement, error
    end
  end

  test "two jobs for one upload send it once" do
    statement = upload_statement
    first, second = 2.times.map { PaperlessLink::Upload.new(PaperlessLink.find_by!(account_statement: statement)) }
    post = stub_upload
    [ first, second ].each(&:advance)

    assert_requested post, times: 1
    assert_equal [ "pending", "task-1" ], statement.paperless_link.reload.values_at(:status, :task_id)
  end

  test "an upload that waited over an hour counts as uploading again once it's sent" do
    statement = upload_statement
    stub_upload

    travel 61.minutes do
      assert_not statement.paperless_link.reload.uploading?
      advance(statement)
      assert statement.paperless_link.reload.uploading?
    end
  end

  test "a job that fails before sending leaves another job's upload alone" do
    statement = upload_statement
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including("checksum__iexact" => /\A\h{64}\z/)).to_return do
      assert PaperlessLink.find_by!(account_statement: statement).claim_sending
      { status: 401 }
    end
    advance(statement)

    link = statement.paperless_link.reload
    assert link.pending?
    assert link.submitted_at
  end

  test "a late job can't undo a finished upload" do
    statement = submitted_statement
    late = PaperlessLink.find_by!(account_statement: statement)
    stub_task("success", document_ids: [ 21 ])
    stub_paperless_document(21, file: @content, filename: statement.filename, content_type: "text/csv")
    advance(statement)

    assert_no_difference("DebugLogEntry.count") { late.fail!("timed_out") }
    assert_equal [ "ready", 21 ], late.reload.values_at(:status, :document_id)
  end

  test "a late job can't drop a finished upload when saving is turned off" do
    statement = upload_statement
    late = PaperlessLink.find_by!(account_statement: statement)
    stub_matching_files(31)
    stub_paperless_document(31, file: @content, filename: "same.csv", content_type: "text/csv")
    advance(statement)
    @connection.update!(save_new_statements: false)
    PaperlessLink::Upload.new(late).advance

    assert_equal [ "ready", 31 ], PaperlessLink.find_by!(account_statement: statement).values_at(:status, :document_id)
  end

  test "an upload that failed meanwhile keeps its search copy" do
    statement = submitted_statement
    stub_task("success", document_ids: [ 21 ])
    stub_paperless_document(21, file: @content, filename: statement.filename, content_type: "text/csv")
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/21/metadata/").to_return do
      PaperlessLink.find_by!(account_statement: statement).fail!("timed_out")
      paperless_json(original_checksum: Digest::SHA256.hexdigest(@content))
    end
    AccountStatement.any_instance.expects(:remove_vector_store_document).never
    advance(statement)

    assert_failed statement, "timed_out"
  end

  test "a file checked at an address that has changed since stays in Sure" do
    statement = submitted_statement
    stub_task("success", document_ids: [ 21 ])
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/21/metadata/").to_return do
      PaperlessConnection.where(id: @connection.id).update_all(url: "https://new.example.test")
      paperless_json(original_checksum: Digest::SHA256.hexdigest(@content))
    end
    advance(statement)

    assert_failed statement, "different_file"
  end

  test "an upload whose job stopped while sending is given up, not sent again" do
    statement = upload_statement
    statement.paperless_link.update!(submitted_at: 1.minute.ago)
    advance(statement)
    assert statement.paperless_link.reload.pending?

    travel(30.minutes) { advance(statement) }
    assert_failed statement, "outcome_unknown"
    assert_not_requested :post, /paperless/
  end

  test "a file is only sent again when someone asks" do
    statement = upload_statement
    post = stub_request(:post, "#{PAPERLESS_URL}/api/documents/post_document/").to_timeout
    2.times { advance(statement) }
    assert_failed statement, "outcome_unknown"
    assert_requested post, times: 1

    assert_enqueued_with(job: PaperlessUploadJob) { statement.paperless_link.reload.retry! }
    advance(statement)
    assert_requested post, times: 2
  end

  test "an upload over a reverse proxy's limit says so, and the connection still counts as working" do
    statement = upload_statement
    stub_request(:post, "#{PAPERLESS_URL}/api/documents/post_document/").to_return(status: 413, body: "<html>")
    advance(statement)

    assert_failed statement, "file_too_large"
    assert_nil @connection.reload.last_error
  end

  test "a refused token fails the upload before anything is sent" do
    statement = upload_statement
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(status: 401)
    advance(statement)

    assert_failed statement, "unauthorized"
    assert_not_requested :post, /paperless/
  end

  [ true, false ].each do |reuse|
    test "an upload starts by itself once Paperless is back, with reuse of identical files #{reuse ? "on" : "off"}" do
      @connection.update!(reuse_identical_files: reuse)
      statement = upload_statement
      post = stub_upload
      stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_timeout
      freeze_time do
        assert_enqueued_with(job: PaperlessUploadJob, at: 5.minutes.from_now) { PaperlessUploadJob.perform_now(PaperlessLink.find_by!(account_statement: statement)) }
      end

      link = statement.paperless_link.reload
      assert link.waiting?
      assert_not link.uploading?
      assert_not link.can_retry?
      assert_not_requested post

      stub_matching_files
      advance(statement)
      assert_requested post, times: 1
      assert link.reload.uploading?
      assert_equal "task-1", link.task_id
    end
  end

  test "a statement waiting for Paperless is searchable from Sure's copy, and can be deleted" do
    statement = upload_statement
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(status: 503)
    AccountStatement.any_instance.expects(:index_in_vector_store_later).once
    2.times { advance(statement) }

    statement = AccountStatement.find(statement.id)
    assert_not statement.searched_in_paperless?
    assert statement.remove
  end

  test "an outage while Paperless files a document is waited out, however long it takes" do
    statement = submitted_statement
    outage = stub_request(:get, "#{PAPERLESS_URL}/api/tasks/").with(query: hash_including({})).to_return(status: 503)
    advance(statement)
    assert statement.paperless_link.reload.uploading?

    travel 2.hours do
      advance(statement)
      assert statement.paperless_link.reload.waiting?
      assert_raises(PaperlessLink::StillUploading) { AccountStatement.find(statement.id).remove }

      remove_request_stub(outage)
      stub_task("started")
      advance(statement)
      assert statement.paperless_link.reload.uploading?
    end
  end

  test "coming back from an outage doesn't undo a failure another job recorded" do
    statement = submitted_statement
    link = statement.paperless_link.reload
    link.wait_for_paperless!
    stub_request(:get, "#{PAPERLESS_URL}/api/tasks/").with(query: hash_including({})).to_return do
      PaperlessLink.find(link.id).fail!("timed_out")
      paperless_json(count: 1, results: [ { status: "started", related_document_ids: [] } ])
    end

    PaperlessLink::Upload.new(link).advance
    assert_failed statement, "timed_out"
  end

  test "Paperless has half an hour to file a document" do
    statement = submitted_statement
    stub_task("pending")
    advance(statement)
    assert statement.paperless_link.reload.uploading?

    travel(31.minutes) { advance(statement) }
    assert_failed statement, "timed_out"
  end

  test "an upload whose job was lost can be tried again" do
    link = submitted_statement.paperless_link
    assert_no_enqueued_jobs(only: PaperlessUploadJob) { link.retry! }

    travel 61.minutes do
      assert_enqueued_with(job: PaperlessUploadJob) { link.retry! }
      assert_equal "task-1", link.reload.task_id
    end
  end

  test "an upload whose job was lost before sending no longer blocks deleting" do
    statement = upload_statement

    travel(61.minutes) { assert AccountStatement.find(statement.id).remove }
  end

  test "a statement that moved to another household is never sent to the first one's Paperless" do
    statement = upload_statement
    statement.update_columns(family_id: families(:empty).id)
    advance(statement)

    assert_nil PaperlessLink.find_by(account_statement: statement)
    assert_not_requested :any, /paperless/
  end

  test "a statement that moves household after its job loaded it isn't sent" do
    statement = upload_statement
    upload = PaperlessLink::Upload.new(PaperlessLink.find_by!(account_statement: statement))
    AccountStatement.where(id: statement.id).update_all(family_id: families(:empty).id)
    post = stub_upload
    upload.advance

    assert_not_requested post
    assert AccountStatement.find(statement.id).original_file.attached?
  end

  test "a failed upload whose statement moved household stays in Sure when tried again" do
    statement = upload_statement
    statement.paperless_link.fail!("rejected")
    statement.update_columns(family_id: families(:empty).id)
    PaperlessLink.find_by!(account_statement: statement).retry!
    advance(statement)

    assert_nil PaperlessLink.find_by(account_statement: statement)
    assert AccountStatement.find(statement.id).original_file.attached?
    assert_not_requested :any, /paperless/
  end

  test "a job whose statement is gone stops" do
    link = submitted_statement.paperless_link
    stub_task("failure")
    PaperlessLink.where(id: link.id).delete_all

    assert_no_enqueued_jobs(only: PaperlessUploadJob) { PaperlessUploadJob.perform_now(link) }
  end

  test "a kind of file Paperless doesn't take stays in Sure" do
    statement = upload_statement
    stub_request(:post, "#{PAPERLESS_URL}/api/documents/post_document/").to_return(paperless_json({ document: [ "File type text/csv not supported" ] }).merge(status: 400))
    AccountStatement.any_instance.expects(:index_in_vector_store_later)
    advance(statement)

    assert_nil statement.reload.paperless_link
    assert statement.original_file.attached?
  end

  private
    def upload_statement(content: @content)
      file = uploaded_file(filename: "statement.csv", content_type: "text/csv", content:)
      AccountStatement.create_from_upload!(family: @family, account: nil, file:, uploader: users(:family_admin))
    end

    def submitted_statement(...)
      upload_statement(...).tap do |statement|
        statement.paperless_link.update!(task_id: "task-1", submitted_at: Time.current)
      end
    end

    def advance(statement) = PaperlessLink::Upload.new(PaperlessLink.find_by!(account_statement: statement)).advance

    def assert_failed(statement, error)
      statement = AccountStatement.find(statement.id)
      assert_equal [ "failed", error ], statement.paperless_link.values_at(:status, :error)
      assert statement.original_file.attached?
      assert_not statement.stored_in_paperless?
      assert_nothing_raised { statement.original_file.download }
    end

    def stub_matching_files(*ids)
      stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including("checksum__iexact" => /\A\h{64}\z/))
        .to_return(paperless_json(count: ids.size, results: ids.map { { id: _1 } }))
    end

    def stub_upload
      stub_request(:post, "#{PAPERLESS_URL}/api/documents/post_document/")
        .with { _1.body.to_s.include?("filename=\"statement.csv\"") }
        .to_return(status: 200, body: '"task-1"', headers: { "Content-Type" => "application/json" })
    end

    def stub_task(status, document_ids: [])
      stub_request(:get, "#{PAPERLESS_URL}/api/tasks/").with(query: { task_id: "task-1" })
        .to_return(paperless_json(count: 1, results: [ { task_id: "task-1", status:, related_document_ids: document_ids } ]))
    end
end
