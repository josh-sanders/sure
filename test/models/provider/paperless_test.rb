require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s
require Rails.root.join("test/support/net_http_capture_helper").to_s

class Provider::PaperlessTest < ActiveSupport::TestCase
  include PaperlessTestHelper, NetHttpCaptureHelper

  setup do
    stub_paperless_dns
    Rails.application.config.app_mode.stubs(:managed?).returns(false)
    @client = Provider::Paperless.new(url: PAPERLESS_URL, token: PAPERLESS_TOKEN)
  end

  test "asks for API version 10 with the token" do
    stub_paperless_document(7, content: "Rent 100")

    assert_equal "Rent 100", @client.document(7).content
    assert_requested :get, "#{PAPERLESS_URL}/api/documents/7/",
      headers: { "Authorization" => "Token #{PAPERLESS_TOKEN}", "Accept" => "application/json; version=10" }
  end

  test "keeps a path in the address" do
    request = stub_request(:get, "https://home.example.test/paperless/api/documents/7/").to_return(paperless_json(paperless_document(7)))
    Provider::Paperless.new(url: "https://home.example.test/paperless/", token: "x").document(7)
    assert_requested request
  end

  test "check counts documents and spots a superuser" do
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(paperless_json(count: 12, results: []))
    stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/").to_return(paperless_json(user: { is_superuser: true }))

    assert_equal Provider::Paperless::Status.new(document_count: 12, superuser: true), @client.check
  end

  test "check works without permission to read the user's settings" do
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({})).to_return(paperless_json(count: 1, results: []))
    stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/").to_return(status: 403)

    assert_not @client.check.superuser
  end

  test "each failure has its own error, none of them carrying the token, address or response" do
    {
      302 => Provider::Paperless::LoginPage, 400 => Provider::Paperless::BadRequest,
      401 => Provider::Paperless::Unauthorized, 403 => Provider::Paperless::Forbidden,
      404 => Provider::Paperless::NotFound, 406 => Provider::Paperless::UnsupportedVersion,
      429 => Provider::Paperless::Unavailable, 502 => Provider::Paperless::Unavailable
    }.each do |status, error_class|
      stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/")
        .to_return(status:, body: "secret body", headers: { "Location" => "https://login.example.test/" })

      error = assert_raises(error_class) { @client.document(7) }
      [ PAPERLESS_TOKEN, "paperless.example.test", "secret body" ].each { assert_not_includes error.message, _1 }
    end
    assert_not_requested :get, "https://login.example.test/"
  end

  test "a web page or another server's JSON is not taken for an answer" do
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({}))
      .to_return({ status: 200, body: "<html>Sign in</html>" }, paperless_json(items: []))

    2.times { assert_raises(Provider::Paperless::LoginPage) { @client.documents } }
  end

  test "network failures are unavailable" do
    [ SocketError, Errno::ECONNREFUSED, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError, EOFError ].each do |failure|
      stub_request(:get, "#{PAPERLESS_URL}/api/documents/7/").to_raise(failure)
      assert_raises(Provider::Paperless::Unavailable, failure.name) { @client.document(7) }
    end
  end

  test "asks for many documents' checksums a few hundred at a time" do
    request = stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including("fields" => "id,versions"))
      .to_return(paperless_json(count: 1, results: [ { id: 1, versions: [ { checksum: "aa" }, { checksum: "bb" } ] } ]))

    assert_equal({ 1 => %w[aa bb] }, @client.checksums((1..201).to_a))
    assert_requested request, times: 2
  end

  test "stops a download over the limit" do
    stub_paperless_document(7, file: "x" * 100)

    assert_equal 100, @client.download(7, max_bytes: 100).bytesize
    assert_raises(Provider::Paperless::FileTooLarge) { @client.download(7, max_bytes: 99) }
  end

  test "never connects to a metadata address, nor to a private one on a managed install" do
    stub_paperless_dns("169.254.169.254")
    assert_raises(Provider::Paperless::BlockedAddress) { @client.document(7) }

    stub_paperless_dns("192.168.1.20")
    Rails.application.config.app_mode.stubs(:managed?).returns(true)
    assert_raises(Provider::Paperless::BlockedAddress) { @client.document(7) }
    assert_raises(Provider::Paperless::BlockedAddress) { Provider::Paperless.new(url: "http://paperless.example.test", token: "x").document(7) }
  end

  test "a self-hosted install may use a private address" do
    stub_paperless_dns("192.168.1.20")
    stub_paperless_document(7)
    assert_equal 7, @client.document(7).id
  end

  test "https goes through the proxy pinned to the checked address, unless NO_PROXY covers it" do
    http = with_proxy_env(https: "http://proxy.internal:8888") { connection("https://paperless.example.test/") }
    assert_equal [ "proxy.internal", 8888, "93.184.216.34" ], [ http.proxy_address, http.proxy_port, http.ipaddr ]

    http = with_proxy_env(https: "http://proxy.internal:8888", no_proxy: "paperless.example.test") { connection("https://paperless.example.test/") }
    assert_equal [ false, "93.184.216.34" ], [ http.proxy?, http.ipaddr ]
  end

  test "plain http connects directly to the checked address" do
    stub_paperless_dns("192.168.1.20")
    http = with_proxy_env(https: "http://proxy.internal:8888", http: "http://proxy.internal:8888") { connection("http://paperless.lan/") }
    assert_equal [ false, "192.168.1.20" ], [ http.proxy?, http.ipaddr ]
  end

  test "doesn't show the token when inspected" do
    assert_not_includes @client.inspect, PAPERLESS_TOKEN
  end

  test "an upload is one multipart request with the file's name and type" do
    sent = nil
    stub_request(:post, "#{PAPERLESS_URL}/api/documents/post_document/").with { sent = _1 }.to_return(status: 200, body: '"task-1"')

    assert_equal "task-1", @client.upload("a,b\n", filename: "März.csv", content_type: "text/csv")
    assert_match(%r{\Amultipart/form-data}, sent.headers["Content-Type"])
    assert_includes sent.body.b, %(name="document"; filename="März.csv"\r\nContent-Type: text/csv\r\n\r\na,b\n).b
  end

  test "an upload carries a tag only when it's given one" do
    bodies = []
    stub_request(:post, "#{PAPERLESS_URL}/api/documents/post_document/").with { bodies << _1.body.b }.to_return(status: 200, body: '"task-1"')
    [ {}, { tag_id: 5 } ].each { @client.upload("a", filename: "a.csv", content_type: "text/csv", **_1) }

    assert_not_includes bodies.first, "tags"
    assert_includes bodies.last, %(name="tags"\r\n\r\n5\r\n).b
  end

  test "finds a tag by name, or none" do
    stub_paperless_tags("SURE", 5 => "sure")
    stub_paperless_tags("other")

    assert_equal Provider::Paperless::Tag.new(id: 5, name: "sure"), @client.find_tag("SURE")
    assert_nil @client.find_tag("other")
  end

  test "creates a tag everyone can see and Paperless never adds by itself" do
    create = stub_request(:post, "#{PAPERLESS_URL}/api/tags/")
      .with(body: { name: "sure", owner: nil, matching_algorithm: 0 }, headers: { "Content-Type" => "application/json", "Authorization" => "Token #{PAPERLESS_TOKEN}" })
      .to_return(paperless_json(id: 5, name: "sure").merge(status: 201))

    assert_equal 5, @client.create_tag("sure").id
    assert_requested create
  end

  test "a tag that's gone has its own error" do
    stub_request(:get, "#{PAPERLESS_URL}/api/tags/5/").to_return(status: 404)
    assert_raises(Provider::Paperless::TagNotFound) { @client.tag(5) }
  end

  private
    def connection(url)
      options = @client.send(:guarded_request_options, url)
      options[:connection_adapter].new(URI(url), options).connection
    end
end
