require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessLinkTest < ActiveSupport::TestCase
  include PaperlessTestHelper, ActiveJob::TestHelper

  setup do
    @admin = users(:family_admin)
    @family = @admin.family
    @account = accounts(:depository)
    connect_paperless(@family)
  end

  test "adding a document keeps the file in Paperless and reads the details an upload gives" do
    csv = "date,description,amount\n2024-01-01,Coffee,-5.00\n2024-01-31,Deposit,100.00\n"
    stub_paperless_document(7, file: csv, filename: "Checking_2024-01.csv", content_type: "text/csv")

    statement = nil
    assert_no_enqueued_jobs(only: IndexAccountStatementJob) { statement = add(7, account: @account) }

    assert_not statement.original_file.attached?
    assert statement.linked?
    assert_equal [ Date.new(2024, 1, 1), Date.new(2024, 1, 31) ], [ statement.period_start_on, statement.period_end_on ]
    assert_equal Digest::SHA256.hexdigest(csv), statement.content_sha256
    assert_equal csv, statement.document_source.download
  end

  test "refuses a document already added, and a file already uploaded" do
    stub_paperless_document(7, file: "%PDF-1.4 same")
    first = add(7)
    assert_equal first, assert_raises(AccountStatement::DuplicateUploadError) { add(7) }.statement

    stub_paperless_document(8, file: "%PDF-1.4 same")
    assert_equal first, assert_raises(AccountStatement::DuplicateUploadError) { add(8) }.statement
  end

  test "refuses a file the vault doesn't take, or one over the limit before downloading it" do
    stub_paperless_document(7, file: "hello", filename: "note.txt", content_type: "text/plain")
    assert_raises(AccountStatement::InvalidUploadError) { add(7) }

    stub_request(:get, "#{PAPERLESS_URL}/api/documents/8/metadata/")
      .to_return(paperless_json(original_size: AccountStatement::MAX_FILE_SIZE + 1, original_filename: "big.pdf"))
    assert_raises(Provider::Paperless::FileTooLarge) { add(8) }
    assert_not_requested :get, /documents\/8\/download/
  end

  test "a statement still needs a file or a link" do
    stub_paperless_document(7)
    statement = add(7)
    assert statement.valid?

    statement.paperless_link.destroy!
    assert_not statement.reload.valid?
  end

  test "a removed document shows as missing until it's back; an outage changes nothing" do
    stub_paperless_document(7)
    link = add(7).paperless_link

    stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/").to_return(status: 503)
    assert_raises(Provider::Paperless::Unavailable) { link.download }
    assert link.reload.ready?

    stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/").to_return(status: 404)
    assert_raises(Provider::Paperless::NotFound) { link.download }
    assert_equal "missing", link.reload.file_status

    stub_paperless_document(7)
    link.download
    assert_equal "available", link.reload.file_status
  end

  test "a link can't use another family's connection" do
    stub_paperless_document(7)
    statement = add(7)
    other = connect_paperless(families(:empty))

    assert_not PaperlessLink.new(paperless_connection: other, account_statement: statement, document_id: 9).valid?
  end

  test "get_document_text reads the text Paperless has, on with from_char" do
    max = Assistant::Function::GetDocumentText::MAX_CHARS
    stub_paperless_document(7, content: "a" * max + "the end")
    function = Assistant::Function::GetDocumentText.new(@admin)
    params = { "account_statement_id" => add(7).id }

    first = function.call(params)
    assert_equal [ 1, max ], first.values_at(:next_page, :next_from_char)
    assert_equal "the end", function.call(params.merge("from_page" => 1, "from_char" => max)).dig(:pages, 0, :text)
  end

  test "get_document_text says why it can't read a document" do
    stub_paperless_document(7)
    params = { "account_statement_id" => add(7).id }
    function = Assistant::Function::GetDocumentText.new(@admin)
    assert_equal false, function.call(params)[:extractable]

    stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/").to_return(status: 503)
    assert_equal I18n.t("paperless.errors.unavailable"), function.call(params)[:note]
  end

  test "a PDF import reads the file from Paperless, or fails with the reason" do
    stub_paperless_document(7, file: "%PDF-1.4 statement")
    import = PdfImport.create_from_statement!(statement: add(7))
    assert import.pdf_uploaded?
    assert_equal "%PDF-1.4 statement", import.pdf_file_content

    stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/").to_return(status: 503)
    error = assert_raises(DocumentFile::Error) { PdfImport.find(import.id).pdf_file_content }
    assert_equal I18n.t("paperless.errors.unavailable"), error.message
  end

  test "destroying a statement or a family removes only Sure's records" do
    family = Family.create!(name: "Leaving")
    connect_paperless(family)
    [ 7, 8 ].each { stub_paperless_document(_1) }
    first, _second = [ 7, 8 ].map { AccountStatement.create_from_paperless!(family:, account: nil, document_id: _1, uploader: nil) }
    first.destroy!
    family.destroy!

    assert_equal 0, PaperlessLink.count
    assert_not PaperlessConnection.exists?(family_id: family.id)
    [ :post, :put, :patch, :delete ].each { assert_not_requested _1, /paperless/ }
  end

  private
    def add(id, account: nil) = AccountStatement.create_from_paperless!(family: @family, account:, document_id: id, uploader: @admin)
end
