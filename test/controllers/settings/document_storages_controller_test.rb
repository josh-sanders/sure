require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class Settings::DocumentStoragesControllerTest < ActionDispatch::IntegrationTest
  include PaperlessTestHelper

  setup do
    ensure_tailwind_build
    sign_in @admin = users(:family_admin)
    @family = @admin.family
    stub_paperless_dns
  end

  test "only a family admin gets in" do
    sign_in users(:family_member)

    get settings_document_storage_url
    assert_redirected_to accounts_url
    patch settings_document_storage_url, params: { paperless_connection: { url: PAPERLESS_URL, token: "x" } }
    assert_nil @family.reload.paperless_connection
  end

  test "connects, and never shows the token again" do
    stub_check
    get settings_document_storage_url
    assert_response :success

    patch settings_document_storage_url, params: { paperless_connection: { url: PAPERLESS_URL, token: PAPERLESS_TOKEN } }
    assert_redirected_to settings_document_storage_url
    follow_redirect!

    assert_includes response.body, "Sure can see 3 documents"
    assert_not_includes response.body, PAPERLESS_TOKEN
  end

  test "shows why Paperless refused, without saving or repeating the token" do
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(status: 302, headers: { "Location" => "/login" })

    patch settings_document_storage_url, params: { paperless_connection: { url: PAPERLESS_URL, token: "secret-attempt" } }

    assert_response :unprocessable_entity
    assert_includes response.body, "no login page blocks API requests"
    assert_not_includes response.body, "secret-attempt"
    assert_nil @family.reload.paperless_connection
  end

  test "warns about a superuser's token" do
    connect_paperless(@family).update!(superuser: true)
    get settings_document_storage_url
    assert_includes response.body, "belongs to a Paperless superuser"
  end

  test "a failed test shows why, there and on the page" do
    connect_paperless(@family)
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(status: 503)
    post test_settings_document_storage_url
    assert_equal I18n.t("paperless.errors.unavailable"), flash[:alert]
    get settings_document_storage_url
    assert_select "[class*=destructive]", text: /couldn.t be reached/
  end

  test "testing counts the documents again" do
    connection = connect_paperless(@family)
    stub_check

    post test_settings_document_storage_url
    assert_equal 3, connection.reload.document_count
  end

  test "disconnecting forgets the token" do
    connection = connect_paperless(@family)

    delete settings_document_storage_url
    assert_nil connection.reload.token
    get settings_document_storage_url
    assert_response :success
  end

  private
    def stub_check
      stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(paperless_json(count: 3, results: []))
      stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/").to_return(paperless_json(user: { is_superuser: false }))
    end
end
