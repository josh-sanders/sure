require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessDocumentsControllerTest < ActionDispatch::IntegrationTest
  include PaperlessTestHelper

  setup do
    ensure_tailwind_build
    sign_in @admin = users(:family_admin)
    @family = @admin.family
    @account = accounts(:depository)
  end

  test "searches, marking what's added and what can't be" do
    connect_paperless(@family)
    add(1)
    stub_paperless_search("rent", paperless_document(1), paperless_document(2), paperless_document(3, filename: "photo.jpg"))

    get paperless_documents_url(q: "rent")

    assert_response :success
    assert_select "dialog li", 3
    assert_select "form[method=post][action='#{paperless_documents_path}'] button", 1
    assert_select "input[name=document_id][value='2']"
  end

  test "adds a document to an account, or to the inbox" do
    connect_paperless(@family)
    [ 1, 2 ].each { stub_paperless_document(_1) }

    post paperless_documents_url, params: { document_id: 1, account_id: @account.id }
    assert_redirected_to account_url(@account, tab: "statements")
    assert_equal [ @account, @admin ], PaperlessLink.find_by!(document_id: 1).account_statement.then { [ _1.account, _1.uploader ] }

    post paperless_documents_url, params: { document_id: 2 }
    assert_redirected_to account_statement_url(PaperlessLink.find_by!(document_id: 2).account_statement)
  end

  test "says why a document wasn't added" do
    connect_paperless(@family)
    add(1)
    post paperless_documents_url, params: { document_id: 1 }
    assert_equal I18n.t("account_statements.create.duplicates", count: 1), flash[:alert]

    stub_request(:get, "#{PAPERLESS_URL}/api/documents/9/metadata/").to_return(status: 404)
    post paperless_documents_url, params: { document_id: 9 }
    assert_equal I18n.t("paperless.errors.not_found"), flash[:alert]
  end

  test "guests can't list or add, and members can't add to an account they can't change" do
    connect_paperless(@family)
    stub_paperless_document(1)

    sign_in users(:family_member)
    assert_no_difference "AccountStatement.count" do
      post paperless_documents_url, params: { document_id: 1, account_id: accounts(:other_asset).id }
    end
    assert_response :not_found

    sign_in users(:intro_user).tap { _1.update!(family: @family, role: :guest) }
    get paperless_documents_url
    assert_redirected_to accounts_url
    post paperless_documents_url, params: { document_id: 1 }
    assert_redirected_to accounts_url
    assert_not_requested :any, /paperless/
  end

  test "without a connection the dialog says so" do
    get paperless_documents_url
    assert_includes response.body, ERB::Util.h(I18n.t("paperless.errors.not_connected"))
  end

  test "the vault offers Paperless only to a connected family" do
    get account_statements_url
    assert_select "a[href^='#{paperless_documents_path}']", 0

    connect_paperless(@family)
    get account_statements_url
    assert_select "a[href^='#{paperless_documents_path}']", 1
  end

  test "opens a PDF in the browser" do
    connect_paperless(@family)
    get file_account_statement_url(add(1), disposition: "inline")
    assert_equal [ "%PDF-1.4 fake 1", "application/pdf", "nosniff" ], [ response.body, response.media_type, response.headers["X-Content-Type-Options"] ]
    assert_match(/\Ainline/, response.headers["Content-Disposition"])
  end

  test "downloads anything but a PDF, whatever was asked for" do
    connect_paperless(@family)
    stub_paperless_document(2, file: "date,amount\n2024-01-01,1\n", filename: "a.csv", content_type: "text/csv")
    get file_account_statement_url(add(2, stub: false), disposition: "inline")
    assert_match(/\Aattachment/, response.headers["Content-Disposition"])
  end

  test "a file follows its statement's account" do
    connect_paperless(@family)
    statement = add(1, account: accounts(:other_asset))
    sign_in users(:family_member)

    get file_account_statement_url(statement)
    assert_response :not_found
    assert_not_requested :get, "#{PAPERLESS_URL}/api/documents/1/"
  end

  test "a statement whose file is gone for good still leads to its page" do
    connect_paperless(@family)
    statement = add(1, account: @account)
    PaperlessConnection.find_by!(family: @family).destroy!

    get account_url(@account, tab: "statements")
    assert_select "##{ActionView::RecordIdentifier.dom_id(statement)} a[href='#{account_statement_path(statement)}']", text: statement.filename
    get account_statement_url(statement)
    assert_response :success
  end

  test "lists show a missing file without asking Paperless" do
    connect_paperless(@family)
    statement = add(1, account: @account)
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/1/").to_return(status: 404)
    get file_account_statement_url(statement)
    assert_redirected_to account_statement_url(statement)
    WebMock.reset_executed_requests!

    [ account_statements_url, account_statement_url(statement), account_url(@account, tab: "statements") ].each do |url|
      get url
      assert_includes response.body, I18n.t("account_statements.file_status.missing"), url
      assert_includes response.body, file_account_statement_path(statement), url
    end
    get account_statement_url(statement)
    assert_select "p", I18n.t("account_statements.file_status.missing_hint")
    assert_not_requested :any, /paperless/
  end

  test "deleting a statement says when its document goes too, but not when an import keeps both" do
    connect_paperless(@family).update!(delete_documents: true)
    statement = add(1)
    get account_statement_url(statement)
    assert_includes response.body, I18n.t("account_statements.show.delete_with_document_body")

    PdfImport.create!(family: @family, account_statement: statement, date_format: "%Y-%m-%d")
    get account_statement_url(statement)
    assert_not_includes response.body, I18n.t("account_statements.show.delete_with_document_body")
  end

  test "a statement waiting for Paperless says that Sure keeps trying" do
    connect_paperless(@family).update!(save_new_statements: true)
    file = uploaded_file(filename: "a.csv", content_type: "text/csv", content: "a,b\n1,2\n")
    statement = AccountStatement.create_from_upload!(family: @family, account: nil, file:, uploader: users(:family_admin))
    statement.paperless_link.wait_for_paperless!

    get account_statement_url(statement)
    assert_select "p", I18n.t("account_statements.file_status.waiting_hint")
    assert_select "form[action=?]", retry_upload_account_statement_path(statement), count: 0
  end

  test "an upload whose job was lost can be tried again, without saying it failed" do
    connect_paperless(@family).update!(save_new_statements: true)
    file = uploaded_file(filename: "a.csv", content_type: "text/csv", content: "a,b\n1,2\n")
    statement = AccountStatement.create_from_upload!(family: @family, account: nil, file:, uploader: users(:family_admin))
    statement.paperless_link.update!(updated_at: 2.hours.ago)

    get account_statement_url(statement)
    assert_select "p", I18n.t("account_statements.file_status.uploading_hint")
    assert_select "form[action=?]", retry_upload_account_statement_path(statement)
  end

  test "says why a statement was kept" do
    connect_paperless(@family).update!(delete_documents: true)
    statement = add(1)
    delete_it = stub_request(:delete, "#{PAPERLESS_URL}/api/documents/1/").to_return(status: 403)
    delete account_statement_url(statement)
    assert_match(/was kept/, flash[:alert])
    assert AccountStatement.exists?(statement.id)

    statement.paperless_link.update!(status: "pending")
    delete account_statement_url(statement)
    assert_equal I18n.t("account_statements.destroy.still_uploading"), flash[:alert]
    assert_requested delete_it, times: 1
  end

  test "a failed upload shows why, and can be tried again" do
    connect_paperless(@family).update!(save_new_statements: true)
    post account_statements_url, params: { account_statement: { files: [ uploaded_file(filename: "a.csv", content_type: "text/csv", content: "a,b\n1,2\n") ] } }
    statement = @family.account_statements.ordered.first
    get account_statement_url(statement)
    assert_includes response.body, I18n.t("account_statements.file_status.uploading")

    statement.paperless_link.fail!("rejected")
    get account_statement_url(statement)
    assert_includes response.body, ERB::Util.h(I18n.t("paperless.errors.rejected"))
    assert_enqueued_with(job: PaperlessUploadJob) { post retry_upload_account_statement_url(statement) }
    assert statement.paperless_link.reload.pending?
  end

  private
    def add(id, account: nil, stub: true)
      stub_paperless_document(id) if stub
      AccountStatement.create_from_paperless!(family: @family, account:, document_id: id, uploader: @admin)
    end
end
