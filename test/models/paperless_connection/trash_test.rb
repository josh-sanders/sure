require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnection::TrashTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  setup do
    @family = Family.create!(name: "Leaving")
    @connection = connect_paperless(@family)
    @connection.update!(delete_documents: true, delete_with_family: true)
    @deletes = stub_request(:delete, %r{\A#{PAPERLESS_URL}/api/documents/\d+/\z}).to_return(status: 204)
  end

  test "removing a statement leaves its document alone while deleting is off" do
    @connection.update!(delete_documents: false)
    add(7).remove

    assert_equal 0, AccountStatement.where(family: @family).count
    assert_not_requested @deletes
  end

  test "removing a statement moves its document to the trash" do
    assert add(7).remove

    assert_requested :delete, "#{PAPERLESS_URL}/api/documents/7/"
    assert_equal 0, PaperlessLink.count
  end

  test "a refused or impossible delete keeps the statement" do
    statement = add(7)
    { 403 => Provider::Paperless::Forbidden, 503 => Provider::Paperless::Unavailable }.each do |status, error|
      stub_request(:delete, "#{PAPERLESS_URL}/api/documents/7/").to_return(status:)
      assert_raises(error) { statement.remove }
    end

    stub_paperless_document(7, file: "%PDF-1.4 replaced")
    assert_raises(Provider::Paperless::DifferentFile) { statement.remove }
    assert AccountStatement.exists?(statement.id)
    assert_requested :delete, "#{PAPERLESS_URL}/api/documents/7/", times: 2
  end

  test "a document already gone from Paperless doesn't keep the statement" do
    statement = add(7)
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/metadata/").to_return(status: 404)

    assert statement.remove
    assert_not_requested @deletes
  end

  test "a statement an import uses keeps its document" do
    statement = add(7)
    PdfImport.create!(family: @family, account_statement: statement, date_format: "%Y-%m-%d")

    assert_not statement.remove
    assert_not_requested @deletes
  end

  test "the statement goes before its document, so an import that keeps one keeps both" do
    statement = add(7)
    stub_request(:delete, "#{PAPERLESS_URL}/api/documents/7/").to_return do
      assert_not AccountStatement.exists?(statement.id)
      { status: 204 }
    end

    assert statement.remove
  end

  test "a statement loaded before its upload was sent can't be removed" do
    @connection.update!(save_new_statements: true)
    file = uploaded_file(filename: "a.csv", content_type: "text/csv", content: "a,b\n1,2\n")
    statement = AccountStatement.create_from_upload!(family: @family, account: nil, file:, uploader: nil)
    statement.paperless_link.wait_for_paperless!
    assert PaperlessLink.find(statement.paperless_link.id).claim_sending

    assert_raises(PaperlessLink::StillUploading) { statement.remove }
  end

  test "a statement whose sent upload stalled can't be removed until trying again settles it" do
    statement = add(7)
    link = statement.paperless_link
    link.update!(status: "pending", document_id: nil, task_id: "task-1", submitted_at: Time.current)
    stub_request(:get, "#{PAPERLESS_URL}/api/tasks/").with(query: hash_including({}))
      .to_return(paperless_json(count: 1, results: [ { status: "failure", related_document_ids: [] } ]))

    travel 2.hours do
      assert_raises(PaperlessLink::StillUploading) { statement.reload.remove }

      assert link.reload.can_retry?
      link.retry!
      PaperlessLink::Upload.new(link).advance
      assert link.reload.failed?
      assert statement.reload.remove
    end
  end

  test "a statement can't be removed while its file is on the way to Paperless" do
    statement = add(7)
    statement.paperless_link.update!(status: "pending")

    assert_raises(PaperlessLink::StillUploading) { statement.remove }
  end

  test "a family's documents go only with both settings on" do
    add(7)
    [ [ true, false ], [ false, true ] ].each do |delete_documents, delete_with_family|
      @connection.update_columns(delete_documents:, delete_with_family:)
      assert_empty @connection.documents_deleted_with_family
    end

    @connection.update_columns(delete_documents: true, delete_with_family: true)
    assert_equal [ 7 ], @connection.documents_deleted_with_family.map(&:first)
  end

  test "deleting a family trashes its documents" do
    [ 7, 8 ].each { add(_1) }
    @family.reload.destroy!

    [ 7, 8 ].each { assert_requested :delete, "#{PAPERLESS_URL}/api/documents/#{_1}/" }
  end

  test "resetting a family trashes its documents, keeps the connection and logs refusals" do
    [ 7, 8 ].each { add(_1) }
    stub_request(:delete, "#{PAPERLESS_URL}/api/documents/7/").to_return(status: 403)

    assert_difference "DebugLogEntry.count", 1 do
      Family::FinancialDataReset.new(family: @family, dry_run: false, confirmed: true).call
    end

    assert_equal 0, AccountStatement.where(family: @family).count
    assert_requested :delete, "#{PAPERLESS_URL}/api/documents/8/"
    assert @connection.reload.connected?
  end

  test "a reset trashes documents even when clearing Sure's own files fails" do
    add(7)
    reset = Family::FinancialDataReset.new(family: @family, dry_run: false, confirmed: true)
    reset.stubs(:purge_unattached_blobs).raises(IOError)

    assert_raises(IOError) { reset.call }
    assert_requested :delete, "#{PAPERLESS_URL}/api/documents/7/"
  end

  test "deleting turned off meanwhile leaves the documents, and doesn't stop a reset" do
    add(7)
    documents = @connection.documents_deleted_with_family
    @connection.update!(delete_documents: false)

    assert_difference("DebugLogEntry.count", 1) { @family.reload.trash_paperless_documents(documents) }
    assert_not_requested @deletes
  end

  test "a reset reads its documents in the transaction that deletes them, and locks them" do
    add(7)
    outside = ActiveRecord::Base.connection.open_transactions
    queries = []
    callback = ->(event) { queries << [ event.payload[:sql], ActiveRecord::Base.connection.open_transactions ] if event.payload[:sql].include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      Family::FinancialDataReset.new(family: @family, dry_run: false, confirmed: true).call
    end

    _, depth = queries.find { |sql, _| sql.include?("paperless_links") }
    assert_operator depth, :>, outside
  end

  test "a statement that moved to another household keeps its document" do
    statement = add(7)
    statement.update_columns(family_id: families(:empty).id)

    assert_empty @connection.documents_deleted_with_family
    assert AccountStatement.find(statement.id).remove
    assert_not_requested @deletes
  end

  private
    def add(id)
      stub_paperless_document(id)
      AccountStatement.create_from_paperless!(family: @family, account: nil, document_id: id, uploader: nil)
    end
end
