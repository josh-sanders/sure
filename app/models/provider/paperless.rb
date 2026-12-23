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
  FileTooLarge = Class.new(Error)
  Forbidden = Class.new(Error)
  # A redirect, or a page where JSON was expected: usually a login page in front of Paperless.
  LoginPage = Class.new(Error)
  NotConnected = Class.new(Error)
  NotFound = Class.new(Error)
  Unauthorized = Class.new(Error)
  Unavailable = Class.new(Error)
  UnsupportedVersion = Class.new(Error)

  # The connection itself doesn't work, whatever was asked for.
  CONNECTION_ERRORS = [ BlockedAddress, LoginPage, Unauthorized, Unavailable, UnsupportedVersion ].freeze

  NETWORK_ERRORS = [ SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, IOError,
                     Net::ProtocolError, Net::HTTPBadResponse, Zlib::Error ].freeze

  Status = Data.define(:document_count, :superuser)
  Document = Data.define(:id, :title, :created_on, :filename, :content)
  Metadata = Data.define(:checksum, :size, :content_type, :filename)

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

  private
    # Reading the account's details is a permission of its own; without it, there's no warning.
    def superuser?
      get_json("/api/ui_settings/").dig("user", "is_superuser") == true
    rescue Forbidden
      false
    end

    # Another server's answer has no such list.
    def list(**query)
      get_json("/api/documents/", **query).tap { raise LoginPage unless _1.key?("count") && _1.key?("results") }
    end

    def get_json(path, **query)
      data = JSON.parse(request(:get, path, query:).body.to_s.dup.force_encoding(Encoding::UTF_8))
      data.is_a?(Hash) ? data : raise(LoginPage)
    rescue JSON::ParserError
      raise LoginPage
    end

    def request(method, path, **options, &block)
      url = "#{@url}#{path}"
      response = self.class.public_send(method, url, **guarded_request_options(url), **options, headers: request_headers, &block)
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
      else raise Unavailable
      end
    end

    def document_from(data)
      Document.new(id: data.fetch("id"), title: data["title"].to_s, created_on: data["created"].to_s.first(10).presence&.to_date,
                   filename: data["original_file_name"].to_s, content: data["content"].to_s)
    end
end
