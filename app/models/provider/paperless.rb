# frozen_string_literal: true

# A family's own Paperless-ngx server, over its REST API. Built for and tested on API version 10
# (Paperless-ngx 3.0 and later), which every request asks for.
#
# Error messages never carry the address, the token or the server's response.
class Provider::Paperless
  include GuardedHttparty
  extend SslConfigurable

  API_VERSION = 10
  OPEN_TIMEOUT = 5
  TIMEOUT = 15
  DOWNLOAD_TIMEOUT = 60
  # Keeps the list of IDs well within the length a web server takes in an address.
  CHECKSUMS_PER_REQUEST = 200

  headers "User-Agent" => "Sure Finance Paperless Client"
  default_options.merge!({ timeout: TIMEOUT, open_timeout: OPEN_TIMEOUT, format: :plain }.merge(httparty_ssl_options))

  class Error < StandardError
    # The translation key, also what PaperlessConnection#last_error stores.
    def self.key = name.demodulize.underscore

    def initialize(message = I18n.t("paperless.errors.#{self.class.key}", locale: :en)) = super

    def user_message = I18n.t("paperless.errors.#{self.class.key}")
  end

  BadRequest = Class.new(Error)
  BlockedAddress = Class.new(Error)
  # The document isn't, or is no longer, the statement's file.
  DifferentFile = Class.new(Error)
  FileTooLarge = Class.new(Error)
  Forbidden = Class.new(Error)
  # A redirect, or a page where JSON was expected: usually a login page in front of Paperless.
  LoginPage = Class.new(Error)
  NotConnected = Class.new(Error)
  NotFound = Class.new(Error)
  TagNotFound = Class.new(Error)
  Unauthorized = Class.new(Error)
  Unavailable = Class.new(Error)
  UnsupportedVersion = Class.new(Error)

  # The connection itself doesn't work, whatever was asked for.
  CONNECTION_ERRORS = [ BlockedAddress, LoginPage, Unauthorized, Unavailable, UnsupportedVersion ].freeze

  NETWORK_ERRORS = [ SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError,
                     Net::ProtocolError, Net::HTTPBadResponse, Zlib::Error ].freeze

  Status = Data.define(:document_count, :superuser)
  Task = Data.define(:status, :document_ids) do
    def finished? = status.in?(%w[success failure revoked])
  end
  Tag = Data.define(:id, :name)
  Document = Data.define(:id, :title, :created_on, :filename, :content)
  Metadata = Data.define(:checksum, :size, :content_type, :filename)

  # In the shape of an uploaded file, so AccountStatement.prepare_upload! can check it, and with a
  # path, so HTTParty sends it as a file part.
  class NamedFile < StringIO
    attr_reader :original_filename, :content_type
    alias path original_filename

    def initialize(content, filename:, content_type:)
      super(content)
      @original_filename = filename
      @content_type = content_type
    end
  end

  def initialize(url:, token:)
    @url = url.to_s.chomp("/")
    @token = token
  end

  def inspect = "#<#{self.class.name}>"

  def check
    Status.new(document_count: list(page_size: 1, fields: "id").fetch("count"), superuser: superuser?)
  end

  # The documents matching a query, best first, or without one the latest added.
  def documents(query: nil, limit: 25, with_text: false)
    params = { page_size: limit, truncate_content: !with_text }
    query.present? ? params[:query] = query : params[:ordering] = "-added"

    list(**params).fetch("results").map { document_from(_1) }
  end

  def document(id) = document_from(get_json("/api/documents/#{Integer(id)}/"))

  def metadata(id)
    data = get_json("/api/documents/#{Integer(id)}/metadata/")
    Metadata.new(checksum: data["original_checksum"].to_s.downcase, size: data["original_size"].to_i,
                 content_type: data["original_mime_type"], filename: data["original_filename"])
  end

  # The SHA-256 checksums of each document's file, by document ID, leaving out any Sure can't see.
  # A document edited in Paperless has one for each version.
  def checksums(ids)
    ids.each_slice(CHECKSUMS_PER_REQUEST).flat_map { |slice|
      list(id__in: slice.join(","), fields: "id,versions", page_size: slice.size).fetch("results")
    }.to_h { |document| [ document.fetch("id"), document.fetch("versions").pluck("checksum") ] }
  end

  def file(id, max_bytes:)
    details = metadata(id)
    raise FileTooLarge if details.size > max_bytes

    NamedFile.new(download(id, max_bytes:), filename: details.filename.to_s, content_type: details.content_type)
  end

  # The original file, as it was given to Paperless, not its archived PDF/A version.
  def download(id, max_bytes:)
    content = +"".b
    request(:get, "/api/documents/#{Integer(id)}/download/", query: { original: true },
            timeout: DOWNLOAD_TIMEOUT, stream_body: true) do |fragment|
      next unless fragment.code == 200
      raise FileTooLarge if content.bytesize + fragment.bytesize > max_bytes

      content << fragment
    end
    content
  end

  # The document whose original file has this SHA-256, if Sure can see one.
  def document_id_for(checksum)
    list(checksum__iexact: checksum, page_size: 1, fields: "id").fetch("results").first&.fetch("id")
  end

  # Sends a new document and returns the ID of the task that files it.
  def upload(content, filename:, content_type:, tag_id: nil)
    file = NamedFile.new(content, filename:, content_type:)
    # stream_body: false, because HTTParty 0.24.0 garbles any field that it streams beside a file.
    parse(request(:post, "/api/documents/post_document/", body: { document: file, tags: tag_id }.compact,
                  timeout: DOWNLOAD_TIMEOUT, stream_body: false)).to_s
  end

  def tag(id)
    tag_from(get_json("/api/tags/#{Integer(id)}/"))
  rescue NotFound
    raise TagNotFound
  end

  # The tag with this name, in upper or lower case, if Sure can see one.
  def find_tag(name)
    list(path: "/api/tags/", name__iexact: name, page_size: 1).fetch("results").first&.then { tag_from(_1) }
  end

  # Without an owner, because otherwise only Sure's user could see it, and without matching, so
  # Paperless never adds it to other documents.
  def create_tag(name)
    tag_from(parse(request(:post, "/api/tags/", body: { name:, owner: nil, matching_algorithm: 0 }.to_json,
                           headers: { "Content-Type" => "application/json" })))
  end

  # What became of an upload, or nil when Paperless doesn't know it. A refused duplicate names the
  # document it duplicates.
  def task(task_id)
    data = list(path: "/api/tasks/", task_id:).fetch("results").first
    data && Task.new(status: data["status"], document_ids: Array(data["related_document_ids"]))
  end

  # Moves the document to Paperless's trash.
  def delete(id) = request(:delete, "/api/documents/#{Integer(id)}/")

  # What Sure's Paperless user may do, such as "add_document".
  def permissions = Array(get_json("/api/ui_settings/")["permissions"])

  private
    # Reading the account's details is a permission of its own; without it, there's no warning.
    def superuser?
      get_json("/api/ui_settings/").dig("user", "is_superuser") == true
    rescue Forbidden
      false
    end

    # Another server's answer has no such list.
    def list(path: "/api/documents/", **query)
      get_json(path, **query).tap { raise LoginPage unless _1.key?("count") && _1.key?("results") }
    end

    def get_json(path, **query)
      data = parse(request(:get, path, query:))
      data.is_a?(Hash) ? data : raise(LoginPage)
    end

    def parse(response)
      JSON.parse(response.body.to_s.dup.force_encoding(Encoding::UTF_8))
    rescue JSON::ParserError
      raise LoginPage
    end

    def request(method, path, headers: {}, **options, &block)
      url = "#{@url}#{path}"
      response = self.class.public_send(method, url, **guarded_request_options(url), **options, headers: request_headers.merge(headers), &block)
      raise_for(response.code)
      response
    rescue BlockedUrlError
      raise BlockedAddress
    rescue *NETWORK_ERRORS
      raise Unavailable
    end

    def request_headers
      { "Authorization" => "Token #{@token}", "Accept" => "application/json; version=#{API_VERSION}" }
    end

    def raise_for(code)
      case code
      when 200..299 then nil
      when 300..399 then raise LoginPage
      when 400 then raise BadRequest
      when 401 then raise Unauthorized
      when 403 then raise Forbidden
      when 404 then raise NotFound
      when 406 then raise UnsupportedVersion
      # Usually the upload limit of a reverse proxy in front of Paperless.
      when 413 then raise FileTooLarge
      else raise Unavailable
      end
    end

    def tag_from(data) = Tag.new(id: data.fetch("id"), name: data.fetch("name"))

    def document_from(data)
      Document.new(id: data.fetch("id"), title: data["title"].to_s, created_on: data["created"].to_s.first(10).presence&.to_date,
                   filename: data["original_file_name"].to_s, content: data["content"].to_s)
    end
end
