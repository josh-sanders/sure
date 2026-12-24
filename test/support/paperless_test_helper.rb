# A family connected to a fake Paperless server. Every request is a WebMock stub.
module PaperlessTestHelper
  PAPERLESS_URL = "https://paperless.example.test"
  PAPERLESS_TOKEN = "paperless-test-token"

  def stub_paperless_dns(*addresses)
    Provider::Paperless.any_instance.stubs(:resolve_addresses).returns(addresses.presence || [ "93.184.216.34" ])
  end

  def connect_paperless(family)
    stub_paperless_dns
    family.create_paperless_connection!(url: PAPERLESS_URL, token: PAPERLESS_TOKEN, verified_at: Time.current)
  end

  def paperless_json(body = nil, **fields)
    { status: 200, body: (body || fields).to_json, headers: { "Content-Type" => "application/json" } }
  end

  def paperless_document(id, content: "", filename: "statement-#{id}.pdf", title: "Statement #{id}")
    { id:, title:, created: "2026-01-31", original_file_name: filename, content: }
  end

  # Registers the document, its details and its original file.
  def stub_paperless_document(id, file: "%PDF-1.4 fake #{id}", content: "", filename: "statement-#{id}.pdf",
                              content_type: "application/pdf", checksum: Digest::SHA256.hexdigest(file))
    base = "#{PAPERLESS_URL}/api/documents/#{id}"
    stub_request(:get, "#{base}/").to_return(paperless_json(paperless_document(id, content:, filename:)))
    stub_request(:get, "#{base}/metadata/").to_return(paperless_json(
      original_checksum: checksum, original_size: file.bytesize, original_mime_type: content_type, original_filename: filename
    ))
    stub_request(:get, "#{base}/download/").with(query: { original: "true" }).to_return(status: 200, body: file)
  end

  # Answers which files a server's documents hold, for checking a new address.
  def stub_paperless_checksums(url, files)
    documents = files.map { |id, file| { id:, versions: [ { checksum: Digest::SHA256.hexdigest(file) } ] } }
    stub_request(:get, "#{url}/api/documents/").with(query: hash_including("fields" => "id,versions"))
      .to_return(paperless_json(count: documents.size, results: documents))
  end

  # Answers a look-up of this name with the tags given as { id => name }.
  def stub_paperless_tags(name, tags = {}, url = PAPERLESS_URL)
    stub_request(:get, "#{url}/api/tags/").with(query: { name__iexact: name, page_size: 1 })
      .to_return(paperless_json(count: tags.size, results: tags.map { |id, tag| { id:, name: tag } }))
  end

  # Answers searches, keyed on the exact query, with a list of documents.
  def stub_paperless_search(query, *documents)
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including("query" => query))
      .to_return(paperless_json(count: documents.size, results: documents))
  end
end
