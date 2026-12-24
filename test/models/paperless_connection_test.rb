require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnectionTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  setup do
    @family = families(:dylan_family)
    stub_paperless_dns
  end

  test "connects once Paperless accepts the token, dropping a pasted API path" do
    stub_check
    connection = @family.build_paperless_connection

    assert connection.connect(url: " #{PAPERLESS_URL}/api/ ", token: " #{PAPERLESS_TOKEN} ")
    assert_equal [ PAPERLESS_URL, PAPERLESS_TOKEN, 3 ], connection.reload.values_at(:url, :token, :document_count)
  end

  test "saves nothing when Paperless refuses the token" do
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(status: 401)
    connection = @family.build_paperless_connection

    assert_not connection.connect(url: PAPERLESS_URL, token: "wrong")
    assert_not connection.persisted?
    assert_includes connection.errors.full_messages, I18n.t("paperless.errors.unauthorized")
  end

  test "a new address needs the token again, and never receives the old one" do
    connection = connect_paperless(@family)

    assert_not connection.connect(url: "https://other.example.test", token: "")
    assert connection.errors.added?(:token, :blank)
    assert_equal PAPERLESS_TOKEN, connection.reload.token
    assert_not_requested :any, /other\.example\.test/
  end

  test "keeps the token when only it is left blank" do
    stub_check
    connection = connect_paperless(@family)

    assert connection.connect(url: PAPERLESS_URL, token: "")
    assert_equal PAPERLESS_TOKEN, connection.reload.token
  end

  test "refuses a different server once statements are linked" do
    connection = connect_paperless(@family)
    files = { 7 => "%PDF-1.4 first", 8 => "%PDF-1.4 second" }
    link_documents(files)
    stub_check("https://other.example.test")

    [ {}, files.merge(7 => "%PDF-1.4 someone else's") ].each do |other_files|
      stub_paperless_checksums("https://other.example.test", other_files)
      assert_not connection.connect(url: "https://other.example.test", token: "new")
      assert connection.errors.added?(:url, :different_server)
      assert_equal PAPERLESS_URL, connection.reload.url
    end
  end

  test "accepts a new address for the same server, whatever was deleted there since" do
    connection = connect_paperless(@family)
    files = { 7 => "%PDF-1.4 first", 8 => "%PDF-1.4 second" }
    link_documents(files)
    stub_check("https://new.example.test")
    stub_paperless_checksums("https://new.example.test", files.except(7))

    assert connection.connect(url: "https://new.example.test", token: "new")
  end

  test "a new address looks the tag for uploads up by its name, because its ID may be another tag there" do
    connection = connect_paperless(@family)
    connection.update!(upload_tag_id: 5, upload_tag_name: "sure")
    link_documents(7 => "%PDF-1.4 first")
    stub_check("https://new.example.test")
    stub_paperless_checksums("https://new.example.test", 7 => "%PDF-1.4 first")
    stub_paperless_tags("sure", { 9 => "Sure" }, "https://new.example.test")

    assert connection.connect(url: "https://new.example.test", token: "new")
    assert_equal [ 9, "Sure" ], connection.reload.values_at(:upload_tag_id, :upload_tag_name)
  end

  test "a new address without the tag for uploads, or that won't show it, clears it" do
    connection = connect_paperless(@family)
    lookup = stub_paperless_tags("sure", {}, "https://new.example.test")
    stub_check("https://new.example.test")

    [ -> { lookup }, -> { lookup.to_return(status: 403) } ].each do |answer|
      answer.call
      connection.update!(url: PAPERLESS_URL, upload_tag_id: 5, upload_tag_name: "sure")
      assert connection.connect(url: "https://new.example.test", token: "new")
      assert_equal [ nil, nil ], connection.reload.values_at(:upload_tag_id, :upload_tag_name)
    end
  end

  test "locks the connection before asking a new address about the linked documents" do
    connection = connect_paperless(@family)
    link_documents(7 => "%PDF-1.4 first")
    stub_check("https://new.example.test")
    locked = false
    stub_request(:get, "https://new.example.test/api/documents/").with(query: hash_including("fields" => "id,versions")).to_return do
      assert locked
      paperless_json(count: 1, results: [ { id: 7, versions: [ { checksum: Digest::SHA256.hexdigest("%PDF-1.4 first") } ] } ])
    end

    note_lock = ->(event) { locked ||= event.payload[:sql].match?(/paperless_connections.*FOR NO KEY UPDATE/m) }
    ActiveSupport::Notifications.subscribed(note_lock, "sql.active_record") do
      assert connection.connect(url: "https://new.example.test", token: "new")
    end
  end

  test "an unfinished upload doesn't stand in the way of a new address" do
    connection = connect_paperless(@family)
    connection.update!(save_new_statements: true)
    file = uploaded_file(filename: "a.csv", content_type: "text/csv", content: "a,b\n1,2\n")
    AccountStatement.create_from_upload!(family: @family, account: nil, file:, uploader: users(:family_admin))
    stub_check("https://new.example.test")

    assert connection.connect(url: "https://new.example.test", token: "new")
  end

  test "rejects an address that isn't a plain web address" do
    [ "ftp://paperless.example.test", "https://user:pass@paperless.example.test", "not a url" ].each do |url|
      connection = @family.build_paperless_connection
      assert_not connection.connect(url:, token: "x"), url
      assert connection.errors.added?(:url, :invalid), url
    end
  end

  test "records an outage once, and clears it when Paperless answers again" do
    connection = connect_paperless(@family)
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/").to_return(status: 503)

    assert_difference "DebugLogEntry.count", 1 do
      2.times { assert_raises(Provider::Paperless::Unavailable) { connection.with_client { _1.document(7) } } }
    end
    assert_equal "unavailable", connection.reload.last_error
    assert_not_includes DebugLogEntry.order(:created_at).last.to_json, PAPERLESS_TOKEN

    stub_paperless_document(7)
    connection.with_client { _1.document(7) }
    assert_nil connection.reload.last_error
  end

  test "disconnecting keeps the links and stops every call" do
    connection = connect_paperless(@family)
    stub_paperless_document(7)
    statement = AccountStatement.create_from_paperless!(family: @family, account: nil, document_id: 7, uploader: nil)

    connection.disconnect!

    assert_equal "unavailable", statement.reload.paperless_link.file_status
    assert_raises(Provider::Paperless::NotConnected) { statement.paperless_link.download }
  end

  private
    def link_documents(files)
      files.each do |document_id, file|
        stub_paperless_document(document_id, file:)
        AccountStatement.create_from_paperless!(family: @family, account: nil, document_id:, uploader: nil)
      end
    end

    def stub_check(url = PAPERLESS_URL)
      stub_request(:get, "#{url}/api/documents/").with(query: hash_including({})).to_return(paperless_json(count: 3, results: []))
      stub_request(:get, "#{url}/api/ui_settings/").to_return(paperless_json(user: { is_superuser: false }))
    end
end
