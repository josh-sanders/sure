require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnectionsControllerTest < ActionDispatch::IntegrationTest
  include PaperlessTestHelper

  setup do
    ensure_tailwind_build
    sign_in @admin = users(:family_admin)
    @family = @admin.family
    stub_paperless_dns
  end

  test "only a family admin sees the connection in the vault, or changes it" do
    get account_statements_url
    assert_select "#paperless_connection"
    sign_in users(:family_member)

    get account_statements_url
    assert_response :success
    assert_select "#paperless_connection", count: 0
    patch paperless_connection_url, params: { paperless_connection: { url: PAPERLESS_URL, token: "x" } }
    assert_nil @family.reload.paperless_connection
  end

  test "connects, and never shows the token again" do
    stub_check
    get account_statements_url
    assert_response :success

    patch paperless_connection_url, params: { paperless_connection: { url: PAPERLESS_URL, token: PAPERLESS_TOKEN } }
    assert_redirected_to account_statements_url
    follow_redirect!

    assert_includes response.body, "Sure can see 3 documents"
    assert_not_includes response.body, PAPERLESS_TOKEN
  end

  test "shows why Paperless refused, without saving or repeating the token" do
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(status: 302, headers: { "Location" => "/login" })

    patch paperless_connection_url, params: { paperless_connection: { url: PAPERLESS_URL, token: "secret-attempt" } }

    assert_response :unprocessable_entity
    assert_includes response.body, "no login page blocks API requests"
    assert_not_includes response.body, "secret-attempt"
    assert_nil @family.reload.paperless_connection
  end

  test "warns about a superuser's token" do
    connect_paperless(@family).update!(superuser: true)
    get account_statements_url
    assert_includes response.body, "belongs to a Paperless superuser"
  end

  test "a failed test shows why, at once and on the page" do
    connect_paperless(@family)
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(status: 503)
    post test_paperless_connection_url
    assert_select "turbo-stream[target=notification-tray]", text: /couldn.t be reached/
    get account_statements_url
    assert_select "[class*=destructive]", text: /couldn.t be reached/
  end

  test "testing counts the documents again" do
    connection = connect_paperless(@family)
    stub_check

    post test_paperless_connection_url
    assert_equal 3, connection.reload.document_count
  end

  test "disconnecting forgets the token" do
    connection = connect_paperless(@family)

    delete paperless_connection_url
    assert_nil connection.reload.token
    get account_statements_url
    assert_response :success
  end

  test "turns saving and deleting on only with the permissions they need" do
    connection = connect_paperless(@family)
    stub_permissions("view_document", "add_document")

    patch options_paperless_connection_url, params: { paperless_connection: { save_new_statements: "1" } }
    assert_includes response.body, "View tasks"
    assert_not_includes response.body, "Add documents"
    assert_not connection.reload.save_new_statements?

    stub_permissions("add_document", "view_paperlesstask", "delete_document")
    patch options_paperless_connection_url,
      params: { paperless_connection: { save_new_statements: "1", delete_documents: "1", delete_with_family: "1" } }
    assert connection.reload.then { _1.save_new_statements? && _1.delete_documents? && _1.delete_with_family? }

    get settings_profile_url
    assert_response :success
    patch options_paperless_connection_url, params: { paperless_connection: { delete_documents: "0", delete_with_family: "1" } }
    assert_not connection.reload.delete_with_family?
  end

  test "names the permission that reading permissions needs" do
    connect_paperless(@family)
    stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/").to_return(status: 403)

    patch options_paperless_connection_url, params: { paperless_connection: { delete_documents: "1" } }
    assert_includes response.body, "View UI settings"
  end

  test "turning options off needs no answer from Paperless, and members can't change them" do
    connection = connect_paperless(@family)
    connection.update!(delete_documents: true)
    patch options_paperless_connection_url, params: { paperless_connection: { delete_documents: "0" } }
    assert_not connection.reload.delete_documents?

    sign_in users(:family_member)
    patch options_paperless_connection_url, params: { paperless_connection: { reuse_identical_files: "0" } }
    assert connection.reload.reuse_identical_files?
  end

  test "a tag Paperless has is saved as Paperless spells it" do
    connection = connect_paperless(@family)
    stub_paperless_tags("SURE", 5 => "sure")
    patch tag_paperless_connection_url, params: tag_params(" SURE ")

    assert_equal [ 5, "sure" ], connection.reload.values_at(:upload_tag_id, :upload_tag_name)
    assert_select "[role=status]", text: /Found in Paperless/
    assert_select "input[value=sure]"
  end

  test "a tag Paperless doesn't have can be created, and isn't saved before that" do
    connection = connect_paperless(@family)
    connection.update!(upload_tag_id: 5, upload_tag_name: "sure")
    stub_paperless_tags("bank")
    patch tag_paperless_connection_url, params: tag_params("bank")

    assert_equal "sure", connection.reload.upload_tag_name
    assert_select "[role=status]", text: /can.t find this tag/
    assert_select "form input[type=hidden][name='paperless_connection[upload_tag_name]'][value=bank]"

    stub_request(:post, "#{PAPERLESS_URL}/api/tags/").to_return(paperless_json(id: 6, name: "bank").merge(status: 201))
    post tag_paperless_connection_url, params: tag_params("bank")
    assert_equal [ 6, "bank" ], connection.reload.values_at(:upload_tag_id, :upload_tag_name)
    assert_select "[role=status]", text: /Created in Paperless/
  end

  test "creating a tag that has appeared since uses it" do
    connection = connect_paperless(@family)
    stub_paperless_tags("sure", 5 => "sure")
    post tag_paperless_connection_url, params: tag_params("sure")

    assert_equal 5, connection.reload.upload_tag_id
    assert_not_requested :post, "#{PAPERLESS_URL}/api/tags/"
  end

  test "a blank tag means none, without asking Paperless" do
    connection = connect_paperless(@family)
    connection.update!(upload_tag_id: 5, upload_tag_name: "sure")
    patch tag_paperless_connection_url, params: tag_params("")

    assert_equal [ nil, nil ], connection.reload.values_at(:upload_tag_id, :upload_tag_name)
    assert_select "[role=status]", text: "Uploads aren't tagged."
    assert_not_requested :any, /paperless/
  end

  test "a refused or failed look-up says why, keeps the earlier tag and offers no button" do
    connection = connect_paperless(@family)
    connection.update!(upload_tag_id: 5, upload_tag_name: "sure")
    { 403 => "View tags", 503 => "reached" }.each do |status, reason|
      stub_request(:get, "#{PAPERLESS_URL}/api/tags/").with(query: hash_including({})).to_return(status:)
      patch tag_paperless_connection_url, params: tag_params("bank")
      assert_select "[role=status]", text: /#{reason}/
      assert_select "button", count: 0
    end
    assert_equal "sure", connection.reload.upload_tag_name
  end

  test "names the permission that creating a tag needs" do
    connect_paperless(@family)
    stub_paperless_tags("sure")
    stub_request(:post, "#{PAPERLESS_URL}/api/tags/").to_return(status: 403)
    post tag_paperless_connection_url, params: tag_params("sure")

    assert_select "[role=status]", text: /Add tags/
  end

  test "members can't choose or create a tag" do
    connect_paperless(@family)
    sign_in users(:family_member)
    patch tag_paperless_connection_url, params: tag_params("sure")
    post tag_paperless_connection_url, params: tag_params("sure")

    assert_not_requested :any, /paperless/
  end

  private
    def tag_params(name) = { paperless_connection: { upload_tag_name: name } }

    def stub_permissions(*permissions)
      stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/").to_return(paperless_json(user: {}, permissions:))
    end

    def stub_check
      stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(paperless_json(count: 3, results: []))
      stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/").to_return(paperless_json(user: { is_superuser: false }))
    end
end
